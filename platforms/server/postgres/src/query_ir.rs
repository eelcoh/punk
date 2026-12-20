//! Validate and render the direct-read subset of query IR v1.
use punk_server::capabilities::Json;

/// Return each original encoding and its SQL, in manifest order.
/// A missing list is valid for apps compiled before query IR.
pub fn render_manifest(manifest: &str) -> Result<Vec<(String, String)>, String> {
    let manifest = Json::parse(manifest)?;
    let Some(list) = manifest.get("postgres_query_ir") else {
        return Ok(Vec::new());
    };
    let Json::Array(list) = list else {
        return Err("postgres_query_ir must be an array".into());
    };
    list.iter()
        .enumerate()
        .map(|(index, entry)| {
            let render = || {
                let Json::String(encoded) = entry else {
                    return Err("expected an encoded query string".into());
                };
                Ok((
                    encoded.clone(),
                    render_read(encoded, manifest.get("postgres_schema"))?,
                ))
            };
            render().map_err(|message: String| format!("postgres_query_ir[{index}]: {message}"))
        })
        .collect()
}

fn render_read(encoded: &str, schema: Option<&Json>) -> Result<String, String> {
    let query = Json::parse(encoded)?;
    match query.get("version") {
        Some(Json::Number(version)) if version == "1" => {}
        Some(Json::Number(version)) => {
            return Err(format!(
                "unsupported query IR version {version}; expected 1"
            ));
        }
        _ => return Err("query IR version must be 1".into()),
    }
    if text(query.get("operation")) != Some("select") {
        return Err("unsupported query IR operation; expected select".into());
    }
    let table = text(query.get("table")).ok_or("table must be a string")?;
    let Some(Json::Object(declared)) = schema.and_then(|schema| schema.get(table)) else {
        return Err(format!("undeclared table {table:?}"));
    };
    let Some(Json::Array(columns)) = query.get("columns") else {
        return Err("columns must be an array".into());
    };
    if columns.is_empty()
        || !declared
            .iter()
            .map(|(name, _)| Some(name.as_str()))
            .eq(columns.iter().map(|column| text(Some(column))))
    {
        return Err(format!(
            "columns must match the declared order for table {table:?}"
        ));
    }
    let Some(Json::Bool(first)) = query.get("first") else {
        return Err("first must be a boolean".into());
    };
    let rendered_columns = declared
        .iter()
        .map(|(name, _)| identifier(name))
        .collect::<Result<Vec<_>, _>>()?
        .join(", ");
    let sql_table = identifier(table)?;
    let canonical_columns = declared
        .iter()
        .map(|(name, _)| format!(r#""{name}""#))
        .collect::<Vec<_>>()
        .join(",");
    let orders = match (query.get("order"), query.get("orders")) {
        (None, None) => &[][..],
        (Some(order), None) => std::slice::from_ref(order),
        (None, Some(Json::Array(orders))) if orders.len() > 1 => orders,
        _ => return Err("expected one order object or a list of multiple orders".into()),
    };
    let mut order_tokens = Vec::new();
    let mut order_terms = Vec::new();
    for order in orders {
        let column = text(order.get("column")).ok_or("order column must be a string")?;
        if !declared.iter().any(|(name, _)| name == column) {
            return Err(format!("undeclared order column {column:?}"));
        }
        let Some(Json::Bool(descending)) = order.get("descending") else {
            return Err("order descending must be a boolean".into());
        };
        let sql_column = identifier(column)?;
        let direction = if *descending { "DESC" } else { "ASC" };
        order_tokens.push(format!(
            r#"{{"column":"{column}","descending":{descending}}}"#
        ));
        order_terms.push(format!("{sql_column} {direction}"));
    }
    let order_ir = match order_tokens.as_slice() {
        [] => String::new(),
        [order] => format!(r#","order":{order}"#),
        orders => format!(r#","orders":[{}]"#, orders.join(",")),
    };
    let order_sql = if order_terms.is_empty() {
        String::new()
    } else {
        format!(" ORDER BY {}", order_terms.join(", "))
    };
    let (limit_ir, limit_sql) = match query.get("limit") {
        None => ("", ""),
        Some(Json::Number(slot)) if slot == "1" && !*first => (r#","limit":1"#, " LIMIT $1"),
        Some(_) => {
            return Err("limit must name integer parameter slot 1 on an all-rows read".into());
        }
    };
    let mut offset_ir = String::new();
    let mut offset_sql = String::new();
    if let Some(offset) = query.get("offset") {
        let expected = if limit_ir.is_empty() { "1" } else { "2" };
        if !matches!(offset, Json::Number(slot) if slot == expected) {
            return Err(format!(
                "offset must name integer parameter slot {expected}"
            ));
        }
        offset_ir = format!(r#","offset":{expected}"#);
        offset_sql = format!(" OFFSET ${expected}");
    }
    let first_sql = if *first { " LIMIT 1" } else { "" };
    let canonical = format!(
        r#"{{"version":1,"operation":"select","table":"{table}","columns":[{canonical_columns}],"first":{first}{order_ir}{limit_ir}{offset_ir}}}"#
    );
    if canonical != encoded {
        return Err("query IR is not in canonical form".into());
    }
    Ok(format!(
        "SELECT {rendered_columns} FROM {sql_table}{order_sql}{limit_sql}{offset_sql}{first_sql}"
    ))
}

fn text(value: Option<&Json>) -> Option<&str> {
    match value {
        Some(Json::String(value)) => Some(value),
        _ => None,
    }
}

fn identifier(name: &str) -> Result<String, String> {
    let mut bytes = name.bytes();
    if !matches!(bytes.next(), Some(b'a'..=b'z' | b'_'))
        || !bytes.all(|byte| matches!(byte, b'a'..=b'z' | b'0'..=b'9' | b'_'))
    {
        return Err(format!("invalid SQL identifier {name:?}"));
    }
    Ok(if KEYWORDS.contains(&name) {
        format!(r#""{name}""#)
    } else {
        name.into()
    })
}

// Keep the spelling in sync with sql_keywords in src/punk/query.zig.
const KEYWORDS: &[&str] = &[
    "all",
    "analyse",
    "analyze",
    "and",
    "any",
    "array",
    "as",
    "asc",
    "asymmetric",
    "both",
    "case",
    "cast",
    "check",
    "collate",
    "column",
    "constraint",
    "create",
    "current_date",
    "current_role",
    "current_time",
    "current_timestamp",
    "current_user",
    "default",
    "deferrable",
    "desc",
    "distinct",
    "do",
    "else",
    "end",
    "except",
    "false",
    "fetch",
    "for",
    "foreign",
    "from",
    "grant",
    "group",
    "having",
    "in",
    "initially",
    "intersect",
    "into",
    "lateral",
    "leading",
    "limit",
    "localtime",
    "localtimestamp",
    "not",
    "null",
    "offset",
    "on",
    "only",
    "or",
    "order",
    "placing",
    "primary",
    "references",
    "returning",
    "select",
    "session_user",
    "some",
    "symmetric",
    "table",
    "then",
    "to",
    "trailing",
    "true",
    "union",
    "unique",
    "user",
    "using",
    "variadic",
    "when",
    "where",
    "window",
    "with",
];

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn renders_direct_read_parity_corpus() {
        let schema = Json::parse(include_str!(
            "../tests/fixtures/query-ir-direct-schema.json"
        ))
        .unwrap();
        for line in include_str!("../tests/fixtures/query-ir-direct.tsv").lines() {
            let (encoded, legacy_sql) = line.split_once('\t').unwrap();
            assert_eq!(render_read(encoded, Some(&schema)).unwrap(), legacy_sql);
        }
    }

    #[test]
    fn rejects_invalid_offset_slots() {
        let schema = Json::parse(r#"{"notes":{"id":{}}}"#).unwrap();
        let head =
            r#"{"version":1,"operation":"select","table":"notes","columns":["id"],"first":false"#;
        for (suffix, expected) in [
            (
                r#","offset":2}"#,
                "offset must name integer parameter slot 1",
            ),
            (
                r#","offset":"1"}"#,
                "offset must name integer parameter slot 1",
            ),
            (
                r#","limit":1,"offset":1}"#,
                "offset must name integer parameter slot 2",
            ),
        ] {
            assert_eq!(
                render_read(&format!("{head}{suffix}"), Some(&schema)).unwrap_err(),
                expected
            );
        }
    }

    #[test]
    fn rejects_invalid_limit_slots() {
        let schema = Json::parse(r#"{"notes":{"id":{}}}"#).unwrap();
        let head = r#"{"version":1,"operation":"select","table":"notes","columns":["id"]"#;
        for suffix in [
            r#","first":false,"limit":2}"#,
            r#","first":false,"limit":"1"}"#,
            r#","first":true,"limit":1}"#,
        ] {
            assert!(
                render_read(&format!("{head}{suffix}"), Some(&schema))
                    .unwrap_err()
                    .contains("limit must name integer parameter slot 1")
            );
        }
    }

    #[test]
    fn rejects_invalid_order_encoding() {
        let schema = Json::parse(r#"{"notes":{"id":{}}}"#).unwrap();
        let head = r#"{"version":1,"operation":"select","table":"notes","columns":["id"]"#;
        for suffix in [
            r#","first":false,"order":{"column":"id"}}"#,
            r#","first":false,"order":{"column":"id","descending":"false"}}"#,
        ] {
            assert_eq!(
                render_read(&format!("{head}{suffix}"), Some(&schema)).unwrap_err(),
                "order descending must be a boolean"
            );
        }
        let misplaced =
            format!(r#"{head},"order":{{"column":"id","descending":false}},"first":false}}"#);
        assert_eq!(
            render_read(&misplaced, Some(&schema)).unwrap_err(),
            "query IR is not in canonical form"
        );
    }

    #[test]
    fn rejects_noncanonical_bytes() {
        let schema = Json::parse(r#"{"notes":{"id":{}}}"#).unwrap();
        let ir =
            r#"{ "version":1,"operation":"select","table":"notes","columns":["id"],"first":false}"#;
        assert_eq!(
            render_read(ir, Some(&schema)).unwrap_err(),
            "query IR is not in canonical form"
        );
        let duplicate = ir.replace(r#""first":false"#, r#""table":"notes","first":false"#);
        assert!(render_read(&duplicate, Some(&schema)).is_err());
    }

    #[test]
    fn renders_the_manifest_read_with_keyword_quoting() {
        let encoded = r#"{"version":1,"operation":"select","table":"notes","columns":["note_id","user"],"first":true}"#;
        let manifest = r#"{"postgres_schema":{"notes":{"note_id":{},"user":{}}},"postgres_query_ir":["{\"version\":1,\"operation\":\"select\",\"table\":\"notes\",\"columns\":[\"note_id\",\"user\"],\"first\":true}"]}"#;
        assert_eq!(
            render_manifest(manifest).unwrap(),
            [(
                encoded.into(),
                r#"SELECT note_id, "user" FROM notes LIMIT 1"#.into()
            )]
        );
        assert!(render_manifest("{}").unwrap().is_empty());
    }

    #[test]
    fn rejects_unknown_versions_and_wrong_columns() {
        let schema = Json::parse(r#"{"notes":{"id":{}}}"#).unwrap();
        let ir =
            r#"{"version":2,"operation":"select","table":"notes","columns":["id"],"first":false}"#;
        assert!(
            render_read(ir, Some(&schema))
                .unwrap_err()
                .contains("unsupported query IR version 2")
        );
        let ir = ir.replace(":2", ":1").replace("id", "unknown");
        assert!(
            render_read(&ir, Some(&schema))
                .unwrap_err()
                .contains("declared order")
        );
    }
}
