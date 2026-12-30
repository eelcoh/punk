# punk-lang secret verification metrics

With the project's existing telemetry opt-in and a configured deployment
endpoint, the host counts completed `Secret.verifyHmacSha256!` calls in
`punk.secret.verifications`. This cumulative counter has exactly one attribute:
`outcome`, with the fixed values `accepted` and `rejected`.

Pure comparisons with `Secret.matches` are not counted. Signing and secret
reads are not counted either. No secret operation opens a span. The metric
contains no setting name, key, message, MAC, request data or secret value.
Applications add no telemetry imports or instrumentation.

The existing hosted verification computes its result before recording the
outcome. Recording passes only that boolean to the bounded host aggregator;
it performs no export I/O, ID generation or telemetry clock read. It does not
introduce a simulation scheduling point. A disabled ingress returns before
aggregation, and builds without the `otel` feature omit the recording call.
The existing standalone hosted calls still work without an installed `App`;
they simply record nothing. An enabled `App` can count a verification outside
a request without creating a root span.

This changes no signing/verification algorithm, result, hosted symbol, `.punk`
API, generated-host wiring, startup secret channel or capability grant. The
existing [startup requirements](telemetry-startup.md) still apply.

Host tests call the actual hosted functions and check accepted/rejected
outcomes, fixed labels, privacy, unchanged request parent/ID draws, signing
exclusion, disabled ingress and standalone calls. `test/telemetry-verification.py`
also builds a generated native app and checks two accepted and two rejected
checks, an excluded pure comparison, five request spans and request samples,
private-input exclusion, shutdown flush, and no exports or exporter worker
when the endpoint is unset. It runs in the scaffold CI stage.
