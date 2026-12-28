//! Bounded cumulative metrics. The caller serializes access (a brief non-I/O
//! mutex in the future host) and clones a snapshot before encoding/exporting.
//! No request-derived string, clock, synchronization primitive or I/O enters here.
use alloc::{string::String, vec::Vec};
use core::{
    fmt::{self, Write},
    time::Duration,
};

use crate::{
    Database, Error, Json, Method, ServiceName, StatusCode, int_attribute, string_attribute,
};

/// Up to this many exact method/status combinations, plus one overflow series.
/// Existing combinations retain their place for the lifetime of the aggregator.
pub const MAX_REQUEST_SERIES: usize = 256;
pub const LATENCY_BOUNDS_MS: [u32; 12] = [1, 5, 10, 25, 50, 100, 250, 500, 1000, 2500, 5000, 10000];
// OTLP NumberDataPoint.as_int is signed. Saturation prevents wrap/negative sums.
const MAX_COUNT: u64 = i64::MAX as u64;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum RequestFailure {
    Trap,
    Timeout,
    MemoryLimit,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum VerificationOutcome {
    Accepted,
    Rejected,
}

#[derive(Clone, Debug, Default)]
struct Histogram {
    count: u64,
    sum_ms: f64,
    buckets: [u64; LATENCY_BOUNDS_MS.len() + 1],
}

impl Histogram {
    fn record(&mut self, duration: Duration) {
        // Stop the whole observation at saturation: count still equals the sum
        // of bucketCounts. Duration cannot be negative, NaN or infinity, and
        // even Duration::MAX * MAX_COUNT is a finite f64 sum in milliseconds.
        if self.count == MAX_COUNT {
            return;
        }
        let millis = duration.as_secs_f64() * 1000.0;
        let bucket = LATENCY_BOUNDS_MS
            .iter()
            .position(|&b| duration <= Duration::from_millis(u64::from(b)))
            .unwrap_or(LATENCY_BOUNDS_MS.len());
        self.count += 1;
        self.sum_ms += millis;
        self.buckets[bucket] += 1;
    }
}

#[derive(Clone, Debug, Default)]
struct RequestSeries {
    labels: Option<(Method, StatusCode)>,
    errors: u64,
    latency: Histogram,
}

/// Pure in-memory state. Construction allocates a fixed-capacity series vector;
/// recording never allocates, and never resets counters after an export failure.
/// No metric name, route, query ID, URL, secret name or custom label is accepted.
#[derive(Debug)]
pub struct Metrics {
    start_ns: u64,
    requests: Vec<RequestSeries>,
    overflow: RequestSeries,
    failures: [u64; 3],
    pool_wait: [Histogram; 2],
    verifications: [u64; 2],
    dropped_spans: u64,
    invalid_traceparents: u64,
}

impl Clone for Metrics {
    fn clone(&self) -> Self {
        let mut requests = Vec::with_capacity(MAX_REQUEST_SERIES);
        requests.extend_from_slice(&self.requests);
        Self {
            start_ns: self.start_ns,
            requests,
            overflow: self.overflow.clone(),
            failures: self.failures,
            pool_wait: self.pool_wait.clone(),
            verifications: self.verifications,
            dropped_spans: self.dropped_spans,
            invalid_traceparents: self.invalid_traceparents,
        }
    }
    fn clone_from(&mut self, source: &Self) {
        self.requests.clear();
        self.requests.extend_from_slice(&source.requests);
        self.start_ns = source.start_ns;
        self.overflow.clone_from(&source.overflow);
        self.failures = source.failures;
        self.pool_wait.clone_from(&source.pool_wait);
        self.verifications = source.verifications;
        self.dropped_spans = source.dropped_spans;
        self.invalid_traceparents = source.invalid_traceparents;
    }
}

impl Metrics {
    pub fn new(start_ns: u64) -> Self {
        Self {
            start_ns,
            requests: Vec::with_capacity(MAX_REQUEST_SERIES),
            overflow: RequestSeries::default(),
            failures: [0; 3],
            pool_wait: Default::default(),
            verifications: [0; 2],
            dropped_spans: 0,
            invalid_traceparents: 0,
        }
    }

    /// Records one completed request, including failures. Only 5xx increments
    /// the RED error counter; a 4xx response is not a server error.
    pub fn request(
        &mut self,
        method: Method,
        status: StatusCode,
        duration: Duration,
        failure: Option<RequestFailure>,
    ) {
        let key = Some((method, status));
        let index = self.requests.iter().position(|s| s.labels == key);
        let series = match index {
            Some(i) => &mut self.requests[i],
            None if self.requests.len() < MAX_REQUEST_SERIES => {
                self.requests.push(RequestSeries {
                    labels: key,
                    ..Default::default()
                });
                self.requests.last_mut().expect("just inserted")
            }
            None => &mut self.overflow,
        };
        // Preserve the request/error relation even after counter saturation.
        if series.latency.count < MAX_COUNT {
            if status.0 >= 500 {
                increment(&mut series.errors, 1);
            }
            series.latency.record(duration);
        }
        if let Some(failure) = failure {
            increment(
                &mut self.failures[match failure {
                    RequestFailure::Trap => 0,
                    RequestFailure::Timeout => 1,
                    RequestFailure::MemoryLimit => 2,
                }],
                1,
            );
        }
    }

    pub fn pool_wait(&mut self, database: Database, duration: Duration) {
        self.pool_wait[match database {
            Database::Postgres => 0,
            Database::Mongo => 1,
        }]
        .record(duration);
    }

    pub fn verification(&mut self, outcome: VerificationOutcome) {
        increment(
            &mut self.verifications[match outcome {
                VerificationOutcome::Accepted => 0,
                VerificationOutcome::Rejected => 1,
            }],
            1,
        );
    }

    /// Accepts a count so an exporter can transfer an atomic drop count.
    pub fn dropped_spans(&mut self, count: u64) {
        increment(&mut self.dropped_spans, count);
    }
    pub fn invalid_traceparent(&mut self) {
        increment(&mut self.invalid_traceparents, 1);
    }
}

fn increment(counter: &mut u64, amount: u64) {
    *counter = counter.saturating_add(amount).min(MAX_COUNT);
}

/// Encodes an immutable cumulative snapshot as ExportMetricsServiceRequest.
/// The host supplies Unix nanoseconds, keeps end timestamps non-decreasing,
/// and exports the snapshot after releasing its aggregation mutex. State is
/// unchanged by serialization or a transport failure. Payloads share the 2 MiB
/// trace limit. Unsupported memory gauges are omitted, including on Hermit.
pub fn encode_metrics(
    service: &ServiceName,
    metrics: &Metrics,
    end_ns: u64,
) -> Result<String, Error> {
    if end_ns < metrics.start_ns {
        return Err(Error::InvalidTimeRange);
    }
    let mut out = Json(String::new());
    let result = (|| -> fmt::Result {
        out.write_str("{\"resourceMetrics\":[{\"resource\":{\"attributes\":[")?;
        string_attribute(&mut out, "service.name", &service.0)?;
        out.write_str("]},\"scopeMetrics\":[{\"scope\":{\"name\":\"punk.server\"},\"metrics\":[")?;
        for (i, name) in [
            "punk.http.requests",
            "punk.http.errors",
            "punk.http.duration_ms",
        ]
        .iter()
        .enumerate()
        {
            if i != 0 {
                out.write_char(',')?;
            }
            let histogram = i == 2;
            metric_start(
                &mut out,
                name,
                if histogram { "ms" } else { "{request}" },
                histogram,
            )?;
            for (j, series) in metrics
                .requests
                .iter()
                .chain((metrics.overflow.latency.count != 0).then_some(&metrics.overflow))
                .enumerate()
            {
                if j != 0 {
                    out.write_char(',')?;
                }
                point_start(&mut out, metrics.start_ns, end_ns)?;
                match series.labels {
                    Some((method, status)) => {
                        string_attribute(&mut out, "http.request.method", method.text())?;
                        out.write_char(',')?;
                        string_attribute(&mut out, "http.route", "UNMATCHED")?;
                        out.write_char(',')?;
                        int_attribute(&mut out, "http.response.status_code", u64::from(status.0))?;
                    }
                    None => out.write_str(
                        "{\"key\":\"otel.metric.overflow\",\"value\":{\"boolValue\":true}}",
                    )?,
                }
                if histogram {
                    histogram_end(&mut out, &series.latency)?;
                } else {
                    counter_end(
                        &mut out,
                        if i == 0 {
                            series.latency.count
                        } else {
                            series.errors
                        },
                    )?;
                }
            }
            out.write_str("]}}")?;
        }
        out.write_char(',')?;
        metric_start(&mut out, "punk.db.pool_wait_ms", "ms", true)?;
        for (i, database) in ["postgresql", "mongodb"].iter().enumerate() {
            if i != 0 {
                out.write_char(',')?;
            }
            point_start(&mut out, metrics.start_ns, end_ns)?;
            string_attribute(&mut out, "db.system", database)?;
            histogram_end(&mut out, &metrics.pool_wait[i])?;
        }
        out.write_str("]}},")?;
        metric_start(
            &mut out,
            "punk.secret.verifications",
            "{verification}",
            false,
        )?;
        for (i, outcome) in ["accepted", "rejected"].iter().enumerate() {
            if i != 0 {
                out.write_char(',')?;
            }
            point_start(&mut out, metrics.start_ns, end_ns)?;
            string_attribute(&mut out, "outcome", outcome)?;
            counter_end(&mut out, metrics.verifications[i])?;
        }
        out.write_str("]}}")?;
        for (name, value) in [
            ("punk.request.traps", metrics.failures[0]),
            ("punk.request.timeouts", metrics.failures[1]),
            ("punk.request.memory_limit_hits", metrics.failures[2]),
            ("punk.telemetry.dropped_spans", metrics.dropped_spans),
            (
                "punk.telemetry.invalid_traceparents",
                metrics.invalid_traceparents,
            ),
        ] {
            out.write_char(',')?;
            metric_start(&mut out, name, "1", false)?;
            point_start(&mut out, metrics.start_ns, end_ns)?;
            counter_end(&mut out, value)?;
            out.write_str("]}}")?;
        }
        out.write_str("]}]}]}")
    })();
    result.map_err(|_| Error::PayloadTooLarge)?;
    Ok(out.0)
}

fn metric_start(out: &mut Json, name: &str, unit: &str, histogram: bool) -> fmt::Result {
    // All names/units here are fixed literals, never input strings.
    write!(
        out,
        "{{\"name\":\"{name}\",\"unit\":\"{unit}\",\"{}\":{{\"aggregationTemporality\":2,",
        if histogram { "histogram" } else { "sum" }
    )?;
    if !histogram {
        out.write_str("\"isMonotonic\":true,")?;
    }
    out.write_str("\"dataPoints\":[")
}

fn point_start(out: &mut Json, start_ns: u64, end_ns: u64) -> fmt::Result {
    write!(
        out,
        "{{\"startTimeUnixNano\":\"{start_ns}\",\"timeUnixNano\":\"{end_ns}\",\"attributes\":["
    )
}

fn counter_end(out: &mut Json, value: u64) -> fmt::Result {
    write!(out, "],\"asInt\":\"{value}\"}}")
}

fn histogram_end(out: &mut Json, histogram: &Histogram) -> fmt::Result {
    write!(
        out,
        "],\"count\":\"{}\",\"sum\":{},\"bucketCounts\":[",
        histogram.count, histogram.sum_ms
    )?;
    for (i, count) in histogram.buckets.iter().enumerate() {
        if i != 0 {
            out.write_char(',')?;
        }
        write!(out, "\"{count}\"")?;
    }
    out.write_str("],\"explicitBounds\":[")?;
    for (i, bound) in LATENCY_BOUNDS_MS.iter().enumerate() {
        if i != 0 {
            out.write_char(',')?;
        }
        write!(out, "{bound}")?;
    }
    out.write_str("]}")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn histogram_inclusive_boundaries_and_extreme_duration() {
        let mut h = Histogram::default();
        for bound in LATENCY_BOUNDS_MS {
            h.record(Duration::from_millis(u64::from(bound)));
            h.record(Duration::from_millis(u64::from(bound)) + Duration::from_nanos(1));
        }
        h.record(Duration::ZERO);
        h.record(Duration::MAX);
        assert_eq!(h.count, 26);
        assert_eq!(h.buckets[0], 2);
        assert!(h.buckets.iter().all(|&b| b == 2));
        assert_eq!(h.buckets.iter().sum::<u64>(), h.count);
        assert!(h.sum_ms.is_finite());
    }

    #[test]
    fn red_5xx_failures_and_safe_method_normalization() {
        let mut m = Metrics::new(1);
        for (status, failure) in [
            (200, None),
            (400, None),
            (500, Some(RequestFailure::Trap)),
            (504, Some(RequestFailure::Timeout)),
            (500, Some(RequestFailure::MemoryLimit)),
        ] {
            m.request(
                Method::from_http("PRIVATE /users/alice@example.test"),
                StatusCode::new(status).unwrap(),
                Duration::from_millis(5),
                failure,
            );
        }
        assert_eq!(m.requests.len(), 4);
        assert_eq!(m.requests.iter().map(|s| s.latency.count).sum::<u64>(), 5);
        assert_eq!(m.requests.iter().map(|s| s.errors).sum::<u64>(), 3);
        assert_eq!(m.failures, [1, 1, 1]);
        let text = encode_metrics(&ServiceName::new("test").unwrap(), &m, 2).unwrap();
        assert!(!text.contains("PRIVATE"));
        assert!(!text.contains("alice"));
        assert!(text.contains("UNMATCHED"));
        assert!(text.contains("_OTHER"));
        assert!(!text.contains("memory_usage"));
    }

    #[test]
    fn cardinality_overflow_retains_totals_and_existing_series_without_allocation() {
        let mut m = Metrics::new(1);
        let capacity = m.requests.capacity();
        for status in 100..=599 {
            m.request(
                Method::Get,
                StatusCode::new(status).unwrap(),
                Duration::ZERO,
                None,
            );
        }
        assert_eq!(m.requests.len(), MAX_REQUEST_SERIES);
        assert_eq!(m.requests.capacity(), capacity);
        assert_eq!(m.overflow.latency.count, 500 - MAX_REQUEST_SERIES as u64);
        assert_eq!(m.overflow.errors, 100);
        m.request(
            Method::Get,
            StatusCode::new(200).unwrap(),
            Duration::ZERO,
            None,
        );
        assert_eq!(
            m.requests
                .iter()
                .find(|s| s.labels.unwrap().1.0 == 200)
                .unwrap()
                .latency
                .count,
            2
        );
        for series in m
            .requests
            .iter_mut()
            .chain(core::iter::once(&mut m.overflow))
        {
            series.latency.count = MAX_COUNT;
            series.latency.buckets = [0; LATENCY_BOUNDS_MS.len() + 1];
            series.latency.buckets[0] = MAX_COUNT;
            series.latency.sum_ms = Duration::MAX.as_secs_f64() * 1000.0 * MAX_COUNT as f64;
            series.errors = MAX_COUNT;
        }
        let text = encode_metrics(
            &ServiceName::new(&"\u{00}".repeat(256)).unwrap(),
            &m,
            u64::MAX,
        )
        .unwrap();
        assert!(text.contains("\"otel.metric.overflow\""));
        assert!(text.len() < crate::MAX_PAYLOAD_BYTES);
    }

    #[test]
    fn cumulative_snapshots_and_signed_counter_saturation() {
        let mut m = Metrics::new(123);
        m.dropped_spans(9_007_199_254_740_993);
        let service = ServiceName::new("test").unwrap();
        let snapshot = m.clone();
        assert_eq!(snapshot.requests.capacity(), MAX_REQUEST_SERIES);
        let json = encode_metrics(&service, &snapshot, 124).unwrap();
        assert!(json.contains("\"asInt\":\"9007199254740993\""));
        assert_eq!(encode_metrics(&service, &m, 124).unwrap(), json);
        assert_eq!(
            encode_metrics(&service, &m, 122),
            Err(Error::InvalidTimeRange)
        );
        m.dropped_spans(u64::MAX);
        m.dropped_spans(1);
        assert_eq!(m.dropped_spans, MAX_COUNT);
        let mut h = Histogram {
            count: MAX_COUNT,
            buckets: [0; 13],
            sum_ms: 0.0,
        };
        h.buckets[0] = MAX_COUNT;
        h.record(Duration::MAX);
        assert_eq!(h.count, h.buckets.iter().sum::<u64>());
        assert_eq!(h.sum_ms, 0.0);
    }

    #[test]
    fn clone_from_reuses_preallocated_storage_and_replaces_state() {
        let mut source = Metrics::new(10);
        for status in 100..=599 {
            source.request(
                Method::Get,
                StatusCode::new(status).unwrap(),
                Duration::from_millis(5),
                None,
            );
        }
        source.verification(VerificationOutcome::Accepted);
        source.dropped_spans(3);
        let mut snapshot = Metrics::new(1);
        let storage = snapshot.requests.as_ptr();
        snapshot.clone_from(&source);
        assert_eq!(snapshot.requests.as_ptr(), storage);
        let service = ServiceName::new("test").unwrap();
        assert_eq!(
            encode_metrics(&service, &snapshot, 20),
            encode_metrics(&service, &source, 20)
        );
        snapshot.clone_from(&Metrics::new(15));
        assert_eq!(snapshot.requests.as_ptr(), storage);
        assert!(snapshot.requests.is_empty());
        assert_eq!(snapshot.overflow.latency.count, 0);
        assert_eq!(snapshot.dropped_spans, 0);
        assert_eq!(snapshot.start_ns, 15);
    }

    #[test]
    fn host_signals_do_not_create_request_or_secret_spans() {
        let mut m = Metrics::new(1);
        m.pool_wait(Database::Postgres, Duration::from_millis(5));
        m.pool_wait(Database::Mongo, Duration::from_millis(10));
        m.verification(VerificationOutcome::Accepted);
        m.verification(VerificationOutcome::Rejected);
        m.invalid_traceparent();
        assert!(m.requests.is_empty());
        assert_eq!(m.pool_wait[0].sum_ms, 5.0);
        assert_eq!(m.pool_wait[1].sum_ms, 10.0);
        assert_eq!(m.verifications, [1, 1]);
        assert_eq!(m.invalid_traceparents, 1);
    }
}
