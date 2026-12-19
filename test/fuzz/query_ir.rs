// Run with rustc --test. Use the actual host parser and Postgres renderer.
extern crate self as punk_server;

#[path = "../../platforms/server/host/src/capabilities.rs"]
pub mod capabilities;
#[path = "../../platforms/server/postgres/src/query_ir.rs"]
pub mod query_ir;

#[test]
fn fuzz_direct_read_encodings() {
    let schema =
        include_str!("../../platforms/server/postgres/tests/fixtures/query-ir-direct-schema.json");
    let mut state = 0x6817_395a_u32;
    let corpus = include_str!("../../src/punk/query-ir-direct.tsv");
    let render = |ir: &str| {
        let escaped = ir
            .replace('\\', "\\\\")
            .replace('"', "\\\"")
            .replace('\n', "\\n")
            .replace('\t', "\\t");
        query_ir::render_manifest(&format!(
            r#"{{"postgres_schema":{schema},"postgres_query_ir":["{escaped}"]}}"#
        ))
    };
    for line in corpus.lines() {
        let (encoded, sql) = line.split_once('\t').unwrap();
        assert_eq!(render(encoded).unwrap(), [(encoded.into(), sql.into())]);

        for _ in 0..10_000 {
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
                let expected = corpus
                    .lines()
                    .filter_map(|line| line.split_once('\t'))
                    .find_map(|(ir, sql)| (ir == mutated).then_some(sql))
                    .unwrap_or_else(|| panic!("accepted unexpected IR: {mutated}"));
                assert_eq!(queries, [(mutated, expected.into())]);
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
