//! Incoming request state stays on the host stack, outside Roc's crash boundary.
use super::Runtime;
use crate::Request;
use crate::telemetry_config::ParentMode;
use ambit_caps::Random;
use punk_server_telemetry::metrics::{RequestFailure, VerificationOutcome};
use punk_server_telemetry::{
    Context, Failure, Method, Operation, SpanId, StatusCode, TraceId, TraceParent,
};
use punk_server_telemetry_runtime::Recorder;
use punk_server_telemetry_tracing::{Boundary, Telemetry};
use std::time::Instant;

#[derive(Default)]
pub(crate) struct Ingress(Option<Active>);
struct Active {
    telemetry: Telemetry,
    recorder: Recorder,
    parent_mode: ParentMode,
}
impl Ingress {
    pub(super) fn telemetry(&self) -> Option<&Telemetry> {
        self.0.as_ref().map(|active| &active.telemetry)
    }

    pub(crate) fn new(runtime: &Runtime) -> Self {
        if !runtime.telemetry().is_enabled() {
            return Self::default();
        }
        Self(Some(Active {
            telemetry: runtime.telemetry().clone(),
            recorder: runtime.recorder().clone(),
            parent_mode: runtime.parent_mode(),
        }))
    }
    /// Outcome only: no secret, setting name, message, MAC or span is accepted.
    /// A disabled app returns before touching recorder state or a clock.
    pub(crate) fn verification(&self, accepted: bool) {
        let Some(active) = &self.0 else {
            return;
        };
        active.recorder.verification(if accepted {
            VerificationOutcome::Accepted
        } else {
            VerificationOutcome::Rejected
        });
    }

    pub(crate) fn begin(&self, request: &Request, random: &dyn Random) -> Option<Scope> {
        // No header lookup/parsing, IDs, allocation or clock read when disabled.
        let active = self.0.as_ref()?;
        let mut headers = request.headers().get_all("traceparent").iter();
        let remote = match headers.next() {
            None => None,
            Some(header) => {
                let parsed = if headers.next().is_none() && header.as_bytes().len() == 55 {
                    header.to_str().ok().and_then(TraceParent::parse)
                } else {
                    None
                };
                if parsed.is_none() {
                    active.recorder.invalid_traceparent();
                }
                parsed
            }
        };
        let method = Method::from_http(request.method().as_str());
        let started = Instant::now();
        // Random comes from the existing trusted host provider. Bound retries
        // for a broken/all-zero provider; telemetry must not hang a request.
        let boundary = (0..4).find_map(|_| {
            let mut trace = [0; 16];
            let mut span = [0; 8];
            random.fill(&mut trace);
            random.fill(&mut span);
            let fresh = TraceParent {
                trace_id: TraceId::from_bytes(trace)?,
                span_id: SpanId::from_bytes(span)?,
                sampled: true,
            };
            Some(active.telemetry.boundary(
                Context::request(
                    fresh,
                    remote,
                    match active.parent_mode {
                        ParentMode::Link => punk_server_telemetry::ParentMode::Link,
                        ParentMode::Continue => punk_server_telemetry::ParentMode::Continue,
                    },
                ),
                Operation::HttpServer {
                    method,
                    status: StatusCode::new(500).expect("fixed status"),
                },
            ))
        });
        let entered = boundary.as_ref().map(|b| b.span().clone().entered());
        Some(Scope {
            boundary,
            entered,
            recorder: active.recorder.clone(),
            method,
            started,
            completed: false,
        })
    }
}

pub(crate) struct Scope {
    boundary: Option<Boundary>,
    entered: Option<tracing::span::EnteredSpan>,
    recorder: Recorder,
    method: Method,
    started: Instant,
    completed: bool,
}
impl Scope {
    pub(crate) fn finish(mut self, code: u16, failure: Option<Failure>) {
        // The protocol intentionally bounds codes to the standard HTTP range.
        // Keep the response untouched; normalize nonstandard codes in telemetry.
        let (status, failure) = match StatusCode::new(code) {
            Ok(status) => (
                status,
                failure.or_else(|| (code >= 500).then_some(Failure::Other)),
            ),
            Err(_) => (
                StatusCode::new(500).expect("fixed status"),
                Some(Failure::Other),
            ),
        };
        self.complete(status, failure);
    }
    fn complete(&mut self, status: StatusCode, failure: Option<Failure>) {
        if self.completed {
            return;
        }
        self.completed = true;
        if let Some(boundary) = self.boundary.take() {
            boundary.finish(
                Operation::HttpServer {
                    method: self.method,
                    status,
                },
                failure,
            );
        }
        // Close the owned entered span only after fixing its final status/time.
        drop(self.entered.take());
        let request_failure = match failure {
            Some(Failure::Trap) => Some(RequestFailure::Trap),
            Some(Failure::Timeout) => Some(RequestFailure::Timeout),
            Some(Failure::MemoryLimit) => Some(RequestFailure::MemoryLimit),
            _ => None,
        };
        self.recorder
            .request(self.method, status, self.started.elapsed(), request_failure);
    }
}
impl Drop for Scope {
    fn drop(&mut self) {
        // A host unwind must not export the optimistic status of a partial call.
        self.complete(
            StatusCode::new(500).expect("fixed status"),
            Some(Failure::Other),
        );
    }
}

pub(crate) fn trap_failure(trap: &ambit_roc_abi::request::Trap) -> Failure {
    use ambit_roc_abi::request::Trap;
    match trap {
        Trap::Timeout(_) => Failure::Timeout,
        Trap::MemoryLimit(_) => Failure::MemoryLimit,
        Trap::Crashed(_) | Trap::StackOverflow | Trap::StackSetup(_) => Failure::Trap,
    }
}

#[cfg(test)]
mod tests;
