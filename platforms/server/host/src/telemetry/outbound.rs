//! Hosted HTTP children. Only an origin from the reviewed manifest may become
//! metadata; the transport still enforces its own grants, TLS and SSRF policy.
use super::ingress::Ingress;
use crate::{HttpError, OutboundResponse, capabilities, parse_origin, parse_url};
use ambit_caps::Random;
use punk_server_telemetry::{Failure, Method, Operation, ServerAddress, SpanId, StatusCode};
use punk_server_telemetry_tracing::Boundary;

pub(crate) fn begin(
    ingress: &Ingress,
    random: &dyn Random,
    manifest: Option<&str>,
    method: &str,
    url: &str,
) -> Option<Scope> {
    // Disabled/outside a typed request: no manifest/URL parsing, allocation,
    // randomness or clocks. Never propagate an incoming caller's raw context.
    let telemetry = ingress.telemetry()?;
    let parent = telemetry.current_context()?;
    let parsed = parse_url(url).ok()?;
    let origin = capabilities::http_allowed_origins(manifest?)
        .ok()?
        .iter()
        .filter_map(|raw| parse_origin(raw).ok())
        .find(|allowed| *allowed == parsed.origin)?;
    let server = ServerAddress::new(&origin.host).ok()?;
    let fresh = (0..4).find_map(|_| {
        let mut bytes = [0; 8];
        random.fill(&mut bytes);
        SpanId::from_bytes(bytes).filter(|id| *id != parent.current().span_id)
    })?;
    let context = parent.child(fresh);
    let operation = Operation::HttpClient {
        method: Method::from_http(method),
        server,
        port: origin.port,
        status: None,
    };
    let boundary = telemetry.boundary(context, operation.clone());
    let entered = boundary.span().clone().entered();
    Some(Scope {
        boundary,
        entered,
        operation,
        traceparent: context.current().header(),
    })
}

pub(crate) struct Scope {
    boundary: Boundary,
    entered: tracing::span::EnteredSpan,
    operation: Operation,
    pub(crate) traceparent: String,
}
impl Scope {
    pub(crate) fn finish(mut self, result: &Result<OutboundResponse, HttpError>) {
        let failure = match result {
            Ok(response) => {
                let status = StatusCode::new(response.status).ok();
                let failure = if status.is_none() {
                    Some(Failure::Other)
                } else {
                    (response.status >= 400).then_some(Failure::Other)
                };
                if let Operation::HttpClient { status: out, .. } = &mut self.operation {
                    *out = status;
                }
                failure
            }
            Err(error) => Some(
                if error.code == "timeout" || ambit_roc_abi::request::deadline_elapsed() {
                    Failure::Timeout
                } else if error.code == "network" {
                    Failure::Network
                } else {
                    Failure::Other
                },
            ),
        };
        self.boundary.finish(self.operation, failure);
        // Finish on the host stack before the hosted guard exits.
        drop(self.entered);
    }
}

#[cfg(test)]
mod tests;
