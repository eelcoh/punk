# ADR 0038: Typed Business Events and a Transactional Outbox

- **Status**: Proposed; requires Eelco's acceptance before implementation
- **Context**: [#332](https://github.com/eelcoh/punk/issues/332), ADR step only per [Direction](https://github.com/eelcoh/punk/issues/332#issuecomment-8244581215)
- **Related**: [ADR 0009](0009-request-isolation.md), [ADR 0010](0010-incoming-request-timeout.md), [ADR 0017](0017-migration-history-and-schema-version-guard.md), [ADR 0023](0023-ambit-roc-platforms.md), [ADR 0024](0024-query-ir-rendered-by-platform.md), [ADR 0025](0025-request-needs-and-middleware.md), [ADR 0029](0029-project-model-and-name-resolution.md), [ADR 0031](0031-host-level-opentelemetry.md), [ADR 0034](0034-punk-language-and-backends.md)

## Summary

Proposed decisions for Eelco:

1. Anchor events to declared business operations: named functions in the app's
   business-logic modules, invoked through generated transactional entry points.
   Routes call those operations; database tables are internal implementation.
2. Reuse payload types from the external API/event contract, including a shared
   workspace contract library. The manifest registers operation/function and
   event/type references, contract versions and export approval, not table names.
3. A successful declared operation must emit its required event before its
   transaction commits. The host commits changes and outbox together or rolls
   both back, including on a caught emit failure. A lint helps find omissions;
   neither check proves the business meaning of the event.
4. Allow only approved, bounded scalar/enum payloads, with no personal identifiers
   in v1. This supports counts and sums, not per-entity follow-up; classification
   and review reduce exposure but do not prove all computed values non-sensitive.
5. Export the durable outbox separately from lossy traces. Retries can duplicate
   an event; no ordering or exactly-once delivery is promised. A full outbox fails
   new event-bearing writes rather than dropping unsent events.
6. Start with Postgres on Linux and Hermit. Mongo and implementation wait for
   later work; this proposal needs acceptance first.

## Context

punk-lang already checks table policies and runs database effects through its
host. Technical telemetry does not say whether a business transition happened.
An HTTP 200 is not an order completion, and logging a completion before a
transaction rolls back gives a false business signal.

The Direction proposes declared event types, explicit typed emission and an
outbox in the mutation's transaction. Eelco's [revision request](https://github.com/eelcoh/punk/pull/664#issuecomment-8248682330)
places the contract one level above tables: a business intent belongs in the
business-logic layer, and its event follows the external interface. A table
write is a consequence of that intent, not the event's identity. This proposal
therefore replaces per-table obligations with declared operation obligations;
it does not implement a language feature or claim that observability proves
business correctness.

At main `9145f04e`, `Db.transaction!` uses one Postgres connection, commits on
`Ok`, rolls back on `Err`, and does not nest. Request traps/timeouts clean up open
transactions. The Postgres adapter owns `PgTransaction::commit` in
`platforms/server/postgres/src/lib.rs`. This is the intended commit gate, not
middleware after `Http.recover!` has converted an error into a response.

ADR 0031 is implemented for traces and metrics. Its bounded in-memory queue can
drop spans; `telemetry-runtime::Signal` has only traces and metrics, and the
tracing layer intentionally excludes generic log events from export. Durable
business events cannot be fed through that queue or implemented by making all
`tracing` fields exportable. A typed logs encoder and an acknowledgement-aware
outbox delivery path would be new work.

## Options considered

| Anchor | Benefit | Cost or limitation |
| --- | --- | --- |
| Per table (previous proposal) | The host can observe writes directly | Couples business signals to storage layout; a table split changes obligations without changing business intent |
| Per business operation (recommended) | Names the intent once, shares it across routes, and follows the external contract | Needs a declared function and a host-visible operation boundary; does not discover undeclared business intents |
| Per API route/handler | A visible interface boundary with a clear request entry point | Several routes can express one operation, one route can dispatch several, and non-HTTP callers need the same domain contract |

**Recommendation: opt in per business operation, plus an advisory omission
lint.** A business operation is a named top-level effectful function in an app's
business-logic module, such as `Orders.completeOrder!`, not a table, SQL query or
HTTP handler. A registry reference resolves that symbol under ADR 0029. A
route uses a generated entry point for the operation after its needs have
validated the input/identity. A different route or a future non-HTTP adapter can
reuse that same entry point without inventing another event contract.

Requiring an event for every write, or an opt-out on every technical function,
remains rejected. Unregistered technical work has no obligation. Neither the
registry nor a clean lint report proves that every business intent was declared;
that inventory remains part of application/API review.

For persistence, emitting directly to a collector before commit can publish a
rolled-back change; emitting after commit can lose an event on process death.
An in-memory post-commit buffer has the same loss window. Choose a database
outbox in the same transaction instead.

For the application API, prefer one explicit `Event.emit!` effect over hiding an
emit in a request `Need`. A need can provide validated input or identity under
ADR 0025, but cannot know whether a later mutation will commit. Keep ordinary
`=>`, `Result` and `try`; no per-request TEA or new effect notation.

## Proposed decision

### 1. External contract types, operation registry and event envelope

Choose types from the external API/event contract over declaring payload fields
in the manifest or deriving them from table rows.
This keeps ordinary data modeling in punk, as in Elm, and follows the split of
`[tui.commands]`: configuration names a contract whose types live in code. Putting
all fields in `punk.toml` would let a manifest-only reader see the schema, but
would introduce a second type-definition language and drift between it and app
code. Instead, the compiler resolves the app's type references and includes the
resolved field schema in `.punk/capabilities.json` and `punk review`.

An app defines a plain payload record and its finite enum in its API contract
module (or a shared contract library in an ADR 0032 workspace):

```elm
type Channel
    = Web
    | Counter


type alias OrderCompleted =
    { amount : Dec
    , itemCount : Int
    , channel : Channel
    }
```

The manifest holds only policy/registry facts. An illustrative registry entry is:

```text
Event name: OrderCompleted
Version: 1
Payload type: Contract.OrderCompleted
Operation: completeOrder
Function: Orders.completeOrder!
Required event on success: OrderCompleted
Contract version: 1
Export: approved
```

The project model resolves that type and generates a platform `Event` envelope
with one typed variant per registered event, such as
`OrderCompleted Contract.OrderCompleted`. It generates serialization from those
resolved payload fields, not hand-written JSON. No hand edits to generated Rust
or Cargo features. An unregistered payload cannot be wrapped in that envelope.

The payload is the externally published event-contract type, alongside the
interface's encoders/decoders, not an automatically copied database record or a
whole HTTP response. Existing API contracts with forbidden fields must expose a
separate approved business-event contract type; export does not inherit approval
merely because a type is public. Generated wire encoding must match that version's
published field names and representations, with conformance tests against the
shared contract's encoders/decoders rather than executing arbitrary app encoders
inside the host.

The database and external contract may drift apart: renaming/splitting tables or
rebuilding a storage projection does not rename an operation or change its event.
Business code maps internal data into the external contract explicitly. Event
schema versions follow that external contract's compatibility policy, independently
of table migrations; unrelated API changes need not change an event version.

The registry entry and generated names are design notation, not supported
manifest syntax or a module available today. The implementation issue must test
the concrete manifest form, imports, generated module names and collision rules
before changing examples or the reference. Each payload field is required and
statically typed; there is no generic JSON, key/value map, raw request or
caller-chosen event name escape hatch.

Version 1 allows finite enums, Bool, Int and Dec, with bounded field count and
encoded size. Free text, byte arrays, nested containers, arbitrary JSON, Secret,
and user/customer identifiers are excluded. This deliberately gives up the
original issue's unqualified `orderId` example: a UUID or opaque wrapper alone
does not establish that an identifier is safe to export. The host generates a
fresh event ID; correlation with an individual person is not a v1 feature.
V1 events support counts and sums, not per-entity follow-up. A host-derived
pseudonymous entity ID scoped per deployment is a possible later design, outside
v1 and requiring a separate privacy decision.

A registry change is reviewed as schema and egress policy. Renaming/removing a
field or changing its meaning/type requires a new event version. Persist the
version and the already validated payload with each outbox row; a new binary
must still drain rows of older deployed versions. Unknown/corrupt versions are
quarantined, not reinterpreted or discarded.

### 2. A declared operation owns its transaction and required event

The registry binds an operation ID to one resolved app function, its command/result
types and its required event name/version. V1 permits one required event kind per
operation; the function may emit several instances of that kind. The compiler
generates a named entry point such as `Operation.completeOrder! user command`.
It invokes the registered function, not an arbitrary caller-supplied callback,
inside `Db.transactionAs! user` (or `Db.transaction!` for an explicitly anonymous
operation). The identity still comes from the caller's validated need under
ADR 0025; declaring an operation does not authorize an untrusted caller.

The generated entry point is the only supported way to invoke a registered
operation function. The front end rejects direct resolved calls/references to
that function, including aliases and passing it as a value, except the generated
binding. Ordinary private helper functions remain composable inside it. Nested
operation entry points and starting one in an already active transaction are
rejected; v1 has one operation invocation per transaction. A route needing several
atomic changes declares a larger business operation, not several nested wrappers.
This adds a checked declaration/call boundary, not a new effect system.

The illustrative flow is design notation, not an API available today:

```text
HTTP route:
    validate needs -> Operation.completeOrder! user command

Generated operation entry point:
    begin Postgres transaction as user
    enter host-owned completeOrder scope, with OrderCompleted required
    call Orders.completeOrder! command
    on Err: roll back
    on Ok: require a successful OrderCompleted emit, then commit

Orders.completeOrder! command:
    perform domain validation
    read/write internal tables through the current transaction
    map business result into Contract.OrderCompleted
    try Event.emit! (OrderCompleted approvedPayload)
    return Ok contractResult
```

This records the operation's intent even when it touches several tables or none.
An `Ok` completion always owes its event; zero affected rows do not automatically
cancel the obligation. Domain code must decide whether a no-op is a successful
business outcome (and emit the declared event with that documented meaning) or a
rejected/no-change outcome returned as `Err`. The host cannot infer that meaning
from a row count. Maintenance writes outside a declared operation owe no event.

The proposed generated server module exposes this API shape (not implemented):

```text
Event.emit! : Event => Result {} EventError

EventError
    = NoTransaction
    | NoOperation
    | WrongEvent
    | UnsupportedBackend
    | InvalidPayload
    | OutboxUnavailable
    | OutboxFull
    | TransactionFailed
```

`Event` is the closed generated envelope from section 1. `Ok {}` means the
validated row was inserted in the operation's current transaction, not committed
or delivered. The host validates the event kind/version against the active
operation ID; an emit in another transaction/scope cannot satisfy its obligation.
It never creates an independent transaction or sends directly to OTel.

Successful emission requires both the transaction and the operation scope.
Outside a transaction it returns `Err NoTransaction`; inside an ordinary explicit
transaction with no operation it returns `Err NoOperation`. The current transaction
API has a `{} => Result a e` callback with no scoped token, and `=>` does not track
transaction/operation effects. Existing `Db.run!` also works outside transactions.
V1 therefore uses host runtime checks for helper calls to `Event.emit!`, alongside
the resolved call restrictions on operation entry. No static scope proof from
the signature or the advisory lint is claimed.

The generated operation entry point preserves the command/result types and
returns a `Result` distinguishing a domain rejection from a host operation failure.
For example (design notation):

```text
Operation.completeOrder! : user -> Contract.CompleteOrder
    => Result Contract.Completion (OperationError OrderError)

OperationError e
    = Rejected e
    | AlreadyInTransaction
    | MissingEvent
    | EventFailure EventError
    | StorageFailure
```

The error categories contain no raw DB errors or payloads. Missing emission is a
commit-gate failure, separate from `Event.emit!` returning `Ok {}` earlier. No
HTTP response/status mapping is baked into the operation; ADR 0025's error
boundary chooses the response after the operation has committed or rolled back.

Before COMMIT, the punk Postgres adapter checks its host-owned active operation
record: an `Ok` operation must have inserted at least one of its required events
successfully. Missing/wrong emission aborts the transaction. This is **per operation
invocation**, not per table, row or statement, and cannot prove that the payload
accurately represents the business outcome. The outbox and all of the operation's
Postgres changes use the same connection/transaction, including supported raw SQL,
triggers and cascades. Their table targets do not define additional event duties.
External DB writers and effects in another system are outside that atomicity
promise; this is not a distributed transaction or an automatic audit of all writes.

Outbox insert/validation/quota failure, including a wrong event in an active
operation, poisons that operation's transaction even if app code catches its
`Err`. It cannot then commit business changes. The host checks again at commit.
A later error, trap, timeout or killed connection rolls back both changes and
pending events. Already committed operations remain committed if response encoding
subsequently fails. A lost COMMIT response may leave the caller uncertain; the host
must not automatically rerun the business operation. Request idempotency remains
an application concern. No connection or operation state is shared across requests.

### 3. Compiler assistance stays within the existing front end

Resolve registered operation functions, contract payload types, event constructors
and imports through ADR 0029. Reject unknown function/type references, duplicate
operation IDs, malformed registry entries and bypass calls with source locations.
Operation targets must have a concrete supported command/result signature; the
implementation must reject unresolved/generic declarations rather than invent a
schema. Use app contract types, generated envelope/entry signatures and the
existing final type checker; do not promote the shadow checker to diagnostic
authority or change Roc. The host independently validates the closed payload
schema and bounds at the ABI boundary, and owns operation identity/state.

Add a warning for a declared operation whose function has no evident required
emit, and say when analysis is inconclusive (for example through an effectful
helper). Show text and JSON diagnostics with the operation/function, source
location and a concrete suggestion to emit the declared contract event before
returning success. Table/query metadata may help explain implementation paths,
but table writes and raw affected-row counts are never the contract or the lint's
trigger. Do not promise complete control-flow, taint or business-semantic proof.
Runtime commit enforcement remains decisive for declared operations.

### 4. Privacy is an explicit contract, not inferred from scalar types

Reject Secret fields even through aliases/wrappers, and never serialize a whole
row or request. The current table language has no documented personal-column
annotation: this ADR does not pretend one exists. Implementation must introduce
a reviewed classification inventory for columns and event fields, rejecting
fields/known direct sources marked personal and preserving classification
through generated schema and aliases. The concrete classification syntax is part
of the implementation design, not an already available feature.

Even an integer can encode personal data. V1's closed field schema, source checks
and review reduce exposure; they do not prove noninterference through arbitrary
computations. Complete derived-data tracking would need a separate design. Eelco
must accept this limit before enabling business payload export. Never call an
arbitrary numeric expression automatically non-sensitive.

Events contain only explicitly supplied approved domain values, never automatic
request bodies/paths/headers, SQL parameters, errors, Secret names/values,
`tracestate` or `baggage`. Payloads are not metric labels and are not printed to
stdout or error logs, including quarantine diagnostics. Technical tracing keeps
ADR 0031's existing restrictions. This is a separate, opt-in domain-data egress
contract, not a relaxation of generic span privacy.

### 5. Durable outbox and bounded delivery

A host-managed migration creates an internal outbox with event ID, event
name/version, validated payload, creation time, attempt state, lease information
and acknowledgement time. No app query API exposes it. The DB role separation
must be explicit: app mutations can append through the host's narrow trusted
path, but cannot forge delivery acknowledgements or read other tenants' payloads.
A separate least-privilege dispatcher credential may read/lease/acknowledge the
outbox only; neither role is superuser or BYPASSRLS. Review the actual SQL grants,
RLS and fixed trusted statements together before implementation is accepted.
Credentials remain host settings, via ADR 0026's secret channel on Hermit.

The dispatcher leases a bounded batch in a short database transaction, then
releases its locks before network I/O. Multiple replicas coordinate through
leases; expired leases are retried. PostgreSQL's locking queue pattern is
applicable ([SELECT documentation](https://www.postgresql.org/docs/current/sql-select.html)).
Lease tokens fence acknowledgement updates from stale workers. Retried delivery
keeps the original event ID and payload. No global or per-aggregate delivery order
is promised by v1; timestamps and IDs must not be interpreted as such a guarantee.

Reuse ADR 0031's endpoint validation, HTTPS/SSRF rules, authenticated transport
and startup secret handling. Add a dedicated typed OTLP/HTTP JSON logs path
(`/v1/logs`), separate from the lossy trace channel. Registry/schema and privacy
approval must be present in the capability report; endpoint credentials never
go in the repository. Neither unsampled traces nor trace queue overflow can drop
a durable event. Trace linkage is optional host-owned context, never a dependency
on trace sampling or an app-supplied correlation string.

For the first exporter, send one event per request to make partial rejection
unambiguous. Mark acknowledged only after a bounded, valid full-success response.
Timeouts and retryable failures retain the row with bounded exponential backoff with jitter;
use the same event ID on retry. Permanent failures or OTLP partial rejection
quarantine it for operator action, with a fixed reason code and no payload in
logs. Do not automatically retry a partial-success response: the
[OTLP specification](https://opentelemetry.io/docs/specs/otlp/) forbids that.
A warning-only partial response with zero rejected records may acknowledge the
single event. Malformed/ambiguous responses retain an unresolved row and require
a bounded retry/operator policy; they never become success by HTTP status alone.

A collector accepting a request is the delivery boundary, not a proof that an
analytics backend stored it forever. A process can die after collector acceptance
and before DB acknowledgement; duplicates are possible. Promise durable local
commit plus retryable, at-least-once attempts, **not exactly-once delivery**.
Consumers need deduplication by deployment namespace plus event ID. Collector and
consumer retention/durability remain an operator responsibility.

Bound payload size, emits per transaction, dispatcher concurrency and retained
pending/quarantined bytes. Coordinate the backlog quota in the database across
replicas, not with a per-process counter. Exhaustion fails new event-bearing
transactions before commit rather than deleting unsent events; database unavailability
likewise fails writes. An unreachable collector does not synchronously block the
request, but a long outage can fill this durable budget. Report backlog count,
oldest age, retry/quarantine counts and quota failures using fixed labels; payload
values and event IDs never become labels. Acknowledged-row cleanup is bounded;
unsent/quarantined deletion requires an explicit operator recovery action.

No endpoint means capture-only: committed events remain pending and subject to
the same quota, with no exporter task. Startup reports that fixed mode without
sensitive data. Apps without event declarations keep today's behavior. Graceful
shutdown stops leasing and does a bounded finish of active sends; persisted rows
survive container or Hermit restart. Durability is bounded by the Postgres backup,
replication and storage policy; the outbox cannot survive loss of that database.

### 6. Backend and platform scope

Recommend **Postgres only for v1**, for both Linux containers and Hermit. Mongo
is not silently best effort: declaring this contract for Mongo produces an
unsupported-backend diagnostic. A later proposal must cover replica-set
transactions, leases and equivalent failure tests before claiming parity.
No analytics pipeline, broker, generic event bus, audit-log completeness claim,
ambit core API change or upstream Roc work is included.

## Consequences

Business code gains an explicit domain signal without annotations on every
technical write. Atomic outbox persistence closes the mutation/publication crash
gap within one Postgres transaction. It cannot verify the business meaning of
an event, nor guarantee exactly-once end-to-end analytics.

The costs are a generated typed API, a new opt-in manifest/schema contract,
operation entry/commit-time host bookkeeping, internal DB permissions/migrations,
bounded durable storage and a reliable logs transport separate from best-effort spans. Fail-closed
quota behavior can reduce write availability during a collector outage. These
costs must be measured and documented instead of hidden behind “automatic OTel”.

## Acceptance and follow-up work

This ADR-only PR remains `Part of #332`. No implementation issue is started and
no accepted status is claimed without Eelco's explicit acceptance.

- [ ] Claude reviews the proposed contract and the concrete open decisions below.
- [ ] Eelco accepts or revises the named-operation anchor and external contract
      payloads, Postgres-only v1, the payload/privacy limit, the per-operation
      success guarantee and fail-closed quota behavior.
- [ ] After acceptance, create separately scoped implementation issues for the
      operation registry/generated entry/API/diagnostics; Postgres
      obligations/outbox/migrations and grants; reliable logs delivery/operator controls; documentation and
      Linux/Hermit conformance. Only Claude schedules them into Todo.
- [ ] Tests must include commit/rollback, caught/wrong emit failure, successful
      zero-row and multi-table operations, aliases/helpers and direct-call bypass
      rejection, multiple routes sharing one operation, ordinary transactions
      without operation scope, nested operation rejection, trap/deadline and
      COMMIT uncertainty. Table splits must leave the external contract unchanged;
      shared contract version/encoding tests cover event schema changes. Existing
      apps without declarations keep their behavior.
- [ ] Crash/restart and two-dispatcher tests cover lease expiry/stale ack, success
      before DB ack, retryable/permanent/partial/malformed OTLP responses, capture
      only, schema upgrades with pending rows, retention and shared quota limits.
- [ ] Privacy/permissions tests include Secret wrappers, classified columns,
      forbidden text/JSON/identifiers, payload-free logs, tenant isolation and
      refusal of app attempts to alter acknowledgement state. Official collector
      conformance covers the new logs signal, separately from trace/metric tests.
- [ ] Measure outbox storage, write latency, outage recovery and fairness with
      bounded batches before rollout; update security docs, server docs, llms.txt,
      migration/endpoint skills, generated templates and attack-surface reports
      with the implemented behavior, not merely this proposal.

The concrete manifest and classification syntax, numeric bounds/default budgets,
SQL role provisioning and operator quarantine/replay interface need review in
those implementation issues. They must preserve these invariants; changing the
privacy or durability contract requires an ADR amendment and Eelco's acceptance.
