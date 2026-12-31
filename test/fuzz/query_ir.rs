// Run with rustc --test. Use the actual host parser and Postgres renderer.
extern crate self as punk_server;

#[path = "../../platforms/server/host/src/capabilities.rs"]
pub mod capabilities;
#[path = "../../platforms/server/postgres/src/query_ir.rs"]
pub mod query_ir;

#[test]
fn fuzz_query_encodings() {
    let schema =
        include_str!("../../platforms/server/postgres/tests/fixtures/query-ir-direct-schema.json");
    let seed: u32 = std::env::var("FUZZ_SEED")
        .map_or(Ok(1), |value| value.parse())
        .expect("FUZZ_SEED must be a u32");
    let iterations: usize = std::env::var("FUZZ_ITERATIONS")
        .map_or(Ok(3000), |value| value.parse())
        .expect("FUZZ_ITERATIONS must be a usize");
    let mut state = seed.max(1);
    let corpus = include_str!("../../src/punk/query-ir-direct.tsv");
    let render = |ir: &str| {
        let escaped = ir
            .replace('\\', "\\\\")
            .replace('"', "\\\"")
            .replace('\n', "\\n")
            .replace('\t', "\\t");
        query_ir::render_manifest(&format!(
            r#"{{"postgres_schema":{schema},"postgres_keys":{{"notes":["note_id"],"order":["order_id"],"drafts":["draft_id"],"counters":["counter_id"]}},"postgres_query_ir":["{escaped}"]}}"#
        ))
    };
    for (fixture, line) in corpus.lines().enumerate() {
        let (encoded, sql) = line.split_once('\t').unwrap();
        assert_eq!(render(encoded).unwrap(), [(encoded.into(), sql.into())]);

        for case in 0..iterations {
            let mut mutated = encoded.to_owned();
            for _ in 0..(next(&mut state) % 4 + 1) {
                let at = next(&mut state) as usize % (mutated.len() + 1);
                let byte = (b' '..=b'~').nth(next(&mut state) as usize % 95).unwrap();
                match next(&mut state) % 3 {
                    0 => mutated.insert(at, char::from(byte)),
                    1 if at < mutated.len() => {
                        mutated.remove(at);
                    }
                    _ if at < mutated.len() => {
                        mutated.replace_range(at..at + 1, &char::from(byte).to_string());
                    }
                    _ => {}
                }
            }
            if let Ok(queries) = render(&mutated) {
                let context = || format!("seed {seed}, fixture {fixture}, case {case}");
                let expected = corpus
                    .lines()
                    .filter_map(|line| line.split_once('\t'))
                    .find_map(|(ir, sql)| (ir == mutated).then_some(sql));
                let [(returned, sql)] = queries.as_slice() else {
                    panic!("expected one query for {}", context());
                };
                assert_eq!(returned, &mutated, "{}", context());
                if let Some(expected) = expected {
                    assert_eq!(sql, expected, "{}", context());
                } else {
                    // A mutation can create another valid projection alias.
                    // It must still render as one statement without raw SQL punctuation.
                    assert!(
                        sql.starts_with("SELECT ")
                            || sql.starts_with("DELETE FROM ")
                            || sql.starts_with("INSERT INTO ")
                            || sql.starts_with("UPDATE "),
                        "{}",
                        context()
                    );
                    assert!(sql.bytes().all(|byte| matches!(
                        byte, b'a'..=b'z' | b'A'..=b'Z' | b'0'..=b'9' | b' ' | b'_' | b'"' | b',' | b'$' | b'=' | b'<' | b'>' | b'(' | b')' | b'+' | b'-' | b'*' | b'|' | b'.' | b':'
                    )), "{}", context());
                    assert!(!sql.contains("--"), "{}", context());
                    assert_eq!(render(returned).unwrap(), queries, "{}", context());
                }
            }
        }
    }
}

fn next(state: &mut u32) -> u32 {
    *state ^= *state << 13;
    *state ^= *state >> 17;
    *state ^= *state << 5;
    *state
}
