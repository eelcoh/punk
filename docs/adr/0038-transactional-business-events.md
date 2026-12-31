# ADR 0038: Typed Business Events and a Transactional Outbox

- **Status**: Proposed; requires Eelco's acceptance before implementation
- **Context**: [#332](https://github.com/eelcoh/punk/issues/332), ADR step only per [Direction](https://github.com/eelcoh/punk/issues/332#issuecomment-8244581215)
- **Related**: [ADR 0009](0009-request-isolation.md), [ADR 0010](0010-incoming-request-timeout.md), [ADR 0017](0017-migration-history-and-schema-version-guard.md), [ADR 0023](0023-ambit-roc-platforms.md), [ADR 0024](0024-query-ir-rendered-by-platform.md), [ADR 0025](0025-request-needs-and-middleware.md), [ADR 0029](0029-project-model-and-name-resolution.md), [ADR 0031](0031-host-level-opentelemetry.md), [ADR 0034](0034-punk-language-and-backends.md)

## Summary

Proposed decisions for Eelco:

1. Keep event payload types in ordinary app modules. The manifest lists event
   names, versions, associated tables, payload type references and export approval.
2. Require an event only for opted-in business tables, once per table per
   transaction; add an advisory lint for omissions. This does not prove that the
   event describes the business change correctly.
3. Emit explicitly inside an existing Postgres transaction. The host commits the
   mutation and outbox together, or rolls both back, including on a caught emit
   failure. Transaction scope is a runtime check in v1.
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
outbox in the mutation's transaction. It rejects mandatory annotations on every
technical write as the starting point. This ADR proposes that narrower contract;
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

| Enforcement | Benefit | Cost or limitation |
| --- | --- | --- |
| (a) Opt in per table | A reviewed business table has a commit-time contract; technical tables stay quiet | Someone must select the business tables and event definitions |
| (b) Warn on writes to tables with declared events when emission is not evident | Helps agents find omissions early | A syntactic warning cannot prove coverage through branches, helpers or dynamic effects |
| (c) Require events or an opt-out on every write | Broad inventory | Encourages meaningless events and repeated opt-outs for sessions, caches and counters |

**Recommendation: (a) plus (b).** Only opted-in tables get a hard runtime
obligation. Warnings on other associated tables are advisory. A clean warning
report is not a proof that every business path emits an event.

For persistence, emitting directly to a collector before commit can publish a
rolled-back change; emitting after commit can lose an event on process death.
An in-memory post-commit buffer has the same loss window. Choose a database
outbox in the same transaction instead.

For the application API, prefer one explicit `Event.emit!` effect over hiding an
emit in a request `Need`. A need can provide validated input or identity under
ADR 0025, but cannot know whether a later mutation will commit. Keep ordinary
`=>`, `Result` and `try`; no per-request TEA or new effect notation.

## Proposed decision

### 1. App payload types, policy registry and a generated event envelope

Choose app-module payload types over declaring their fields in the manifest.
This keeps ordinary data modeling in punk, as in Elm, and follows the split of
`[tui.commands]`: configuration names a contract whose types live in code. Putting
all fields in `punk.toml` would let a manifest-only reader see the schema, but
would introduce a second type-definition language and drift between it and app
code. Instead, the compiler resolves the app's type references and includes the
resolved field schema in `.punk/capabilities.json` and `punk review`.

An app defines a plain payload record and its finite enum in its own module:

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
Payload type: AppEvents.OrderCompleted
Table: orders, events required
Export: approved
```

The project model resolves that type and generates a platform `Event` envelope
with one typed variant per registered event, such as
`OrderCompleted AppEvents.OrderCompleted`. It generates serialization from those
resolved payload fields, not hand-written JSON. No hand edits to generated Rust
or Cargo features. An unregistered payload cannot be wrapped in that envelope.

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

### 2. Emission belongs to an explicit Postgres transaction

The proposed generated server module exposes this API shape (not implemented):

```text
Event.emit! : Event => Result {} EventError

EventError
    = NoTransaction
    | UnsupportedBackend
    | InvalidPayload
    | OutboxUnavailable
    | OutboxFull
    | TransactionFailed
```

`Event` is the closed generated envelope from section 1. `Ok {}` means the
validated row was inserted in the current transaction, not committed or delivered.
The error union uses fixed categories without raw database errors or payloads.
A commit failure still comes from `Db.transaction!`/`Db.transactionAs!`, separately
from this emit result.

Successful emission is available only within an active `Db.transaction!` or
`Db.transactionAs!`. V1 enforces this in the host at runtime: the current
transaction API passes a `{} => Result a e` callback with no scoped transaction
token, and `=>` does not distinguish transaction-bound effects. Existing `Db.run!`
can run outside an explicit transaction, so its type is not a static scope proof
either. Expressing that guarantee would require a scoped capability/typestate or
effect-system change across database APIs; this ADR does not introduce one. A
call outside scope therefore compiles but returns `Err NoTransaction`, without
persisting an event. The advisory lint may help find it, but is not the guarantee.

An illustrative handler has this sequence (not executable syntax):

```text
Db.transactionAs! user:
    affected = try Db.run! (completeOrder order)
    if affected > 0:
        try Event.emit! (OrderCompleted { amount, itemCount, channel })
    return Ok response
```

An event is linked to its registry table, and `Event.emit!` inserts a validated
row on the active transaction's connection. Outside an explicit transaction it
returns a fixed error; it never creates an independent transaction or sends to
OTel. Existing nested-transaction rejection remains. No connection is shared
across requests. No cross-database atomicity is promised.

Before COMMIT, the punk Postgres adapter checks its host-owned obligation set:
for each opted-in table with at least one successful write affecting rows, the
transaction must contain at least one associated event. A missing event aborts
the transaction with a stable error category. The scope is **per table per
transaction**, not per row or per statement; it does not prove that the payload
accurately describes all changed rows. Batched changes need an explicit summary
event or several emits. Zero-row writes create no obligation. Technical tables
without opt-in need no event and no `no_event` annotation.

The host records obligations from validated query IR/table metadata, including
insert/update/delete and conflict-handling outcomes. Static metadata resolving
to several possible tables conservatively covers every table actually written.
Raw SQL whose write targets cannot be resolved is rejected in apps with protected
tables; allowing a raw SQL entry point to bypass the ledger is not acceptable. The
contract covers writes through punk's host, not arbitrary external database
writers, triggers with undisclosed targets, or administrator access. Unsupported
trigger/cascade write paths must be rejected for protected tables until their
obligations can be tracked; they cannot silently count as covered.

Outbox insert/validation/quota failure poisons the transaction even if app code
catches its `Err`; it cannot then commit protected mutations. The host checks
again at commit. A later error, trap, timeout or killed connection rolls back
both mutations and pending events. Already committed transactions remain committed
if response encoding subsequently fails. A lost COMMIT response may leave the
caller uncertain about success; the host must not automatically rerun the
business transaction. Request idempotency is a separate application concern.

### 3. Compiler assistance stays within the existing front end

Resolve event constructors, table associations and imports through ADR 0029.
Reject undeclared event names/versions and malformed manifest fields with source
locations. Use the app-module payload types, generated envelope signatures and the existing
final type checker; do not promote the shadow checker to diagnostic
authority or change Roc. The host independently validates the closed payload
schema and bounds at the ABI boundary.

Add a warning for a resolved writing function with no evident associated emit,
and say when analysis is inconclusive (for example through an effectful helper).
Show text and JSON diagnostics with the table, source location and a concrete
suggestion to put the write and emit in the same transaction. Do not promise
complete control-flow, taint or business-semantic proof from that lint. Runtime
commit enforcement remains decisive for opted-in tables.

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
commit-time host bookkeeping, internal DB permissions/migrations, bounded durable
storage and a reliable logs transport separate from best-effort spans. Fail-closed
quota behavior can reduce write availability during a collector outage. These
costs must be measured and documented instead of hidden behind “automatic OTel”.

## Acceptance and follow-up work

This ADR-only PR remains `Part of #332`. No implementation issue is started and
no accepted status is claimed while Eelco is unavailable.

- [ ] Claude reviews the proposed contract and the concrete open decisions below.
- [ ] Eelco accepts or revises (a)+(b), Postgres-only v1, the payload/privacy limit,
      the transaction-level coverage guarantee and fail-closed quota behavior.
- [ ] After acceptance, create separately scoped implementation issues for the
      registry/generated API/diagnostics; Postgres obligations/outbox/migrations
      and grants; reliable logs delivery/operator controls; documentation and
      Linux/Hermit conformance. Only Claude schedules them into Todo.
- [ ] Tests must include commit/rollback, caught emit failure, zero-row and
      multi-table writes, aliases/helpers, raw SQL rejection, trap/deadline,
      COMMIT uncertainty, and no effect on existing apps without declarations.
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
