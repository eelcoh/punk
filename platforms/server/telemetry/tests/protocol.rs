use punk_server_telemetry::*;

const REMOTE: &str = "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01";
const FRESH: &str = "00-11111111111111111111111111111111-2222222222222222-01";

fn root() -> Context {
    Context::request(
        TraceParent::parse(FRESH).unwrap(),
        None,
        ParentMode::default(),
    )
}

fn server(context: Context) -> Span {
    Span::new(
        context,
        Operation::HttpServer {
            method: Method::Get,
            status: StatusCode::new(200).unwrap(),
        },
        1_800_000_000_000_000_001,
        1_800_000_000_000_000_099,
        None,
    )
    .unwrap()
}

fn encode(spans: &[Span]) -> String {
    encode_traces(&ServiceName::new("protocol-test").unwrap(), spans).unwrap()
}

#[test]
fn strict_version_zero_header_and_nonzero_ids() {
    let remote = TraceParent::parse(REMOTE).unwrap();
    assert_eq!(
        remote.trace_id.to_string(),
        "4bf92f3577b34da6a3ce929d0e0e4736"
    );
    assert_eq!(remote.span_id.to_string(), "00f067aa0ba902b7");
    assert_eq!(remote.header(), REMOTE);
    assert!(TraceId::from_bytes([0; 16]).is_none());
    assert!(SpanId::from_bytes([0; 8]).is_none());
    for bad in [
        REMOTE.replace(
            "4bf92f3577b34da6a3ce929d0e0e4736",
            "00000000000000000000000000000000",
        ),
        REMOTE.replace("00f067aa0ba902b7", "0000000000000000"),
        REMOTE.replacen("00-", "01-", 1),
        REMOTE.replacen("00-", "ff-", 1),
        REMOTE.to_uppercase(),
        format!(" {REMOTE}"),
        format!("{REMOTE} "),
        format!("{REMOTE}-extra"),
        format!("{REMOTE}\r\nAuthorization: private-value"),
    ] {
        assert!(TraceParent::parse(&bad).is_none(), "accepted {bad:?}");
    }
}

#[test]
fn malformed_bytes_in_every_position_are_ignored() {
    for i in 0..55 {
        let mut bytes = REMOTE.as_bytes().to_vec();
        bytes[i] = b'g';
        assert!(TraceParent::parse(std::str::from_utf8(&bytes).unwrap()).is_none());
    }
    for n in 0..1024 {
        assert!(TraceParent::parse(&"x".repeat(n)).is_none());
    }
    // Exactly 55 bytes containing multi-byte UTF-8, including at a field edge.
    for i in 0..54 {
        let bad = format!("{}é{}", &REMOTE[..i], &REMOTE[i + 2..]);
        assert!(TraceParent::parse(&bad).is_none());
    }
}

#[test]
fn all_flag_values_only_propagate_the_sampled_bit() {
    for flags in 0..=255 {
        let header = format!("{}{:02x}", &REMOTE[..53], flags);
        let parsed = TraceParent::parse(&header).unwrap();
        assert_eq!(parsed.sampled, flags & 1 != 0);
        assert_eq!(
            parsed.header(),
            format!("{}{:02x}", &REMOTE[..53], flags & 1)
        );
    }
}

#[test]
fn link_mode_keeps_the_local_trace_and_attaches_one_remote_link() {
    let fresh = TraceParent::parse(FRESH).unwrap();
    let ctx = Context::request(fresh, TraceParent::parse(REMOTE), ParentMode::default());
    assert_eq!(ctx.current(), fresh);
    let json = encode(&[server(ctx)]);
    assert!(!json.contains("parentSpanId"));
    assert!(json.contains("\"links\":[{\"traceId\":\"4bf92f3577b34da6a3ce929d0e0e4736\""));
    assert!(json.contains("\"flags\":769")); // remote link + sampled
    assert_eq!(json.matches("\"links\"").count(), 1);
}

#[test]
fn continue_mode_inherits_only_the_remote_trace_and_parent() {
    let fresh = TraceParent::parse(FRESH).unwrap();
    let remote = TraceParent::parse(REMOTE).unwrap();
    let ctx = Context::request(fresh, Some(remote), ParentMode::Continue);
    assert_eq!(ctx.current().trace_id, remote.trace_id);
    assert_eq!(ctx.current().span_id, fresh.span_id);
    let json = encode(&[server(ctx)]);
    assert!(json.contains("\"parentSpanId\":\"00f067aa0ba902b7\""));
    assert!(json.contains("\"flags\":769")); // known remote parent + sampled
    assert!(!json.contains("\"links\""));
}

#[test]
fn remote_sampling_does_not_override_the_hosts_recording_decision() {
    let remote = TraceParent {
        sampled: false,
        ..TraceParent::parse(REMOTE).unwrap()
    };
    let fresh = TraceParent::parse(FRESH).unwrap();
    for mode in [ParentMode::Link, ParentMode::Continue] {
        let context = Context::request(fresh, Some(remote), mode);
        assert!(context.current().sampled);
        assert!(
            context
                .child(SpanId::from_bytes([7; 8]).unwrap())
                .current()
                .sampled
        );
    }
}

#[test]
fn absent_or_invalid_remote_context_starts_a_root_in_both_modes() {
    for mode in [ParentMode::Link, ParentMode::Continue] {
        let ctx = Context::request(
            TraceParent::parse(FRESH).unwrap(),
            TraceParent::parse("bad"),
            mode,
        );
        let json = encode(&[server(ctx)]);
        assert_eq!(ctx.current(), TraceParent::parse(FRESH).unwrap());
        assert!(!json.contains("parentSpanId"));
        assert!(!json.contains("\"links\""));
    }
}

#[test]
fn local_children_share_trace_use_fresh_span_ids_and_do_not_copy_links() {
    let parent = Context::request(
        TraceParent::parse(FRESH).unwrap(),
        TraceParent::parse(REMOTE),
        ParentMode::Link,
    );
    let child = parent.child(SpanId::from_bytes([3; 8]).unwrap());
    assert_eq!(child.current().trace_id, parent.current().trace_id);
    assert_ne!(child.current().span_id, parent.current().span_id);
    let json = encode(&[server(child)]);
    assert!(json.contains("\"parentSpanId\":\"2222222222222222\""));
    assert!(json.contains("\"flags\":257")); // known local parent + sampled
    assert!(!json.contains("\"links\""));
    assert_eq!(
        child.current().header(),
        "00-11111111111111111111111111111111-0303030303030303-01"
    );
}

#[test]
fn unknown_method_and_error_categories_do_not_reflect_untrusted_text() {
    let private = "PRIVATE /users/alice@example.test?token=secret";
    let span = Span::new(
        root(),
        Operation::HttpServer {
            method: Method::from_http(private),
            status: StatusCode::new(500).unwrap(),
        },
        1,
        2,
        Some(Failure::Trap),
    )
    .unwrap();
    let json = encode(&[span]);
    assert!(!json.contains(private));
    assert!(json.contains("\"stringValue\":\"_OTHER\""));
    assert!(json.contains("\"stringValue\":\"trap\""));
    assert!(json.contains("\"status\":{\"code\":2}"));
    for forbidden in [
        "http.route",
        "url.path",
        "query.text",
        "tracestate",
        "baggage",
        "Authorization",
        "Cookie",
        "message",
    ] {
        assert!(!json.contains(forbidden), "unexpected field {forbidden}");
    }
}

#[test]
fn database_labels_are_fixed_and_query_identity_is_bounded_hex() {
    let span = Span::new(
        root(),
        Operation::Database {
            system: Database::Postgres,
            operation: DbOperation::Select,
            query_id: Some(QueryId([0xab; 8])),
        },
        1,
        2,
        Some(Failure::Database),
    )
    .unwrap();
    let json = encode(&[span]);
    for value in [
        "postgresql",
        "select",
        "abababababababab",
        "punk.query.id",
        "db.operation.name",
    ] {
        assert!(json.contains(value));
    }
    assert!(json.contains("\"kind\":3"));
    let mongo = Span::new(
        root(),
        Operation::Database {
            system: Database::Mongo,
            operation: DbOperation::Aggregate,
            query_id: None,
        },
        1,
        2,
        None,
    )
    .unwrap();
    let json = encode(&[mongo]);
    assert!(json.contains("mongodb"));
    assert!(!json.contains("punk.query.id"));
}

#[test]
fn client_host_does_not_accept_urls_paths_credentials_or_control_characters() {
    for bad in [
        "",
        "https://api.test/path",
        "alice@api.test",
        "api.test?key=x",
        "api.test\r\nCookie:x",
        "api.test/private",
    ] {
        assert_eq!(ServerAddress::new(bad), Err(Error::InvalidServerAddress));
    }
    assert!(ServerAddress::new(&"a".repeat(254)).is_err());
    assert!(ServerAddress::new("::1").is_ok());
    let client = Span::new(
        root(),
        Operation::HttpClient {
            method: Method::Post,
            server: ServerAddress::new("api.test").unwrap(),
            port: 443,
            status: Some(StatusCode::new(201).unwrap()),
        },
        1,
        2,
        None,
    )
    .unwrap();
    let json = encode(&[client]);
    assert!(json.contains("\"server.address\""));
    assert!(json.contains("\"intValue\":\"443\""));
    assert!(!json.contains("url."));
}

#[test]
fn trusted_service_metadata_is_bounded_and_json_escaped() {
    assert!(ServiceName::new("").is_err());
    assert!(ServiceName::new(&"x".repeat(256)).is_ok());
    assert!(ServiceName::new(&"x".repeat(257)).is_err());
    assert!(ServiceName::new(&"é".repeat(128)).is_ok());
    assert!(ServiceName::new(&"é".repeat(129)).is_err());
    let service = ServiceName::new("quote\" slash\\ line\n tab\t nul\0 π").unwrap();
    let json = encode_traces(&service, &[]).unwrap();
    assert!(json.contains("quote\\\" slash\\\\ line\\u000a tab\\u0009 nul\\u0000 π"));
    assert!(!json.contains('\n'));
}

#[test]
fn integer_wire_types_keep_full_precision_and_enums_are_numbers() {
    let span = Span::new(
        root(),
        Operation::HttpServer {
            method: Method::Get,
            status: StatusCode::new(200).unwrap(),
        },
        u64::MAX - 1,
        u64::MAX,
        None,
    )
    .unwrap();
    let json = encode(&[span]);
    assert!(json.contains("\"startTimeUnixNano\":\"18446744073709551614\""));
    assert!(json.contains("\"endTimeUnixNano\":\"18446744073709551615\""));
    assert!(json.contains("\"intValue\":\"200\""));
    assert!(json.contains("\"kind\":2"));
    assert!(json.contains("\"status\":{\"code\":0}"));
}

#[test]
fn invalid_status_and_time_range_fail_without_reflecting_input() {
    for code in [0, 99, 600, u16::MAX] {
        assert_eq!(StatusCode::new(code), Err(Error::InvalidStatusCode));
    }
    let operation = Operation::HttpServer {
        method: Method::Get,
        status: StatusCode::new(200).unwrap(),
    };
    assert_eq!(
        Span::new(root(), operation.clone(), 2, 1, None),
        Err(Error::InvalidTimeRange)
    );
    assert!(Span::new(root(), operation, 1, 1, None).is_ok());
}

#[test]
fn batch_size_is_bounded_before_encoding() {
    let service = ServiceName::new("bounded").unwrap();
    let mut spans = vec![server(root()); MAX_BATCH_SPANS];
    let json = encode_traces(&service, &spans).unwrap();
    assert!(json.len() <= MAX_PAYLOAD_BYTES);
    spans.push(server(root()));
    assert_eq!(encode_traces(&service, &spans), Err(Error::TooManySpans));
}

#[test]
fn client_without_response_omits_status_instead_of_inventing_a_server_error() {
    let span = Span::new(
        root(),
        Operation::HttpClient {
            method: Method::Get,
            server: ServerAddress::new("api.test").unwrap(),
            port: 443,
            status: None,
        },
        1,
        2,
        Some(Failure::Network),
    )
    .unwrap();
    let json = encode(&[span]);
    assert!(!json.contains("http.response.status_code"));
    assert!(json.contains("\"error.type\""));
    assert!(json.contains("\"stringValue\":\"network\""));
}
