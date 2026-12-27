//! Host-owned probes and the startup gate. No probe enters the punk app.

use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant};

use ambit_server::http::StatusCode;

use crate::capabilities::Json;
use crate::{Handler, Request, Response};

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Paths {
    pub liveness: String,
    pub readiness: String,
}

impl Default for Paths {
    fn default() -> Self {
        Self {
            liveness: "/livez".into(),
            readiness: "/readyz".into(),
        }
    }
}

impl Paths {
    /// Reads the compiler's configuration, also accepting an older manifest.
    pub fn from_capabilities_json(json: &str) -> Result<Self, String> {
        let value = Json::parse(json)?;
        let mut paths = Self::default();
        if let Some(server) = value.get("server") {
            let Json::Object(fields) = server else {
                return Err("server must be an object".into());
            };
            for (key, value) in fields {
                match key.as_str() {
                    "liveness" | "readiness" => {
                        let Json::String(path) = value else {
                            return Err(format!("server.{key} must be a path"));
                        };
                        if !valid_path(path) {
                            return Err(format!(
                                "server.{key} must be an absolute path without escapes, empty segments, query or fragment"
                            ));
                        }
                        if key == "liveness" {
                            paths.liveness = path.clone()
                        } else {
                            paths.readiness = path.clone()
                        }
                    }
                    "postgres" | "mongo" if matches!(value, Json::Bool(_)) => {}
                    _ => return Err(format!("unknown server setting {key}")),
                }
            }
        }
        if paths.liveness == paths.readiness {
            return Err("liveness and readiness must use different paths".into());
        }
        Ok(paths)
    }

    pub(crate) fn is_live(&self, path: &str) -> bool {
        same_path(path, &self.liveness)
    }
    pub(crate) fn is_ready(&self, path: &str) -> bool {
        same_path(path, &self.readiness)
    }
}

fn valid_path(path: &str) -> bool {
    path.starts_with('/')
        && (path == "/" || !path.ends_with('/'))
        && !path.contains("//")
        && path
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"/-._~!$&'()*+,;=:@".contains(&b))
        && path.split('/').all(|part| part != "." && part != "..")
}

// Match Http.segments: split first, ignore empty parts, then percent-decode.
fn same_path(incoming: &str, configured: &str) -> bool {
    let mut incoming = incoming.split('/').filter(|p| !p.is_empty());
    for expected in configured.split('/').filter(|p| !p.is_empty()) {
        let Some(part) = incoming.next() else {
            return false;
        };
        let mut bytes = part.bytes();
        for expected in expected.bytes() {
            let actual = match bytes.next() {
                Some(b'%') => {
                    let digit = |b: u8| (b as char).to_digit(16).map(|d| d as u8);
                    match (bytes.next().and_then(digit), bytes.next().and_then(digit)) {
                        (Some(a), Some(b)) => Some(a * 16 + b),
                        _ => return false,
                    }
                }
                other => other,
            };
            if actual != Some(expected) {
                return false;
            }
        }
        if bytes.next().is_some() {
            return false;
        }
    }
    incoming.next().is_none()
}

pub(crate) fn response(ready: bool) -> Response {
    let mut response = Response::new(Vec::new());
    *response.status_mut() = if ready {
        StatusCode::OK
    } else {
        StatusCode::SERVICE_UNAVAILABLE
    };
    response
}

/// A shared one-second cache. Only one caller checks databases at a time;
/// concurrent probes receive a still-fresh result, otherwise unavailable.
#[derive(Default)]
pub(crate) struct Cache {
    checking: Mutex<()>,
    value: Mutex<Option<(Instant, bool)>>,
}

impl Cache {
    pub(crate) fn ready(&self, check: impl FnOnce() -> bool) -> bool {
        let cached = || *self.value.lock().unwrap_or_else(|e| e.into_inner());
        if let Some((at, ready)) = cached()
            && at.elapsed() < Duration::from_secs(1)
        {
            return ready;
        }
        let Ok(_checking) = self.checking.try_lock() else {
            return cached()
                .is_some_and(|(at, ready)| at.elapsed() < Duration::from_secs(1) && ready);
        };
        // Another checker may have finished between the first read and try_lock.
        if let Some((at, ready)) = cached()
            && at.elapsed() < Duration::from_secs(1)
        {
            return ready;
        }
        let ready = check();
        *self.value.lock().unwrap_or_else(|e| e.into_inner()) = Some((Instant::now(), ready));
        ready
    }
}

/// The server can accept probes before settings, secrets and migrations finish.
/// The wiring publishes the initialized handler only after all startup work succeeds.
#[derive(Clone)]
pub struct Startup {
    paths: Paths,
    app: Arc<OnceLock<Box<dyn Handler>>>,
}

impl Startup {
    pub fn new(capabilities: &str) -> Result<Self, String> {
        Ok(Self {
            paths: Paths::from_capabilities_json(capabilities)?,
            app: Arc::new(OnceLock::new()),
        })
    }

    /// Publish once, after successful initialization. Startup errors must still
    /// propagate out of the wiring's main function and terminate the process.
    pub fn publish(&self, app: impl Handler + 'static) -> Result<(), String> {
        let request = ambit_server::http::Request::builder()
            .uri(&self.paths.readiness)
            .body(Vec::new())
            .map_err(|e| e.to_string())?;
        if app.handle(request).status() != StatusCode::OK {
            return Err("database readiness check failed during startup".into());
        }
        assert!(
            self.app.set(Box::new(app)).is_ok(),
            "startup published twice"
        );
        Ok(())
    }
}

impl Handler for Startup {
    fn handle(&self, request: Request) -> Response {
        if self.paths.is_live(request.uri().path()) {
            return response(true);
        }
        match self.app.get() {
            Some(app) => app.handle(request),
            None => response(false),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicUsize, Ordering};

    struct App(Arc<AtomicUsize>);
    impl Handler for App {
        fn handle(&self, req: Request) -> Response {
            if req.uri().path() == "/readyz" {
                return response(true);
            }
            self.0.fetch_add(1, Ordering::SeqCst);
            Response::new(b"app".to_vec())
        }
    }

    #[test]
    fn startup_never_calls_app_before_publication() {
        let gate = Startup::new("{}").unwrap();
        let calls = Arc::new(AtomicUsize::new(0));
        for (path, status) in [("/livez", 200), ("/readyz", 503), ("/app", 503)] {
            let reply = gate.handle(
                ambit_server::http::Request::builder()
                    .uri(path)
                    .body(Vec::new())
                    .unwrap(),
            );
            assert_eq!(reply.status().as_u16(), status);
            assert!(reply.body().is_empty());
        }
        gate.publish(App(calls.clone())).unwrap();
        assert!(
            gate.handle(
                ambit_server::http::Request::builder()
                    .uri("/livez")
                    .body(Vec::new())
                    .unwrap()
            )
            .body()
            .is_empty()
        );
        assert_eq!(calls.load(Ordering::SeqCst), 0);
        assert_eq!(
            gate.handle(
                ambit_server::http::Request::builder()
                    .uri("/app")
                    .body(Vec::new())
                    .unwrap()
            )
            .body(),
            b"app"
        );
        assert_eq!(calls.load(Ordering::SeqCst), 1);
    }

    #[test]
    fn paths_match_segment_routing_and_validate_configuration() {
        let p = Paths::from_capabilities_json(
            r#"{"server":{"liveness":"/health/live","readiness":"/health/ready"}}"#,
        )
        .unwrap();
        assert!(p.is_live("//health/%6cive/"));
        assert!(!p.is_live("/health%2flive"));
        assert!(!p.is_live("/health/lively"));
        for bad in [
            "live", "/live/", "/live?x", "/live#x", "/%6cive", "/a//b", "/a/../b", "/a<>b", "/a|b",
        ] {
            let json = format!(r#"{{"server":{{"liveness":"{bad}"}}}}"#);
            assert!(Paths::from_capabilities_json(&json).is_err(), "{bad}");
        }
        assert!(Paths::from_capabilities_json(r#"{"server":{"liveness":"/readyz"}}"#).is_err());
    }

    #[test]
    fn cache_bounds_concurrent_checks_and_expires_both_results() {
        let cache = Arc::new(Cache::default());
        assert!(!cache.ready(|| false));
        assert!(!cache.ready(|| panic!("a storm must use the cached failure")));
        *cache.value.lock().unwrap() = Some((Instant::now() - Duration::from_secs(2), false));
        let other = cache.clone();
        assert!(cache.ready(|| {
            assert!(!other.ready(|| panic!("only one check at a time")));
            true
        }));
        assert!(cache.ready(|| panic!("cached success")));
        *cache.value.lock().unwrap() = Some((Instant::now() - Duration::from_secs(2), true));
        assert!(!cache.ready(|| {
            assert!(!cache.ready(|| panic!("an expired success must not hide an outage")));
            false
        }));
    }
}

#[cfg(test)]
mod app_tests {
    use super::*;
    use crate::{App, Database, DbError, Rows, Settings, Value};
    use ambit_caps::{Clock, Kv, Random};
    use std::sync::atomic::{AtomicBool, Ordering};

    // Link only the app's settings check: probe handling must never call roc_handle.
    #[unsafe(export_name = "roc_check_settings")]
    extern "C" fn check_settings() -> crate::RocStr {
        crate::RocStr::empty()
    }
    #[unsafe(export_name = "roc_handle")]
    extern "C" fn app_handle(
        _: crate::RocStr,
        _: crate::RocStr,
        _: crate::RocStr,
        _: crate::RocList<crate::RocPair>,
        _: crate::RocList<u8>,
    ) -> crate::RocResponse {
        panic!("a host probe must never enter the app")
    }

    struct Caps;
    impl Clock for Caps {
        fn now(&self) -> std::time::SystemTime {
            std::time::SystemTime::UNIX_EPOCH
        }
        fn elapsed(&self) -> Duration {
            Duration::ZERO
        }
    }
    impl Random for Caps {
        fn fill(&self, out: &mut [u8]) {
            out.fill(0);
        }
    }
    impl Kv for Caps {
        fn scan(&self, _: &[u8]) -> Result<Vec<(Vec<u8>, Vec<u8>)>, ambit_caps::KvError> {
            unreachable!()
        }
        fn get(&self, _: &[u8]) -> Result<Option<Vec<u8>>, ambit_caps::KvError> {
            unreachable!()
        }
        fn put(&self, _: &[u8], _: &[u8]) -> Result<(), ambit_caps::KvError> {
            unreachable!()
        }
        fn delete(&self, _: &[u8]) -> Result<(), ambit_caps::KvError> {
            unreachable!()
        }
    }
    struct Db(Arc<AtomicBool>);
    impl Database for Db {
        fn ping(&self) -> Result<(), DbError> {
            if self.0.load(Ordering::SeqCst) {
                Ok(())
            } else {
                Err(DbError::new("08006", "private connection details"))
            }
        }
        fn run(&self, _: &str, _: &[Value]) -> Result<Rows, DbError> {
            unreachable!()
        }
    }
    fn request(path: &str) -> Request {
        ambit_server::http::Request::builder()
            .uri(path)
            .body(Vec::new())
            .unwrap()
    }

    #[test]
    fn app_probes_are_empty_and_readiness_recovers_without_restarting() {
        let online = Arc::new(AtomicBool::new(true));
        let app = App::new(Caps, Caps, Caps, Settings::new())
            .unwrap()
            .with_database(Db(online.clone()))
            .unwrap();
        for path in ["/livez", "/readyz", "/%72eadyz/"] {
            let response = app.handle(request(path));
            assert_eq!(response.status(), StatusCode::OK);
            assert!(response.body().is_empty());
        }
        online.store(false, Ordering::SeqCst);
        *app.health_cache.value.lock().unwrap() = None;
        let failed = app.handle(request("/readyz"));
        assert_eq!(failed.status(), StatusCode::SERVICE_UNAVAILABLE);
        assert!(failed.body().is_empty());
        assert_eq!(app.handle(request("/livez")).status(), StatusCode::OK);
        online.store(true, Ordering::SeqCst);
        *app.health_cache.value.lock().unwrap() = None;
        assert_eq!(app.handle(request("/readyz")).status(), StatusCode::OK);
    }

    #[test]
    fn every_declared_database_is_required_and_failed_startup_is_not_published() {
        let app = App::new(Caps, Caps, Caps, Settings::new())
            .unwrap()
            .with_capabilities_json(r#"{"server":{"mongo":true,"postgres":true}}"#)
            .unwrap();
        let gate = Startup::new("{}").unwrap();
        assert!(gate.publish(app).is_err());
        assert!(gate.app.get().is_none());
        assert_eq!(
            gate.handle(request("/readyz")).status(),
            StatusCode::SERVICE_UNAVAILABLE
        );
        let app = App::new(Caps, Caps, Caps, Settings::new())
            .unwrap()
            .with_database(Db(Arc::new(AtomicBool::new(true))))
            .unwrap()
            .with_capabilities_json(r#"{"server":{"mongo":true}}"#)
            .unwrap();
        assert_eq!(
            app.handle(request("/readyz")).status(),
            StatusCode::SERVICE_UNAVAILABLE
        );
    }
}
