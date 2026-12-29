//! Database child boundaries at the hosted capability call, including open
//! transactions. The hosted guard prevents Roc traps from skipping this scope.
use super::ingress::Ingress;
use crate::{DbError, QuerySql, capabilities::Json};
use ambit_caps::Random;
use punk_server_telemetry::{Database, DbOperation, Failure, Operation, QueryId, SpanId};
use punk_server_telemetry_tracing::Boundary;
use sha2::{Digest, Sha256};

pub(crate) fn begin(
    ingress: &Ingress,
    random: &dyn Random,
    query: &str,
    known: &QuerySql,
) -> Option<Scope> {
    begin_operation(ingress, random, || operation(query, known), "57014")
}

/// Mongo metadata is solely a fixed operation label: no collection, filter,
/// document, field name or value can enter this constructor.
pub(crate) fn begin_mongo(ingress: &Ingress, random: &dyn Random, op: u8) -> Option<Scope> {
    begin_operation(
        ingress,
        random,
        || Operation::Database {
            system: Database::Mongo,
            operation: match op {
                1 => DbOperation::Select,
                2 | 8 => DbOperation::Count,
                3 | 4 => DbOperation::Insert,
                5 => DbOperation::Update,
                6 => DbOperation::Delete,
                7 => DbOperation::Aggregate,
                _ => DbOperation::Other,
            },
            query_id: None,
        },
        "50",
    )
}

fn begin_operation(
    ingress: &Ingress,
    random: &dyn Random,
    operation: impl FnOnce() -> Operation,
    timeout_code: &'static str,
) -> Option<Scope> {
    // Disabled or outside a typed request: no query lookup, hashing, parsing,
    // randomness, allocation or clock read. Never create an unrelated root.
    let telemetry = ingress.telemetry()?;
    let parent = telemetry.current_context()?;
    let fresh = (0..4).find_map(|_| {
        let mut bytes = [0; 8];
        random.fill(&mut bytes);
        SpanId::from_bytes(bytes).filter(|id| *id != parent.current().span_id)
    })?;
    let operation = operation();
    let boundary = telemetry.boundary(parent.child(fresh), operation.clone());
    let entered = boundary.span().clone().entered();
    Some(Scope {
        boundary,
        entered,
        operation,
        timeout_code,
    })
}

fn operation(query: &str, known: &QuerySql) -> Operation {
    // Only canonical IR already accepted by the database's manifest renderer
    // has an identity. Legacy raw SQL and unlisted IR get a fixed Other label.
    let ir = query
        .strip_prefix("punk-query-ir:")
        .filter(|ir| known.contains_key(*ir));
    let (operation, query_id) = ir.map_or((DbOperation::Other, None), |ir| {
        let operation = match Json::parse(ir)
            .ok()
            .and_then(|root| {
                root.get("operation").and_then(|value| match value {
                    Json::String(name) => Some(name.clone()),
                    _ => None,
                })
            })
            .as_deref()
        {
            Some("select") => DbOperation::Select,
            Some("insert") => DbOperation::Insert,
            Some("update") => DbOperation::Update,
            Some("delete") => DbOperation::Delete,
            _ => DbOperation::Other,
        };
        // Existing SHA-256 dependency; first eight bytes identify the canonical
        // shape, never SQL or bound values. This is not a security identifier.
        let digest = Sha256::digest(ir.as_bytes());
        let mut id = [0; 8];
        id.copy_from_slice(&digest[..8]);
        (operation, Some(QueryId(id)))
    });
    Operation::Database {
        system: Database::Postgres,
        operation,
        query_id,
    }
}

pub(crate) struct Scope {
    boundary: Boundary,
    entered: tracing::span::EnteredSpan,
    operation: Operation,
    timeout_code: &'static str,
}
impl Scope {
    pub(crate) fn finish(self, error: Option<&DbError>) {
        let failure = error.map(|error| {
            if error.code == self.timeout_code || ambit_roc_abi::request::deadline_elapsed() {
                Failure::Timeout
            } else {
                Failure::Database
            }
        });
        self.boundary.finish(self.operation, failure);
        // Close before the hosted guard exits, restoring the request context.
        drop(self.entered);
    }
}

#[cfg(test)]
mod tests;
