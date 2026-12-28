//! Deterministic protocol fixture for the official Collector conformance test.
use punk_server_telemetry::*;

fn main() {
    let fresh =
        TraceParent::parse("00-11111111111111111111111111111111-2222222222222222-01").unwrap();
    let remote =
        TraceParent::parse("00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01").unwrap();
    let linked = Context::request(fresh, Some(remote), ParentMode::Link);
    let continued = Context::request(
        TraceParent {
            span_id: SpanId::from_bytes([4; 8]).unwrap(),
            ..fresh
        },
        Some(remote),
        ParentMode::Continue,
    );
    let start = 1_800_000_000_000_000_001;
    let spans = [
        Span::new(
            linked,
            Operation::HttpServer {
                method: Method::Get,
                status: StatusCode::new(200).unwrap(),
            },
            start,
            start + 99,
            None,
        )
        .unwrap(),
        Span::new(
            linked.child(SpanId::from_bytes([3; 8]).unwrap()),
            Operation::Database {
                system: Database::Postgres,
                operation: DbOperation::Select,
                query_id: Some(QueryId([0xab; 8])),
            },
            start + 1,
            start + 98,
            None,
        )
        .unwrap(),
        Span::new(
            continued,
            Operation::HttpServer {
                method: Method::from_http("PRIVATE /users/alice@example.test?token=private-token"),
                status: StatusCode::new(500).unwrap(),
            },
            start + 2,
            start + 97,
            Some(Failure::Trap),
        )
        .unwrap(),
    ];
    println!(
        "{}",
        encode_traces(&ServiceName::new("punk-protocol-fixture").unwrap(), &spans).unwrap()
    );
}
