//! Validate and render table query IR v1 and the key-aware v2 contract.
use punk_server::capabilities::Json;

/// Return each original encoding and its SQL, in manifest order.
/// A missing list is valid for apps compiled before query IR.
pub fn render_manifest(manifest: &str) -> Result<Vec<(String, String)>, String> {
    let manifest = Json::parse(manifest)?;
    let v2 = punk_server::capabilities::validate_postgres_keys(&manifest)?;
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
                let query = Json::parse(encoded)?;
                let version = query.get("version");
                if v2 && version != Some(&Json::Number("2".into())) {
                    return Err("all query sites in a composite-key app must use IR v2".into());
                }
                if !v2 && version == Some(&Json::Number("2".into())) {
                    return Err(
                        "unsupported query IR version 2 without matching postgres_keys metadata"
                            .into(),
                    );
                }
                let normalized = if v2 {
                    let tail = encoded
                        .strip_prefix("{\"version\":2,")
                        .ok_or("noncanonical query IR v2 encoding")?;
                    format!("{{\"version\":1,{tail}")
                } else {
                    encoded.clone()
                };
                let sql = render_query(&normalized, manifest.get("postgres_schema"))?;
                if query.get("operation") == Some(&Json::String("update".into()))
                    && let Some(Json::Array(keys)) = query
                        .get("table")
                        .and_then(|table| text(Some(table)))
                        .and_then(|table| {
                            manifest
                                .get("postgres_keys")
                                .and_then(|keys| keys.get(table))
                        })
                {
                    let (field, assignments) =
                        if let Some(Json::Array(a)) = query.get("assignments") {
                            (false, a)
                        } else if let Some(Json::Array(a)) = query.get("set_expressions") {
                            (true, a)
                        } else {
                            return Err("invalid update assignments".into());
                        };
                    for assignment in assignments {
                        let column = if field {
                            assignment.get("column")
                        } else {
                            Some(assignment)
                        };
                        if column.is_some_and(|column| keys.contains(column)) {
                            return Err("an update may not assign a primary-key component".into());
                        }
                    }
                }
                Ok((encoded.clone(), sql))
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
    if let Some(plan) = query.get("plan") {
        if operation != "select" {
            return Err("a read plan is only allowed on select".into());
        }
        return render_read_plan(encoded, &query, plan, schema, table, declared, *first);
    }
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
    let (assignments_ir, assignments_sql) = if operation == "update" {
        render_assignments(&query, declared, &mut next_slot)?
    } else {
        (String::new(), String::new())
    };
    let single = render_direct_filter(&query, declared, &mut next_slot, false)?;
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
            let (ir, sql) = render_direct_filter(filter, declared, &mut next_slot, true)?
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
    let (page_ir, page_sql) = render_pagination(&query, *first, next_slot)?;
    let canonical = format!(
        r#"{{"version":1,"operation":"{operation}","table":"{table}","columns":[{canonical_columns}],"first":{first}{projection_ir}{assignments_ir}{filter_ir}{order_ir}{page_ir}}}"#
    );
    if canonical != encoded {
        return Err("query IR is not in canonical form".into());
    }
    if operation == "delete" {
        return Ok(format!("DELETE FROM {sql_table}{filter_sql}"));
    }
    if operation == "update" {
        return Ok(format!(
            "UPDATE {sql_table} SET {assignments_sql}{filter_sql}"
        ));
    }
    Ok(format!(
        "SELECT {rendered_columns} FROM {sql_table}{filter_sql}{order_sql}{page_sql}"
    ))
}

fn render_direct_filter(
    node: &Json,
    declared: &[(String, Json)],
    next_slot: &mut usize,
    in_chain: bool,
) -> Result<Option<(String, String)>, String> {
    if let Some(predicate) = node.get("predicate") {
        if ["equal", "comparison", "null_test"]
            .iter()
            .any(|key| node.get(key).is_some())
        {
            return Err("only one direct filter is allowed".into());
        }
        let (ir, sql) = render_predicate(
            predicate,
            ExpressionScope::direct(declared),
            next_slot,
            in_chain,
        )?;
        return Ok(Some((format!(r#""predicate":{ir}"#), sql)));
    }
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

#[derive(Clone, Copy, PartialEq, Eq)]
struct ValueType<'a> {
    name: &'a str,
    nullable: bool,
}

impl ValueType<'_> {
    const BOOL: Self = Self {
        name: "bool",
        nullable: false,
    };

    fn numeric(self) -> bool {
        matches!(self.name, "int" | "float" | "dec")
    }

    fn compatible_with(self, other: Self) -> bool {
        self.nullable == other.nullable
            && (self.name == other.name || self.numeric() && other.numeric())
    }
}

fn value_type(node: &Json) -> Result<ValueType<'_>, String> {
    let name = text(node.get("type")).ok_or("expression type must be a string")?;
    if !matches!(
        name,
        "str" | "int" | "float" | "bool" | "posix" | "uuid" | "dec" | "json"
    ) {
        return Err("unsupported expression type".into());
    }
    let Some(Json::Bool(nullable)) = node.get("nullable") else {
        return Err("expression type must declare nullability".into());
    };
    Ok(ValueType {
        name,
        nullable: *nullable,
    })
}

fn render_assignments(
    query: &Json,
    declared: &[(String, Json)],
    next_slot: &mut usize,
) -> Result<(String, String), String> {
    let (key, assignments) = match (query.get("assignments"), query.get("set_expressions")) {
        (Some(Json::Array(assignments)), None) => ("assignments", assignments),
        (None, Some(Json::Array(assignments))) => ("set_expressions", assignments),
        _ => return Err("update requires one array of assignments or set_expressions".into()),
    };
    if assignments.is_empty() {
        return Err("update must contain at least one assignment".into());
    }
    let mut names = Vec::new();
    let mut tokens = Vec::new();
    let mut terms = Vec::new();
    for assignment in assignments {
        let column = text(if key == "assignments" {
            Some(assignment)
        } else {
            assignment.get("column")
        })
        .ok_or("assignment must name a column")?;
        let (_, definition) = declared
            .iter()
            .find(|(name, _)| name == column)
            .filter(|_| !names.contains(&column))
            .ok_or_else(|| format!("invalid or repeated assignment column {column:?}"))?;
        names.push(column);
        let sql_column = identifier(column)?;
        if key == "assignments" {
            tokens.push(format!(r#""{column}""#));
            terms.push(format!("{sql_column} = ${next_slot}"));
            *next_slot += 1;
        } else {
            let value = assignment
                .get("value")
                .ok_or("assignment must contain a value")?;
            let rendered = render_expression(value, declared, next_slot, 0)?;
            if !rendered.ty.compatible_with(value_type(definition)?) {
                return Err(format!(
                    "assignment expression type must match column {column:?}"
                ));
            }
            tokens.push(format!(
                r#"{{"column":"{column}","value":{}}}"#,
                rendered.ir
            ));
            terms.push(format!("{sql_column} = {}", rendered.sql));
        }
    }
    Ok((
        format!(r#","{key}":[{}]"#, tokens.join(",")),
        terms.join(", "),
    ))
}

struct RenderedExpression<'a> {
    ir: String,
    sql: String,
    ty: ValueType<'a>,
}

#[derive(Clone, Copy)]
struct QuerySource<'a> {
    columns: &'a [(String, Json)],
    left: bool,
}

#[derive(Clone, Copy)]
struct ExpressionScope<'a> {
    declared: &'a [(String, Json)],
    sources: &'a [QuerySource<'a>],
    current_join: Option<usize>,
    group: Option<&'a RenderedExpression<'a>>,
}

impl<'a> ExpressionScope<'a> {
    fn direct(declared: &'a [(String, Json)]) -> Self {
        Self {
            declared,
            sources: &[],
            current_join: None,
            group: None,
        }
    }
}

fn render_expression<'a>(
    node: &'a Json,
    declared: &'a [(String, Json)],
    next_slot: &mut usize,
    outer: u8,
) -> Result<RenderedExpression<'a>, String> {
    render_scoped_expression(node, ExpressionScope::direct(declared), next_slot, outer)
}

fn render_scoped_expression<'a>(
    node: &'a Json,
    scope: ExpressionScope<'a>,
    next_slot: &mut usize,
    outer: u8,
) -> Result<RenderedExpression<'a>, String> {
    let Json::Object(fields) = node else {
        return Err("expression must be an object with one tag".into());
    };
    let [(tag, value)] = fields.as_slice() else {
        return Err("expression must have exactly one tag".into());
    };
    let (ir, sql, ty) = match tag.as_str() {
        "column" | "source_column" => {
            if scope.group.is_some() {
                return Err("a grouped expression must use the group key or an aggregate".into());
            }
            let (column, declared, source, nullable) = if tag == "column" {
                if scope.sources.len() > 1 {
                    return Err("a column in a join must name its source".into());
                }
                (
                    text(Some(value)).ok_or("expression column must be a string")?,
                    scope.declared,
                    None,
                    false,
                )
            } else {
                if scope.sources.len() < 2 {
                    return Err("a qualified column needs a join".into());
                }
                let Some(Json::Number(number)) = value.get("source") else {
                    return Err("column source must be an index".into());
                };
                let source: usize = number
                    .parse()
                    .map_err(|_| "column source must be an index")?;
                let entry = scope
                    .sources
                    .get(source)
                    .ok_or("column source is outside the current query")?;
                let column =
                    text(value.get("column")).ok_or("expression column must be a string")?;
                (
                    column,
                    entry.columns,
                    Some(source),
                    entry.left && scope.current_join != Some(source),
                )
            };
            let (_, definition) = declared
                .iter()
                .find(|(name, _)| name == column)
                .ok_or_else(|| format!("undeclared expression column {column:?}"))?;
            let mut ty = value_type(definition)?;
            ty.nullable |= nullable;
            let sql = identifier(column)?;
            if let Some(source) = source {
                (
                    format!(r#""source_column":{{"source":{source},"column":"{column}"}}"#),
                    format!("t{source}.{sql}"),
                    ty,
                )
            } else {
                (format!(r#""column":"{column}""#), sql, ty)
            }
        }
        "parameter" => {
            let ty = value_type(value)?;
            let slot = *next_slot;
            if !matches!(value.get("slot"), Some(Json::Number(number)) if number == &slot.to_string())
            {
                return Err(format!("expression must name parameter slot {slot}"));
            }
            *next_slot += 1;
            (
                format!(
                    r#""parameter":{{"slot":{slot},"type":"{}","nullable":{}}}"#,
                    ty.name, ty.nullable
                ),
                format!("${slot}"),
                ty,
            )
        }
        "boolean" => {
            let Json::Bool(value) = value else {
                return Err("boolean expression must contain a boolean".into());
            };
            (
                format!(r#""boolean":{value}"#),
                if *value {
                    "TRUE".into()
                } else {
                    "FALSE".into()
                },
                ValueType::BOOL,
            )
        }
        "binary" => return render_binary(value, scope, next_slot, outer),
        "group_key" => {
            let group = scope.group.ok_or("group_key requires a GROUP BY clause")?;
            if value != &Json::Bool(true) {
                return Err("group_key must be true".into());
            }
            (r#""group_key":true"#.into(), group.sql.clone(), group.ty)
        }
        "count" => {
            if scope.group.is_none() || value != &Json::Bool(true) {
                return Err("count must be true and requires a GROUP BY clause".into());
            }
            (
                r#""count":true"#.into(),
                "COUNT(*)".into(),
                ValueType {
                    name: "int",
                    nullable: false,
                },
            )
        }
        "aggregate" => {
            if scope.group.is_none() {
                return Err("aggregate requires a GROUP BY clause".into());
            }
            let op = text(value.get("op")).ok_or("aggregate must name an operator")?;
            let operand = value
                .get("operand")
                .ok_or("aggregate must contain an operand")?;
            let ordinary = ExpressionScope {
                group: None,
                ..scope
            };
            let operand = render_scoped_expression(operand, ordinary, next_slot, 0)?;
            if operand.ty.nullable {
                return Err("aggregate operand must be non-nullable".into());
            }
            let (function, cast, name) = match op {
                "min" | "max" if !matches!(operand.ty.name, "bool" | "json") => {
                    (if op == "min" { "MIN" } else { "MAX" }, "", operand.ty.name)
                }
                "sum" | "avg" if operand.ty.numeric() => {
                    let (cast, name) = match operand.ty.name {
                        "dec" => ("", "dec"),
                        "int" if op == "sum" => ("::bigint", "int"),
                        _ => ("::double precision", "float"),
                    };
                    (if op == "sum" { "SUM" } else { "AVG" }, cast, name)
                }
                _ => return Err("unsupported aggregate or operand type".into()),
            };
            (
                format!(r#""aggregate":{{"op":"{op}","operand":{}}}"#, operand.ir),
                format!("{function}({}){cast}", operand.sql),
                ValueType {
                    name,
                    nullable: false,
                },
            )
        }
        "unary" | "is_null" => {
            let operand = value
                .get("operand")
                .ok_or("expression must contain an operand")?;
            let operand = render_scoped_expression(operand, scope, next_slot, 9)?;
            if tag == "is_null" {
                let Some(Json::Bool(negated)) = value.get("negated") else {
                    return Err("null test negation must be a boolean".into());
                };
                if !operand.ty.nullable {
                    return Err("null test expression must be nullable".into());
                }
                let not = if *negated { "NOT " } else { "" };
                let sql = format!("{} IS {not}NULL", operand.sql);
                let sql = if outer > 4 { format!("({sql})") } else { sql };
                (
                    format!(
                        r#""is_null":{{"operand":{},"negated":{negated}}}"#,
                        operand.ir
                    ),
                    sql,
                    ValueType::BOOL,
                )
            } else {
                let (op, prefix) = match text(value.get("op")) {
                    Some("not") if operand.ty == ValueType::BOOL => ("not", "NOT "),
                    // A second leading minus would form a SQL comment.
                    Some("negate") if operand.ty.numeric() && !operand.sql.starts_with('-') => {
                        ("negate", "-")
                    }
                    _ => return Err("unsupported unary expression or operand type".into()),
                };
                (
                    format!(r#""unary":{{"op":"{op}","operand":{}}}"#, operand.ir),
                    format!("{prefix}{}", operand.sql),
                    operand.ty,
                )
            }
        }
        _ => return Err("unsupported expression tag".into()),
    };
    Ok(RenderedExpression {
        ir: format!("{{{ir}}}"),
        sql,
        ty,
    })
}

fn render_binary<'a>(
    value: &'a Json,
    scope: ExpressionScope<'a>,
    next_slot: &mut usize,
    outer: u8,
) -> Result<RenderedExpression<'a>, String> {
    let op = text(value.get("op")).ok_or("binary expression must name an operator")?;
    let (symbol, precedence) = match op {
        "or" => ("OR", 2),
        "and" => ("AND", 3),
        "eq" => ("=", 4),
        "ne" => ("<>", 4),
        "lt" => ("<", 4),
        "le" => ("<=", 4),
        "gt" => (">", 4),
        "ge" => (">=", 4),
        "concat" => ("||", 5),
        "add" => ("+", 6),
        "sub" => ("-", 6),
        "mul" => ("*", 7),
        _ => return Err("unsupported binary operator".into()),
    };
    let left = value
        .get("left")
        .ok_or("binary expression must have a left operand")?;
    let right = value
        .get("right")
        .ok_or("binary expression must have a right operand")?;
    let left = render_scoped_expression(
        left,
        scope,
        next_slot,
        precedence + u8::from(precedence == 4),
    )?;
    let right = render_scoped_expression(
        right,
        scope,
        next_slot,
        precedence + u8::from(precedence >= 4),
    )?;
    let mut sql_operator = symbol;
    let ty = match op {
        "and" | "or" if left.ty == ValueType::BOOL && right.ty == ValueType::BOOL => {
            ValueType::BOOL
        }
        "eq" | "ne" | "lt" | "le" | "gt" | "ge"
            if left.ty.compatible_with(right.ty) && left.ty.name != "json" =>
        {
            if left.ty.nullable {
                sql_operator = match op {
                    "eq" => "IS NOT DISTINCT FROM",
                    "ne" => "IS DISTINCT FROM",
                    _ => return Err("a nullable expression has no order".into()),
                };
            }
            ValueType::BOOL
        }
        "concat" if left.ty == right.ty && left.ty.name == "str" && !left.ty.nullable => left.ty,
        "add" | "sub" | "mul" if left.ty == right.ty && left.ty.numeric() && !left.ty.nullable => {
            left.ty
        }
        _ => return Err("binary expression has incompatible operands".into()),
    };
    let sql = format!("{} {sql_operator} {}", left.sql, right.sql);
    let sql = if precedence < outer {
        format!("({sql})")
    } else {
        sql
    };
    Ok(RenderedExpression {
        ir: format!(
            r#"{{"binary":{{"op":"{op}","left":{},"right":{}}}}}"#,
            left.ir, right.ir
        ),
        sql,
        ty,
    })
}

fn render_pagination(
    query: &Json,
    first: bool,
    mut next_slot: usize,
) -> Result<(String, String), String> {
    let mut ir = String::new();
    let mut sql = String::new();
    if let Some(limit) = query.get("limit") {
        if first || !matches!(limit, Json::Number(slot) if slot == &next_slot.to_string()) {
            return Err(format!(
                "limit must name integer parameter slot {next_slot} on an all-rows read"
            ));
        }
        ir.push_str(&format!(r#","limit":{next_slot}"#));
        sql.push_str(&format!(" LIMIT GREATEST(${next_slot}::bigint, 0)"));
        next_slot += 1;
    }
    if let Some(offset) = query.get("offset") {
        if !matches!(offset, Json::Number(slot) if slot == &next_slot.to_string()) {
            return Err(format!(
                "offset must name integer parameter slot {next_slot}"
            ));
        }
        ir.push_str(&format!(r#","offset":{next_slot}"#));
        sql.push_str(&format!(" OFFSET GREATEST(${next_slot}::bigint, 0)"));
    }
    if first {
        sql.push_str(" LIMIT 1");
    }
    Ok((ir, sql))
}

fn array<'a>(node: &'a Json, field: &str) -> Result<&'a [Json], String> {
    match node.get(field) {
        Some(Json::Array(items)) => Ok(items),
        _ => Err(format!("{field} must be an array")),
    }
}

fn render_predicate(
    predicate: &Json,
    scope: ExpressionScope<'_>,
    next_slot: &mut usize,
    in_chain: bool,
) -> Result<(String, String), String> {
    let expression = predicate
        .get("expression")
        .ok_or("predicate must contain an expression")?;
    let Some(Json::Bool(grouped)) = predicate.get("grouped") else {
        return Err("predicate grouped must be a boolean".into());
    };
    if *grouped
        && (!in_chain || text(expression.get("binary").and_then(|op| op.get("op"))) != Some("or"))
    {
        return Err("only an OR predicate in a filter chain can be grouped".into());
    }
    let rendered = render_scoped_expression(expression, scope, next_slot, 0)?;
    if rendered.ty != ValueType::BOOL {
        return Err("predicate must be a non-nullable boolean".into());
    }
    let ir = format!(r#"{{"expression":{},"grouped":{grouped}}}"#, rendered.ir);
    let sql = if *grouped {
        format!("({})", rendered.sql)
    } else {
        rendered.sql
    };
    Ok((ir, sql))
}

fn render_predicates(
    nodes: &[Json],
    clause: &str,
    scope: ExpressionScope<'_>,
    next_slot: &mut usize,
) -> Result<(String, String), String> {
    let mut ir = Vec::new();
    let mut sql = Vec::new();
    for node in nodes {
        let (token, term) = render_predicate(node, scope, next_slot, nodes.len() > 1)?;
        ir.push(token);
        sql.push(term);
    }
    let sql = if sql.is_empty() {
        String::new()
    } else {
        format!(" {clause} {}", sql.join(" AND "))
    };
    Ok((ir.join(","), sql))
}

fn render_read_plan(
    encoded: &str,
    query: &Json,
    plan: &Json,
    schema: Option<&Json>,
    table: &str,
    declared: &[(String, Json)],
    first: bool,
) -> Result<String, String> {
    let joins = array(plan, "joins")?;
    let group_by = plan.get("group_by");
    let mut sources = vec![QuerySource {
        columns: declared,
        left: false,
    }];
    let mut join_specs = Vec::new();
    for join in joins {
        let table = text(join.get("table")).ok_or("join must name a table")?;
        let Some(Json::Object(columns)) = schema.and_then(|schema| schema.get(table)) else {
            return Err(format!("undeclared join table {table:?}"));
        };
        let Some(Json::Bool(left)) = join.get("left") else {
            return Err("join left must be a boolean".into());
        };
        let on = join.get("on").ok_or("join must contain an on expression")?;
        sources.push(QuerySource {
            columns,
            left: *left,
        });
        join_specs.push((table, *left, on));
    }
    let scope = ExpressionScope {
        declared,
        sources: &sources,
        current_join: None,
        group: None,
    };
    let mut next_slot = 1;
    // The compiler visits the group key once, before the projection and joins.
    let group = group_by
        .map(|key| render_scoped_expression(key, scope, &mut next_slot, 0))
        .transpose()?;
    let grouped = ExpressionScope {
        group: group.as_ref(),
        ..scope
    };
    let (group_ir, group_sql) = match &group {
        Some(key) => (
            format!(r#","group_by":{}"#, key.ir),
            format!(" GROUP BY {}", key.sql),
        ),
        None => (String::new(), String::new()),
    };

    let outputs = array(plan, "projection")?;
    let mut projection_ir = Vec::new();
    let mut projection_sql = Vec::new();
    for output in outputs {
        let alias = text(output.get("alias")).ok_or("output alias must be a string")?;
        let sql_alias = identifier(alias)?;
        let expression = output
            .get("expression")
            .ok_or("output must contain an expression")?;
        let rendered = render_scoped_expression(expression, grouped, &mut next_slot, 0)?;
        projection_ir.push(format!(
            r#"{{"alias":"{alias}","expression":{}}}"#,
            rendered.ir
        ));
        if rendered.sql == sql_alias {
            projection_sql.push(rendered.sql);
        } else {
            projection_sql.push(format!("{} AS {sql_alias}", rendered.sql));
        }
    }

    let mut joins_ir = Vec::new();
    let mut from = identifier(table)?;
    if !joins.is_empty() {
        from.push_str(" t0");
    }
    for (index, (table, left, on)) in (1..).zip(join_specs) {
        let join_scope = ExpressionScope {
            sources: &sources[..=index],
            current_join: Some(index),
            ..scope
        };
        let condition = render_scoped_expression(on, join_scope, &mut next_slot, 0)?;
        if condition.ty != ValueType::BOOL {
            return Err("join condition must be a non-nullable boolean".into());
        }
        let kind = if left { "LEFT JOIN" } else { "JOIN" };
        from.push_str(&format!(
            " {kind} {} t{index} ON {}",
            identifier(table)?,
            condition.sql
        ));
        joins_ir.push(format!(
            r#"{{"table":"{table}","left":{left},"on":{}}}"#,
            condition.ir
        ));
    }

    let (filters_ir, filters_sql) =
        render_predicates(array(plan, "filters")?, "WHERE", scope, &mut next_slot)?;
    let having = array(plan, "having")?;
    if !having.is_empty() && group.is_none() {
        return Err("having requires a GROUP BY clause".into());
    }
    let (having_ir, having_sql) = render_predicates(having, "HAVING", grouped, &mut next_slot)?;
    let mut orders_ir = Vec::new();
    let mut order_terms = Vec::new();
    for order in array(plan, "orders")? {
        let expression = order
            .get("expression")
            .ok_or("order must contain an expression")?;
        let Some(Json::Bool(descending)) = order.get("descending") else {
            return Err("order descending must be a boolean".into());
        };
        let rendered = render_scoped_expression(expression, grouped, &mut next_slot, 0)?;
        if matches!(rendered.ty.name, "bool" | "json") {
            return Err("order expression must have an ordered type".into());
        }
        orders_ir.push(format!(
            r#"{{"expression":{},"descending":{descending}}}"#,
            rendered.ir
        ));
        let direction = if *descending { "DESC" } else { "ASC" };
        order_terms.push(format!("{} {direction}", rendered.sql));
    }
    let order_sql = if order_terms.is_empty() {
        String::new()
    } else {
        format!(" ORDER BY {}", order_terms.join(", "))
    };
    let (page_ir, page_sql) = render_pagination(query, first, next_slot)?;
    let columns = declared
        .iter()
        .map(|(column, _)| format!(r#""{column}""#))
        .collect::<Vec<_>>()
        .join(",");
    let canonical = format!(
        r#"{{"version":1,"operation":"select","table":"{table}","columns":[{columns}],"first":{first},"plan":{{"projection":[{}],"joins":[{}],"filters":[{filters_ir}]{group_ir},"having":[{having_ir}],"orders":[{}]}}{page_ir}}}"#,
        projection_ir.join(","),
        joins_ir.join(","),
        orders_ir.join(",")
    );
    if canonical != encoded {
        return Err("query IR is not in canonical form".into());
    }
    Ok(format!(
        "SELECT {} FROM {from}{filters_sql}{group_sql}{having_sql}{order_sql}{page_sql}",
        projection_sql.join(", ")
    ))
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
    fn renders_a_computed_projection_and_order_for_one_table() {
        let schema = Json::parse(r#"{"items":{"score":{"type":"int","nullable":false}}}"#).unwrap();
        let encoded = concat!(
            r#"{"version":1,"operation":"select","table":"items","columns":["score"],"first":false,"plan":{"#,
            r#""projection":[{"alias":"next","expression":{"binary":{"op":"add","left":{"column":"score"},"right":{"parameter":{"slot":1,"type":"int","nullable":false}}}}}],"#,
            r#""joins":[],"filters":[],"having":[],"orders":[{"expression":{"unary":{"op":"negate","operand":{"column":"score"}}},"descending":false}]}}"#,
        );
        assert_eq!(
            render_query(encoded, Some(&schema)).unwrap(),
            "SELECT score + $1 AS next FROM items ORDER BY -score ASC"
        );
    }

    #[test]
    fn renders_nullable_negation_and_an_empty_projection() {
        let schema = Json::parse(r#"{"items":{"score":{"type":"int","nullable":true}}}"#).unwrap();
        let base = r#"{"version":1,"operation":"select","table":"items","columns":["score"],"first":false,"plan":{"#;
        for (projection, sql) in [
            (
                r#"[{"alias":"next","expression":{"unary":{"op":"negate","operand":{"column":"score"}}}}]"#,
                "SELECT -score AS next FROM items",
            ),
            ("[]", "SELECT  FROM items"),
        ] {
            let encoded = format!(
                r#"{base}"projection":{projection},"joins":[],"filters":[],"having":[],"orders":[]}}}}"#,
            );
            assert_eq!(render_query(&encoded, Some(&schema)).unwrap(), sql);
        }
    }

    #[test]
    fn refuses_undeclared_join_sources_and_wrong_aggregate_types() {
        let schema = Json::parse(include_str!(
            "../tests/fixtures/query-ir-direct-schema.json"
        ))
        .unwrap();
        let fixtures = include_str!("../tests/fixtures/query-ir-direct.tsv");
        let encoded = |needle| {
            fixtures
                .lines()
                .find(|line| line.contains(needle))
                .unwrap()
                .split_once('\t')
                .unwrap()
                .0
        };
        let join = encoded(r#""left":true"#);
        let group = encoded(r#""op":"sum""#);
        for (original, from, to, diagnostic) in [
            (
                join,
                r#""table":"drafts""#,
                r#""table":"missing""#,
                "undeclared join table",
            ),
            (
                join,
                r#""source":1"#,
                r#""source":2"#,
                "column source is outside the current query",
            ),
            (
                group,
                r#""column":"hits""#,
                r#""column":"owner""#,
                "unsupported aggregate or operand type",
            ),
            (
                group,
                r#""count":true"#,
                r#""count":false"#,
                "count must be true",
            ),
        ] {
            let invalid = original.replacen(from, to, 1);
            assert_ne!(original, invalid);
            assert!(
                render_query(&invalid, Some(&schema))
                    .unwrap_err()
                    .contains(diagnostic)
            );
        }
    }

    #[test]
    fn renders_arithmetic_assignments_before_filter_slots() {
        let schema = Json::parse(
            r#"{"counters":{"id":{"type":"int","nullable":false},"value":{"type":"int","nullable":false}}}"#,
        )
        .unwrap();
        let encoded = concat!(
            r#"{"version":1,"operation":"update","table":"counters","columns":["id","value"],"first":false,"set_expressions":["#,
            r#"{"column":"value","value":{"unary":{"op":"negate","operand":{"binary":{"op":"sub","left":{"column":"value"},"right":{"parameter":{"slot":1,"type":"int","nullable":false}}}}}}}],"#,
            r#""equal":{"column":"id","slot":2,"type":"int"}}"#,
        );
        assert_eq!(
            render_query(encoded, Some(&schema)).unwrap(),
            "UPDATE counters SET value = -(value - $1) WHERE id = $2"
        );
        for (original, invalid, diagnostic) in [
            (r#""slot":1"#, r#""slot":2"#, "parameter slot 1"),
            (
                r#""op":"sub""#,
                r#""op":"unknown""#,
                "unsupported binary operator",
            ),
            (
                r#""column":"value"}"#,
                r#""column":"missing"}"#,
                "undeclared expression column",
            ),
            (
                r#""type":"int","nullable":false"#,
                r#""type":"bool","nullable":false"#,
                "incompatible operands",
            ),
        ] {
            let changed = encoded.replacen(original, invalid, 1);
            assert_ne!(changed, encoded);
            assert!(
                render_query(&changed, Some(&schema))
                    .unwrap_err()
                    .contains(diagnostic)
            );
        }
    }

    #[test]
    fn refuses_wrong_types_in_computed_filters_and_assignments() {
        let schema = Json::parse(r#"{"posts":{"title":{"type":"str","nullable":false}}}"#).unwrap();
        for (encoded, diagnostic) in [
            (
                r#"{"version":1,"operation":"select","table":"posts","columns":["title"],"first":false,"predicate":{"expression":{"column":"title"},"grouped":false}}"#,
                "predicate must be a non-nullable boolean",
            ),
            (
                r#"{"version":1,"operation":"update","table":"posts","columns":["title"],"first":false,"set_expressions":[{"column":"title","value":{"boolean":true}}]}"#,
                "assignment expression type must match column",
            ),
        ] {
            assert!(
                render_query(encoded, Some(&schema))
                    .unwrap_err()
                    .contains(diagnostic)
            );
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

#[cfg(test)]
mod composite_keys_tests {
    use super::render_manifest;

    fn manifest(query: &str) -> String {
        let escaped = query.replace('"', "\\\"");
        format!(
            r#"{{"postgres_query_ir_version":2,"postgres_schema":{{"memberships":{{"group":{{"type":"str","nullable":false,"key_order":1}},"member":{{"type":"int","nullable":false,"key_order":2}},"role":{{"type":"str","nullable":false}}}}}},"postgres_keys":{{"memberships":["group","member"]}},"postgres_query_ir":["{escaped}"]}}"#
        )
    }

    #[test]
    fn renders_v2_and_keeps_the_original_cache_identity() {
        let query = r#"{"version":2,"operation":"select","table":"memberships","columns":["group","member","role"],"first":true,"filters":[{"equal":{"column":"group","slot":1,"type":"str"}},{"equal":{"column":"member","slot":2,"type":"int"}}]}"#;
        let rendered = render_manifest(&manifest(query)).unwrap();
        assert_eq!(rendered[0].0, query);
        assert!(rendered[0].1.contains("$1"));
        assert!(rendered[0].1.contains("$2"));
        assert!(rendered[0].1.contains("AND"));
        assert!(
            render_manifest(&manifest(&query.replacen(
                "\"version\":2",
                "\"version\":1",
                1
            )))
            .is_err()
        );
    }

    #[test]
    fn rejects_all_key_assignments_even_if_the_value_would_be_unchanged() {
        for column in ["group", "member"] {
            let query = format!(
                r#"{{"version":2,"operation":"update","table":"memberships","columns":["group","member","role"],"first":false,"assignments":["{column}"]}}"#
            );
            let error = render_manifest(&manifest(&query)).unwrap_err();
            assert!(error.contains("primary-key component"), "{error}");
            let expression = format!(
                r#"{{"version":2,"operation":"update","table":"memberships","columns":["group","member","role"],"first":false,"set_expressions":[{{"column":"{column}","value":{{"column":"{column}"}}}}]}}"#
            );
            let error = render_manifest(&manifest(&expression)).unwrap_err();
            assert!(error.contains("primary-key component"), "{error}");
        }
    }

    #[test]
    fn legacy_absent_key_metadata_does_not_assert_that_a_table_is_keyless() {
        // Old manifests did not describe identity. Keep their previous renderer
        // behavior; the new compiler and manifests enforce immutable keys.
        let query = r#"{"version":1,"operation":"update","table":"items","columns":["id"],"first":false,"assignments":["id"]}"#;
        let escaped = query.replace('"', "\\\"");
        let legacy = format!(
            r#"{{"postgres_schema":{{"items":{{"id":{{"type":"str","nullable":false}}}}}},"postgres_query_ir":["{escaped}"]}}"#
        );
        assert!(render_manifest(&legacy).is_ok());
        let current = legacy
            .replace("\"nullable\":false", "\"nullable\":false,\"key_order\":1")
            .replace(
                "\"postgres_schema\":",
                "\"postgres_keys\":{\"items\":[\"id\"]},\"postgres_schema\":",
            );
        assert!(
            render_manifest(&current)
                .unwrap_err()
                .contains("primary-key component")
        );
    }
}
