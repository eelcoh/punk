//! Reading `capabilities.json`, the file `punk check --schema` writes next to an app: what the
//! program uses (`"capabilities"`) and its `[limits]` from `punk.toml` (`"limits"`). The wiring
//! of an app reads it to lock the app down: the Postgres GRANTs (`punk-server-postgres`) and the
//! server's [`Limits`](crate::Limits).
//!
//! The file is small and written by punk, so this is a small, strict JSON reader with no crates
//! of its own; it keeps the whole document so a key is only ever found in its own place.

/// A JSON value. Numbers keep their text: `capabilities.json` has none that punk reads.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Json {
    Null,
    Bool(bool),
    Number(String),
    String(String),
    Array(Vec<Json>),
    Object(Vec<(String, Json)>),
}

impl Json {
    /// Parses a whole JSON document.
    pub fn parse(text: &str) -> Result<Json, String> {
        let mut p = Reader {
            s: text.as_bytes(),
            i: 0,
            depth: 0,
        };
        let value = p.value()?;
        p.skip_ws();
        if p.i != p.s.len() {
            return Err(p.err("text after the JSON value"));
        }
        Ok(value)
    }

    /// The value of `key` when this is an object that has it.
    pub fn get(&self, key: &str) -> Option<&Json> {
        match self {
            Json::Object(fields) => fields.iter().find(|(k, _)| k == key).map(|(_, v)| v),
            _ => None,
        }
    }
}

/// Validate the schema/key contract even when the app has no query sites.
/// Legacy v1 manifests without this metadata retain their previous behavior.
pub fn validate_postgres_keys(manifest: &Json) -> Result<bool, String> {
    let version = match manifest.get("postgres_query_ir_version") {
        None => 1,
        Some(Json::Number(n)) if n == "2" => 2,
        _ => return Err("unsupported postgres_query_ir_version; expected 2".into()),
    };
    let keys = match manifest.get("postgres_keys") {
        None if version == 1 => {
            if let Some(Json::Object(schema)) = manifest.get("postgres_schema") {
                for (_, columns) in schema {
                    if let Json::Object(columns) = columns
                        && columns
                            .iter()
                            .any(|(_, column)| column.get("key_order").is_some())
                    {
                        return Err("missing postgres_keys for declared key components".into());
                    }
                }
            }
            return Ok(false);
        }
        Some(Json::Object(keys)) => keys,
        _ => return Err("postgres_keys must be an object for query IR v2".into()),
    };
    let Some(Json::Object(schema)) = manifest.get("postgres_schema") else {
        return Err("postgres_keys requires postgres_schema".into());
    };
    let mut composite = false;
    for (position, (table, key)) in keys.iter().enumerate() {
        if keys[..position].iter().any(|(prior, _)| prior == table) {
            return Err("repeated table in postgres_keys".into());
        }
        let Some(Json::Object(columns)) =
            manifest.get("postgres_schema").and_then(|s| s.get(table))
        else {
            return Err("postgres_keys names an undeclared table".into());
        };
        let Json::Array(key) = key else {
            return Err("postgres_keys entries must be arrays".into());
        };
        if key.is_empty() {
            return Err("postgres_keys entries must not be empty".into());
        }
        composite |= key.len() > 1;
        for (index, component) in key.iter().enumerate() {
            let Json::String(name) = component else {
                return Err("a key component must be a column name".into());
            };
            if key[..index].contains(component) {
                return Err("repeated key component".into());
            }
            let column = columns
                .iter()
                .find(|(column, _)| column == name)
                .map(|(_, ty)| ty)
                .ok_or("undeclared key component")?;
            if column.get("nullable") != Some(&Json::Bool(false)) {
                return Err("a key component must be non-null".into());
            }
            if !matches!(column.get("type"), Some(Json::String(kind)) if matches!(kind.as_str(), "str" | "int" | "float" | "bool" | "posix" | "uuid" | "dec" | "json"))
            {
                return Err("unsupported key component type".into());
            }
            if key.len() > 1
                && !matches!(column.get("type"), Some(Json::String(kind)) if matches!(kind.as_str(), "str" | "int" | "uuid"))
            {
                return Err("unsupported composite key component type".into());
            }
            if column.get("key_order") != Some(&Json::Number((index + 1).to_string())) {
                return Err("key component order does not match postgres_schema".into());
            }
        }
    }
    for (position, (table, columns)) in schema.iter().enumerate() {
        if schema[..position].iter().any(|(prior, _)| prior == table) {
            return Err("repeated table in postgres_schema".into());
        }
        let Json::Object(columns) = columns else {
            return Err("postgres_schema tables must be objects".into());
        };
        for (position, (name, column)) in columns.iter().enumerate() {
            if columns[..position].iter().any(|(prior, _)| prior == name) {
                return Err("repeated schema column".into());
            }
            if column.get("key_order").is_some() {
                let Some(Json::Array(key)) =
                    manifest.get("postgres_keys").and_then(|k| k.get(table))
                else {
                    return Err("missing key metadata for declared key component".into());
                };
                if !key.contains(&Json::String(name.clone())) {
                    return Err("missing key component in postgres_keys".into());
                }
            }
            if let Some(tags) = column.get("enum") {
                let Json::Array(tags) = tags else {
                    return Err("enum metadata must be an array".into());
                };
                if tags.is_empty() || column.get("type") != Some(&Json::String("str".into())) {
                    return Err("enum storage requires a nonempty string tag set".into());
                }
                for (i, tag) in tags.iter().enumerate() {
                    let Json::String(tag_name) = tag else {
                        return Err("enum tags must be strings".into());
                    };
                    if tag_name.is_empty()
                        || !tag_name.as_bytes()[0].is_ascii_uppercase()
                        || !tag_name
                            .bytes()
                            .all(|c| c.is_ascii_alphanumeric() || c == b'_')
                        || tags[..i].contains(tag)
                    {
                        return Err("invalid or repeated enum storage tag".into());
                    }
                }
            }
        }
    }
    if composite != (version == 2) {
        return Err("composite keys require postgres_query_ir_version 2".into());
    }
    Ok(version == 2)
}

/// How deep arrays and objects may nest; `capabilities.json` needs three.
const MAX_DEPTH: usize = 32;

struct Reader<'a> {
    s: &'a [u8],
    i: usize,
    depth: usize,
}

impl Reader<'_> {
    fn err(&self, msg: &str) -> String {
        format!("capabilities.json: {msg} at byte {}", self.i)
    }

    fn skip_ws(&mut self) {
        while self.i < self.s.len() && matches!(self.s[self.i], b' ' | b'\t' | b'\n' | b'\r') {
            self.i += 1;
        }
    }

    fn eat(&mut self, b: u8) -> bool {
        self.skip_ws();
        if self.s.get(self.i) == Some(&b) {
            self.i += 1;
            true
        } else {
            false
        }
    }

    fn expect(&mut self, b: u8) -> Result<(), String> {
        if self.eat(b) {
            Ok(())
        } else {
            Err(self.err(&format!("expected '{}'", b as char)))
        }
    }

    fn value(&mut self) -> Result<Json, String> {
        self.skip_ws();
        match self.s.get(self.i).copied() {
            Some(b'"') => Ok(Json::String(self.string()?)),
            Some(b'{') => {
                self.nest()?;
                self.i += 1;
                let mut fields = Vec::new();
                if !self.eat(b'}') {
                    loop {
                        self.skip_ws();
                        let key = self.string()?;
                        self.expect(b':')?;
                        let value = self.value()?;
                        fields.push((key, value));
                        if self.eat(b',') {
                            continue;
                        }
                        self.expect(b'}')?;
                        break;
                    }
                }
                self.depth -= 1;
                Ok(Json::Object(fields))
            }
            Some(b'[') => {
                self.nest()?;
                self.i += 1;
                let mut items = Vec::new();
                if !self.eat(b']') {
                    loop {
                        items.push(self.value()?);
                        if self.eat(b',') {
                            continue;
                        }
                        self.expect(b']')?;
                        break;
                    }
                }
                self.depth -= 1;
                Ok(Json::Array(items))
            }
            Some(b't') => self.word("true", Json::Bool(true)),
            Some(b'f') => self.word("false", Json::Bool(false)),
            Some(b'n') => self.word("null", Json::Null),
            Some(b'-' | b'0'..=b'9') => {
                let start = self.i;
                while self.i < self.s.len()
                    && matches!(
                        self.s[self.i],
                        b'-' | b'+' | b'.' | b'e' | b'E' | b'0'..=b'9'
                    )
                {
                    self.i += 1;
                }
                Ok(Json::Number(
                    String::from_utf8_lossy(&self.s[start..self.i]).into_owned(),
                ))
            }
            Some(_) => Err(self.err("expected a JSON value")),
            None => Err(self.err("unexpected end of JSON")),
        }
    }

    fn nest(&mut self) -> Result<(), String> {
        self.depth += 1;
        if self.depth > MAX_DEPTH {
            return Err(self.err("nested too deeply"));
        }
        Ok(())
    }

    fn word(&mut self, word: &str, value: Json) -> Result<Json, String> {
        if self.s[self.i..].starts_with(word.as_bytes()) {
            self.i += word.len();
            Ok(value)
        } else {
            Err(self.err("expected a JSON value"))
        }
    }

    fn string(&mut self) -> Result<String, String> {
        if self.s.get(self.i) != Some(&b'"') {
            return Err(self.err("expected a string"));
        }
        self.i += 1;
        let mut out: Vec<u8> = Vec::new();
        while let Some(&b) = self.s.get(self.i) {
            self.i += 1;
            match b {
                b'"' => {
                    return String::from_utf8(out).map_err(|_| self.err("a string is not UTF-8"));
                }
                b'\\' => {
                    let esc = *self
                        .s
                        .get(self.i)
                        .ok_or_else(|| self.err("unterminated escape"))?;
                    self.i += 1;
                    let ch = match esc {
                        b'"' => '"',
                        b'\\' => '\\',
                        b'/' => '/',
                        b'b' => '\u{8}',
                        b'f' => '\u{c}',
                        b'n' => '\n',
                        b'r' => '\r',
                        b't' => '\t',
                        b'u' => {
                            let hex = self
                                .s
                                .get(self.i..self.i + 4)
                                .and_then(|h| std::str::from_utf8(h).ok())
                                .and_then(|h| u32::from_str_radix(h, 16).ok())
                                .ok_or_else(|| self.err("bad unicode escape"))?;
                            self.i += 4;
                            // punk writes no surrogate pairs; refuse them rather than guess.
                            char::from_u32(hex).ok_or_else(|| self.err("bad unicode escape"))?
                        }
                        _ => return Err(self.err("unknown escape")),
                    };
                    let mut buf = [0u8; 4];
                    out.extend_from_slice(ch.encode_utf8(&mut buf).as_bytes());
                }
                0x00..=0x1f => return Err(self.err("a control character in a string")),
                _ => out.push(b),
            }
        }
        Err(self.err("unterminated string"))
    }
}

/// The tables of `"capabilities"."postgres"` and the operations the program does on each
/// (`"read"`, `"insert"`, `"update"`, `"delete"`), in the order of the file. Empty when the
/// program doesn't use Postgres.
pub fn postgres_tables(capabilities_json: &str) -> Result<Vec<(String, Vec<String>)>, String> {
    let doc = Json::parse(capabilities_json)?;
    let Some(postgres) = doc.get("capabilities").and_then(|c| c.get("postgres")) else {
        return Ok(Vec::new());
    };
    let Json::Object(tables) = postgres else {
        return Err(
            "capabilities.json: \"capabilities\".\"postgres\" must be an object".to_owned(),
        );
    };
    let mut out = Vec::with_capacity(tables.len());
    for (table, ops) in tables {
        let Json::Array(ops) = ops else {
            return Err(format!(
                "capabilities.json: the operations on table {table:?} must be a list"
            ));
        };
        let ops = ops
            .iter()
            .map(|op| match op {
                Json::String(s) => Ok(s.clone()),
                _ => Err(format!(
                    "capabilities.json: an operation on table {table:?} is not text"
                )),
            })
            .collect::<Result<Vec<_>, _>>()?;
        out.push((table.clone(), ops));
    }
    Ok(out)
}

/// The collections of `"capabilities"."mongo"."collections"`, in the order of the file. Empty when
/// the program doesn't use Mongo.
pub fn mongo_collections(capabilities_json: &str) -> Result<Vec<String>, String> {
    let doc = Json::parse(capabilities_json)?;
    let Some(mongo) = doc.get("capabilities").and_then(|c| c.get("mongo")) else {
        return Ok(Vec::new());
    };
    let Json::Object(_) = mongo else {
        return Err("capabilities.json: \"capabilities\".\"mongo\" must be an object".to_owned());
    };
    let Some(collections) = mongo.get("collections") else {
        return Ok(Vec::new());
    };
    let Json::Array(items) = collections else {
        return Err(
            "capabilities.json: \"capabilities\".\"mongo\".\"collections\" must be a list"
                .to_owned(),
        );
    };
    items
        .iter()
        .map(|item| match item {
            Json::String(s) => Ok(s.clone()),
            _ => Err(
                "capabilities.json: an entry in \"capabilities\".\"mongo\".\"collections\" is not text"
                    .to_owned(),
            ),
        })
        .collect()
}

/// The origins of `"capabilities"."http"."allow"`, in the order of the file. Empty when the
/// program doesn't use outbound HTTP.
pub fn http_allowed_origins(capabilities_json: &str) -> Result<Vec<String>, String> {
    let doc = Json::parse(capabilities_json)?;
    let Some(http) = doc.get("capabilities").and_then(|c| c.get("http")) else {
        return Ok(Vec::new());
    };
    let Json::Object(_) = http else {
        return Err("capabilities.json: \"capabilities\".\"http\" must be an object".to_owned());
    };
    let Some(allow) = http.get("allow") else {
        return Ok(Vec::new());
    };
    let Json::Array(items) = allow else {
        return Err(
            "capabilities.json: \"capabilities\".\"http\".\"allow\" must be a list".to_owned(),
        );
    };
    items
        .iter()
        .map(|item| match item {
            Json::String(s) => Ok(s.clone()),
            _ => Err(
                "capabilities.json: an entry in \"capabilities\".\"http\".\"allow\" is not text"
                    .to_owned(),
            ),
        })
        .collect()
}

/// The `"limits"` object: each limit's name and its text (`"memory": "128Mi"`). Empty when the
/// app's `punk.toml` declares none.
pub fn limits(capabilities_json: &str) -> Result<Vec<(String, String)>, String> {
    let doc = Json::parse(capabilities_json)?;
    let Some(limits) = doc.get("limits") else {
        return Ok(Vec::new());
    };
    let Json::Object(fields) = limits else {
        return Err("capabilities.json: \"limits\" must be an object".to_owned());
    };
    fields
        .iter()
        .map(|(k, v)| match v {
            Json::String(s) => Ok((k.clone(), s.clone())),
            _ => Err(format!("capabilities.json: the limit {k:?} is not text")),
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_tables_and_limits_from_their_own_place() {
        // A table and a collection named `limits` are not the limits.
        let json = r#"{
          "platform": "server",
          "capabilities": {
            "postgres": { "limits": ["read"], "café": ["insert"] },
            "mongo": { "collections": ["limits"] },
            "http": { "allow": ["https://api.example.com", "https://hooks.example.com:8443"] }
          },
          "postgres_schema": { "limits": { "id": { "type": "int", "nullable": false } } },
          "limits": { "memory": "128Mi" },
          "uses": { "postgres limits read": ["A"] }
        }"#;
        assert_eq!(
            postgres_tables(json).unwrap(),
            vec![
                ("limits".to_owned(), vec!["read".to_owned()]),
                ("café".to_owned(), vec!["insert".to_owned()]),
            ]
        );
        assert_eq!(mongo_collections(json).unwrap(), vec!["limits".to_owned()]);
        assert_eq!(
            http_allowed_origins(json).unwrap(),
            vec![
                "https://api.example.com".to_owned(),
                "https://hooks.example.com:8443".to_owned(),
            ]
        );
        assert_eq!(
            limits(json).unwrap(),
            vec![("memory".to_owned(), "128Mi".to_owned())]
        );

        let none =
            r#"{"platform":"server","capabilities":{"postgres":{"limits":["read"]}},"uses":{}}"#;
        assert!(limits(none).unwrap().is_empty());
        assert!(mongo_collections(none).unwrap().is_empty());
        assert!(http_allowed_origins(none).unwrap().is_empty());
        assert!(
            postgres_tables(r#"{"capabilities":{}}"#)
                .unwrap()
                .is_empty()
        );
    }

    #[test]
    fn refuses_what_is_not_json() {
        assert!(Json::parse(r#"{"a": }"#).is_err());
        assert!(Json::parse(r#"{"a": 1} x"#).is_err());
        assert!(Json::parse("\"unterminated").is_err());
        assert!(Json::parse(&"[".repeat(100)).is_err());
        assert!(postgres_tables(r#"{"capabilities":{"postgres":{"t":"read"}}}"#).is_err());
        assert!(
            mongo_collections(r#"{"capabilities":{"mongo":{"collections":"links"}}}"#).is_err()
        );
        assert!(
            http_allowed_origins(r#"{"capabilities":{"http":{"allow":"https://a.test"}}}"#)
                .is_err()
        );
        assert!(limits(r#"{"limits":["memory"]}"#).is_err());
    }
}

#[cfg(test)]
mod composite_keys_tests {
    use super::{Json, validate_postgres_keys};

    const CONTRACT: &str = r#"{"postgres_query_ir_version":2,"postgres_keys":{"memberships":["group","member"]},"postgres_schema":{"memberships":{"member":{"type":"int","nullable":false,"key_order":2},"group":{"type":"uuid","nullable":false,"key_order":1}}}}"#;

    #[test]
    fn validates_unused_table_keys_and_preserves_legacy_manifests() {
        assert_eq!(
            validate_postgres_keys(&Json::parse("{}").unwrap()),
            Ok(false)
        );
        assert_eq!(
            validate_postgres_keys(&Json::parse(CONTRACT).unwrap()),
            Ok(true)
        );
    }

    #[test]
    fn rejects_bad_metadata_without_needing_a_query() {
        let invalid = [
            CONTRACT.replace("[\"group\",\"member\"]", "[\"member\",\"group\"]"),
            CONTRACT.replace("[\"group\",\"member\"]", "[\"group\",\"group\"]"),
            CONTRACT.replace("[\"group\",\"member\"]", "[\"group\",\"absent\"]"),
            CONTRACT.replace("[\"group\",\"member\"]", "[]"),
            CONTRACT.replace(
                "\"nullable\":false,\"key_order\":2",
                "\"nullable\":true,\"key_order\":2",
            ),
            CONTRACT.replace("\"type\":\"int\"", "\"type\":\"float\""),
            CONTRACT.replace("\"postgres_query_ir_version\":2,", ""),
            CONTRACT.replace(
                "\"postgres_query_ir_version\":2",
                "\"postgres_query_ir_version\":3",
            ),
            CONTRACT.replace("\"key_order\":2", "\"key_order\":4"),
            CONTRACT.replace(
                "\"postgres_keys\":{\"memberships\":[\"group\",\"member\"]}",
                "\"postgres_keys\":{}",
            ),
            CONTRACT.replace("\"postgres_query_ir_version\":2,", "").replace(
                "\"postgres_keys\":{\"memberships\":[\"group\",\"member\"]},", "",
            ),
            CONTRACT.replace(
                "\"postgres_schema\":{",
                "\"postgres_schema\":{\"memberships\":{},",
            ),
            CONTRACT.replace(
                "\"postgres_schema\":{",
                "\"postgres_schema\":{\"unused\":{\"tag\":{\"type\":\"str\",\"nullable\":false,\"enum\":[\"North\",\"North\"]}},",
            ),
        ];
        for input in invalid {
            assert!(
                validate_postgres_keys(&Json::parse(&input).unwrap()).is_err(),
                "{input}"
            );
        }
    }

    #[test]
    fn single_keys_keep_existing_types_but_reject_unknown_storage() {
        for kind in [
            "str", "int", "float", "bool", "posix", "uuid", "dec", "json",
        ] {
            let input = format!(
                r#"{{"postgres_keys":{{"items":["id"]}},"postgres_schema":{{"items":{{"id":{{"type":"{kind}","nullable":false,"key_order":1}}}}}}}}"#
            );
            assert_eq!(
                validate_postgres_keys(&Json::parse(&input).unwrap()),
                Ok(false)
            );
            let invalid = input.replace(&format!("\"{kind}\""), "\"unknown\"");
            assert!(validate_postgres_keys(&Json::parse(&invalid).unwrap()).is_err());
        }
    }
}
