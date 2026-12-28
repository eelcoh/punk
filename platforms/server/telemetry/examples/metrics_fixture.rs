//! Normal cumulative metric fixture, without environment or argument access.
#[path = "common/metrics.rs"]
mod fixture;

fn main() {
    fixture::emit(false);
}
