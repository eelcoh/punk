//! Fixed backend checkout metrics for trusted Rust capability implementations.
//! Capture after installing the host subscriber, before constructing a pool.
//! No request context, pool address, query or result enters this interface.
use std::time::{Duration, Instant};

/// A metrics handle, never an exporter/shutdown owner. Disabled builds capture
/// nothing; an unset endpoint also produces a disabled handle.
#[derive(Clone, Default)]
pub struct PoolMetrics {
    #[cfg(any(feature = "otel", test))]
    telemetry: punk_server_telemetry_tracing::Telemetry,
}

impl PoolMetrics {
    pub fn capture() -> Self {
        Self {
            #[cfg(any(feature = "otel", test))]
            telemetry: punk_server_telemetry_tracing::Telemetry::from_current_subscriber(),
        }
    }

    pub fn is_enabled(&self) -> bool {
        #[cfg(any(feature = "otel", test))]
        {
            self.telemetry.is_enabled()
        }
        #[cfg(not(any(feature = "otel", test)))]
        {
            false
        }
    }

    /// Keep through the whole Postgres checkout, including failed attempts.
    /// A disabled handle reads no telemetry clock and allocates nothing.
    pub fn postgres_wait(&self) -> PostgresWait<'_> {
        PostgresWait {
            metrics: self,
            started: self.is_enabled().then(Instant::now),
        }
    }

    /// Mongo's official CMAP checkout duration, never operation duration.
    pub fn mongo_wait(&self, duration: Duration) {
        #[cfg(any(feature = "otel", test))]
        self.telemetry
            .pool_wait(punk_server_telemetry::Database::Mongo, duration);
        #[cfg(not(any(feature = "otel", test)))]
        let _ = duration;
    }
}

#[must_use = "keep the guard through the checkout, before executing a query"]
pub struct PostgresWait<'a> {
    metrics: &'a PoolMetrics,
    started: Option<Instant>,
}

impl Drop for PostgresWait<'_> {
    fn drop(&mut self) {
        if let Some(started) = self.started {
            #[cfg(any(feature = "otel", test))]
            self.metrics
                .telemetry
                .pool_wait(punk_server_telemetry::Database::Postgres, started.elapsed());
            #[cfg(not(any(feature = "otel", test)))]
            let _ = (self.metrics, started);
        }
    }
}

#[cfg(test)]
mod tests;
