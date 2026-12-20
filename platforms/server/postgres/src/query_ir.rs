//! Validate and render the table query subset of query IR v1.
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
                    render_query(encoded, manifest.get("postgres_schema"))?,
                ))
            };
            render().map_err(|message: String| format!("postgres_query_ir[{index}]: {message}"))
        })
        .collect()
}

fn render_query(encoded: &str, schema: Option<&Json>) -> Result<String, String> {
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
    let operation = match text(query.get("operation")) {
        Some(operation @ ("select" | "delete" | "insert" | "update")) => operation,
        _ => {
            return Err(
                "unsupported query IR operation; expected select, delete, insert or update".into(),
            );
        }
    };
    if matches!(operation, "delete" | "update")
        && (query.get("first") != Some(&Json::Bool(false))
            || ["projection", "order", "orders", "limit", "offset"]
                .iter()
                .any(|key| query.get(key).is_some()))
    {
        return Err(format!("{operation} cannot use read-only fields"));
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
    if operation == "insert" {
        return render_insert(
            encoded,
            &query,
            table,
            declared.iter().map(|(name, _)| name.as_str()),
        );
    }
    let Some(Json::Bool(first)) = query.get("first") else {
        return Err("first must be a boolean".into());
    };
    let mut projection_ir = String::new();
    let rendered_columns = if let Some(projection) = query.get("projection") {
        let Json::Array(outputs) = projection else {
            return Err("projection must be an array".into());
        };
        if outputs.is_empty() {
            return Err("projection must contain at least one column".into());
        }
        let mut tokens = Vec::new();
        let mut terms = Vec::new();
        for output in outputs {
            let column = text(output.get("column")).ok_or("projection column must be a string")?;
            if !declared.iter().any(|(name, _)| name == column) {
                return Err(format!("undeclared projection column {column:?}"));
            }
            let alias = text(output.get("alias")).ok_or("projection alias must be a string")?;
            let sql_column = identifier(column)?;
            let sql_alias = identifier(alias)?;
            tokens.push(format!(r#"{{"column":"{column}","alias":"{alias}"}}"#));
            if column == alias {
                terms.push(sql_column);
            } else {
                terms.push(format!("{sql_column} AS {sql_alias}"));
            }
        }
        projection_ir = format!(r#","projection":[{}]"#, tokens.join(","));
        terms.join(", ")
    } else {
        declared
            .iter()
            .map(|(name, _)| identifier(name))
            .collect::<Result<Vec<_>, _>>()?
            .join(", ")
    };
    let sql_table = identifier(table)?;
    let canonical_columns = declared
        .iter()
        .map(|(name, _)| format!(r#""{name}""#))
        .collect::<Vec<_>>()
        .join(",");
    let mut filter_ir = String::new();
    let mut filter_sql = String::new();
    let mut next_slot = 1;
    let mut assignments_ir = String::new();
    let mut assignments_sql = Vec::new();
    if operation == "update" {
        let Some(Json::Array(assignments)) = query.get("assignments") else {
            return Err("assignments must be an array".into());
        };
        if assignments.is_empty() {
            return Err("update must contain at least one assignment".into());
        }
        let mut names = Vec::new();
        for assignment in assignments {
            let column = text(Some(assignment)).ok_or("assignment must name a column")?;
            if !declared.iter().any(|(name, _)| name == column) || names.contains(&column) {
                return Err(format!("invalid or repeated assignment column {column:?}"));
            }
            names.push(column);
            assignments_sql.push(format!("{} = ${next_slot}", identifier(column)?));
            next_slot += 1;
        }
        let columns = names
            .iter()
            .map(|column| format!(r#""{column}""#))
            .collect::<Vec<_>>()
            .join(",");
        assignments_ir = format!(r#","assignments":[{columns}]"#);
    }
    let single = render_direct_filter(&query, declared, &mut next_slot)?;
    if let Some(filters) = query.get("filters") {
        let Json::Array(filters) = filters else {
            return Err("filters must be an array".into());
        };
        if filters.len() < 2 || single.is_some() {
            return Err("filters requires at least two predicates and no single filter".into());
        }
        let mut terms = Vec::new();
        let mut tokens = Vec::new();
        for filter in filters {
            let (ir, sql) = render_direct_filter(filter, declared, &mut next_slot)?
                .ok_or("missing predicate in filters")?;
            tokens.push(format!("{{{ir}}}"));
            terms.push(sql);
        }
        filter_ir = format!(r#","filters":[{}]"#, tokens.join(","));
        filter_sql = format!(" WHERE {}", terms.join(" AND "));
    } else if let Some((ir, sql)) = single {
        filter_ir = format!(",{ir}");
        filter_sql = format!(" WHERE {sql}");
    }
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
    let mut limit_ir = String::new();
    let mut limit_sql = String::new();
    if let Some(limit) = query.get("limit") {
        if *first || !matches!(limit, Json::Number(slot) if slot == &next_slot.to_string()) {
            return Err(format!(
                "limit must name integer parameter slot {next_slot} on an all-rows read"
            ));
        }
        limit_ir = format!(r#","limit":{next_slot}"#);
        limit_sql = format!(" LIMIT ${next_slot}");
        next_slot += 1;
    }
    let mut offset_ir = String::new();
    let mut offset_sql = String::new();
    if let Some(offset) = query.get("offset") {
        if !matches!(offset, Json::Number(slot) if slot == &next_slot.to_string()) {
            return Err(format!(
                "offset must name integer parameter slot {next_slot}"
            ));
        }
        offset_ir = format!(r#","offset":{next_slot}"#);
        offset_sql = format!(" OFFSET ${next_slot}");
    }
    let first_sql = if *first { " LIMIT 1" } else { "" };
    let canonical = format!(
        r#"{{"version":1,"operation":"{operation}","table":"{table}","columns":[{canonical_columns}],"first":{first}{projection_ir}{assignments_ir}{filter_ir}{order_ir}{limit_ir}{offset_ir}}}"#
    );
    if canonical != encoded {
        return Err("query IR is not in canonical form".into());
    }
    if operation == "delete" {
        return Ok(format!("DELETE FROM {sql_table}{filter_sql}"));
    }
    if operation == "update" {
        return Ok(format!(
            "UPDATE {sql_table} SET {}{filter_sql}",
            assignments_sql.join(", ")
        ));
    }
    Ok(format!(
        "SELECT {rendered_columns} FROM {sql_table}{filter_sql}{order_sql}{limit_sql}{offset_sql}{first_sql}"
    ))
}

fn render_direct_filter(
    node: &Json,
    declared: &[(String, Json)],
    next_slot: &mut usize,
) -> Result<Option<(String, String)>, String> {
    let filter = match (node.get("equal"), node.get("comparison")) {
        (Some(equal), None) => Some(("equal", equal, None, "=")),
        (None, Some(comparison)) => {
            let operator = text(comparison.get("operator")).ok_or("missing comparison operator")?;
            let sql_operator = match operator {
                "ne" => "<>",
                "lt" => "<",
                "le" => "<=",
                "gt" => ">",
                "ge" => ">=",
                _ => return Err("unsupported comparison operator".into()),
            };
            Some(("comparison", comparison, Some(operator), sql_operator))
        }
        (None, None) => None,
        _ => return Err("only one direct filter is allowed".into()),
    };
    if let Some((key, predicate, operator, sql_operator)) = filter {
        if node.get("null_test").is_some() {
            return Err("only one direct filter is allowed".into());
        }
        let column = text(predicate.get("column")).ok_or("filter column must be a string")?;
        let (_, definition) = declared
            .iter()
            .find(|(name, _)| name == column)
            .ok_or_else(|| format!("undeclared filter column {column:?}"))?;
        let parameter_type =
            text(predicate.get("type")).ok_or("filter parameter type must be a string")?;
        if !matches!(
            parameter_type,
            "str" | "int" | "float" | "bool" | "posix" | "uuid" | "dec"
        ) || text(definition.get("type")) != Some(parameter_type)
        {
            return Err("filter parameter type must match the column".into());
        }
        let sql_operator = match (definition.get("nullable"), operator) {
            (Some(Json::Bool(false)), _) => sql_operator,
            (Some(Json::Bool(true)), None) => "IS NOT DISTINCT FROM",
            (Some(Json::Bool(true)), Some("ne")) => "IS DISTINCT FROM",
            (Some(Json::Bool(true)), _) => return Err("a nullable column has no order".into()),
            _ => return Err("filter column must declare nullability".into()),
        };
        if !matches!(predicate.get("slot"), Some(Json::Number(slot)) if slot == &next_slot.to_string())
        {
            return Err(format!("filter must name parameter slot {next_slot}"));
        }
        let sql_column = identifier(column)?;
        let operator_ir =
            operator.map_or_else(String::new, |name| format!(r#","operator":"{name}""#));
        let ir = format!(
            r#""{key}":{{"column":"{column}","slot":{next_slot},"type":"{parameter_type}"{operator_ir}}}"#
        );
        let sql = format!("{sql_column} {sql_operator} ${next_slot}");
        *next_slot += 1;
        return Ok(Some((ir, sql)));
    }
    if let Some(null_test) = node.get("null_test") {
        let column = text(null_test.get("column")).ok_or("null test must name a column")?;
        if !declared.iter().any(|(name, definition)| {
            name == column && definition.get("nullable") == Some(&Json::Bool(true))
        }) {
            return Err("null test must name a declared nullable column".into());
        }
        let Some(Json::Bool(negated)) = null_test.get("negated") else {
            return Err("null test negation must be a boolean".into());
        };
        let sql_column = identifier(column)?;
        let not = if *negated { "NOT " } else { "" };
        let sql = format!("{sql_column} IS {not}NULL");
        let ir = format!(r#""null_test":{{"column":"{column}","negated":{negated}}}"#);
        return Ok(Some((ir, sql)));
    }
    Ok(None)
}

fn render_insert<'a>(
    encoded: &str,
    query: &Json,
    table: &str,
    columns: impl Iterator<Item = &'a str> + Clone,
) -> Result<String, String> {
    let Some(Json::Bool(ignore_conflict)) = query.get("ignore_conflict") else {
        return Err("ignore_conflict must be a boolean".into());
    };
    let slots: Vec<_> = (1..=columns.clone().count())
        .map(|slot| slot.to_string())
        .collect();
    let canonical_columns = columns
        .clone()
        .map(|name| format!(r#""{name}""#))
        .collect::<Vec<_>>()
        .join(",");
    let canonical_slots = slots.join(",");
    let canonical = format!(
        r#"{{"version":1,"operation":"insert","table":"{table}","columns":[{canonical_columns}],"slots":[{canonical_slots}],"ignore_conflict":{ignore_conflict}}}"#
    );
    if canonical != encoded {
        return Err("insert query IR is not in canonical form".into());
    }
    let table = identifier(table)?;
    let columns = columns
        .map(identifier)
        .collect::<Result<Vec<_>, _>>()?
        .join(", ");
    let params = slots
        .iter()
        .map(|slot| format!("${slot}"))
        .collect::<Vec<_>>()
        .join(", ");
    let conflict = if *ignore_conflict {
        " ON CONFLICT DO NOTHING"
    } else {
        ""
    };
    Ok(format!(
        "INSERT INTO {table} ({columns}) VALUES ({params}){conflict}"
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
            assert_eq!(render_query(encoded, Some(&schema)).unwrap(), legacy_sql);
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
                render_query(&format!("{head}{suffix}"), Some(&schema)).unwrap_err(),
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
                render_query(&format!("{head}{suffix}"), Some(&schema))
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
                render_query(&format!("{head}{suffix}"), Some(&schema)).unwrap_err(),
                "order descending must be a boolean"
            );
        }
        let misplaced =
            format!(r#"{head},"order":{{"column":"id","descending":false}},"first":false}}"#);
        assert_eq!(
            render_query(&misplaced, Some(&schema)).unwrap_err(),
            "query IR is not in canonical form"
        );
    }

    #[test]
    fn rejects_noncanonical_bytes() {
        let schema = Json::parse(r#"{"notes":{"id":{}}}"#).unwrap();
        let ir =
            r#"{ "version":1,"operation":"select","table":"notes","columns":["id"],"first":false}"#;
        assert_eq!(
            render_query(ir, Some(&schema)).unwrap_err(),
            "query IR is not in canonical form"
        );
        let duplicate = ir.replace(r#""first":false"#, r#""table":"notes","first":false"#);
        assert!(render_query(&duplicate, Some(&schema)).is_err());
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
            render_query(ir, Some(&schema))
                .unwrap_err()
                .contains("unsupported query IR version 2")
        );
        let ir = ir.replace(":2", ":1").replace("id", "unknown");
        assert!(
            render_query(&ir, Some(&schema))
                .unwrap_err()
                .contains("declared order")
        );
    }
}
