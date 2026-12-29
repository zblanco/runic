# Changelog

Notable user-facing changes are recorded here, newest first. Entries follow
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/). Runic is currently an
alpha release; breaking changes and required upgrade steps are called out
explicitly. A merge to `main` is not a published Hex release.

## Unreleased

### Added

- Runner Workers accept `runnable_order: {:by_input, fun}` for keys computed
  from a node and input Fact. With `prepare_slots: true`, eligible Workers
  order each sibling group once and prepare only available slots. Existing
  ordering modes and defaults are unchanged.

## 0.1.0-alpha.15 (unreleased)

### Fixed

- Keyword and function rules created with different pinned values have
  independent conditions and reactions. Bound state machines also isolate
  their accumulators and reactors. Build events retain rule, single-step
  map and reduce node IDs so replay can reconnect pending and completed work.
- A state machine keeps its registered components when converted or merged.
  Steps connected to the machine name consume its state. The `:reducer`
  selector resolves the same accumulator as `:accumulator`.
- Streamed replay preserves construction order, grouped joins, input
  occurrences and downstream work after ordered reduction. Recovery resolves
  required facts before starting a Worker.

### Added

- Receipt-capable Stores support fenced appends, retries after lost replies
  and durable projections. Legacy Stores keep their existing guarantees.
- Automatic Workers can opt into `prepare_slots: true` with the default
  scheduler. Custom ordering, grouping and transforms retain full preparation.
  Other opt-ins include `atomic_facts`, `snapshot_strategy` and
  `share_vertex_ids` on resume. Runtime dependencies are unchanged.
- The Hex package includes two adapter contract suites under `test/support`.
  They compile only when required by an adapter's tests.

### Upgrading

Drain and checkpoint live Workers before replacing code. Restart from the
Store and supply runtime options and context again. The in-memory event
buffer changed order. Keep `ComponentAdded.node_ids` in custom codecs.
Replay rejects missing producer nodes and ambiguous bound rules. Test old
histories on a copy before switching writers. Some alpha.14 histories lack
the original IDs. Restore them only from a verified original definition or
rebuild from trusted inputs after reconciling external effects. Keep the
old backup for rollback. Older readers may reject new events. See the
[durability guide](https://github.com/zblanco/runic/blob/main/guides/durable-execution.md).

## 0.1.0-alpha.14 - 2026-12-12

### Added

- Manual Workers can opt into `prepare_one: true` to prepare one ready
  activation per step when using the default scheduler without explicit
  ordering or runnable transforms. Selection order is unspecified.

### Changed

- Runic now uses OTP's `:crypto` directly for execution ID generation and
  no longer depends on `:uniq`. Execution IDs remain typed Runic identities.
- Reduce repeated graph traversal and allocation in long chains, wide
  workflows, and Joins. Older snapshots gain the Call index on decode.
- Check for overlapping target paths by sorting assignments per input port
  and comparing adjacent paths.

### Fixed

- `Runic.rule` captures pinned variables in `condition:` functions even
  without meta expressions. The bindings survive workflow log replay.
- Restoring closures that read map fields such as `state.steps` no longer
  emits a deprecation warning. Closure hashes are unchanged.
- Preserve causal depth for implicit edge weights and initial accumulator
  state when reading Fact ancestry.

## 0.1.0-alpha.13 - 2026-10-27

### Added

- Store adapters can implement `for_workflow/2` to derive workflow-specific
  state for execution and recovery. Existing adapters keep shared state.

## 0.1.0-alpha.12 - 2026-10-15

### Changed

- **Event-log compatibility:** older Runic readers cannot replay
  `ActivationSuppressed` or `ExecutionUncertain` events. Upgrade readers before
  writing logs that contain these events. Historical logs without suppression
  events cannot restore unrecorded suppressions.

### Added

- `Runic.batch/2` supports batch execution. Execution observations expose
  outcomes and progress for individual runs.
- JoinCompleted records exact selected contribution hashes, defaulting to unknown
  for old records. Result production metadata preserves this provenance through
  full/ref replay and snapshots. No historical parent superset is fabricated.
- Explicit child Call output boundaries, occurrence identities, and scoped
  suppression. Call-containing Joins select contributions within one input root;
  unrelated native Joins retain their previous matching behavior.
- Completed Call result acceptance checks transient preparation data before
  owner completion events or hooks. Invalid data records a failed activation
  while the Worker remains alive.
- `ActivationSuppressed` events record pending downstream edges changed to
  `:upstream_failed`, so full and lean replay preserve those changes.

### Fixed

- Join failure lineage uses selected contributions in both arrival orders;
  static Call ancestry does not protect independent values. Aliases of one
  compiled output producer retain Call many cardinality, with explicit conflict
  handling for alias overrides.
- Pending Call-containing Join output survives sibling child/request skip in
  either contribution arrival order. Join delivery activations are recorded for
  event replay. Nested Call re-exports retain many cardinality when contract-only
  ports are added.
- Missing and contract-only output references retain empty/nil result lookup.
  Nested Workflows can mix compiled exports with contract-only ports. Ordinary
  source exports, including Map, retain last-value defaults unless explicitly many.
- Whole-component Call wiring uses the public producer. Old logs that recorded
  dead source Workflow edges without an output producer need an authored
  definition update; no omitted producer is inferred during replay.
- Failed and skipped activations preserve unrelated ready work in the two-input
  case. Suppression supports `FactRef` recovery and treats handoff ancestry that
  leaves the receiving graph as a local root boundary.
  See [#42](https://github.com/zblanco/runic/pull/42).

## 0.1.0-alpha.11 - 2026-09-17

### Changed

- Reduce dispatch context allocation, support bounded activation preparation,
  and use Multigraph `0.16.1-mg.5` for partition-local graph operations.

## 0.1.0-alpha.10 - 2026-09-04

### Changed

- **Breaking:** generated workflow identities now use versioned,
  domain-separated SHA-256 `%Runic.Identity{}` values instead of integer
  `phash2` hashes. This affects component, connection, workflow artifact, Fact,
  activation, and attempt identifiers. See [#18](https://github.com/zblanco/runic/pull/18).
- Facts distinguish payload digests, causal content digests, and occurrence
  IDs. Equal payloads at different fan-out indexes remain separate occurrences.
  `Fact.hash` mirrors the typed occurrence ID; explicit legacy integer and
  binary hashes remain a compatibility input, not an automatic history migration.
- Identity documents use Runic's canonical encoding. Unsupported structs and
  process-local values raise `Runic.Identity.CanonicalError`; applications must
  supply portable data or an explicit `Runic.Identity.Projectable` implementation.
- Workflow artifact hashes incorporate registered semantic component
  projections, including Step/Condition contracts. Rebuild preserves recorded
  authored closures. Runtime context is excluded from artifact identity.
- Cytoscape exports full tagged identity strings in its JSON `hash` fields.

### Added

- `Runic.Identity` digest, derivation, verification, and textual representation
  APIs, plus the `Runic.Identity.Projectable` protocol for explicit projections.
- Explicit Fact occurrence IDs through `Fact.new(id: identity, value: value)`;
  conflicting `id`/`hash` inputs and invalid typed occurrence IDs are rejected.
- Separate Runnable activation and attempt identities, carried through lifecycle events.
- Payload digest verification during FactRef hydration and optional
  `save_payload/3` / `load_payload/2` Store callbacks implemented by ETS and Mnesia.
- Canonical byte vectors and a reproducible identity benchmark in `.docs`.

### Fixed

- Distinct Facts no longer silently alias due to the reported 32-bit hash
  collision, through either `Step.new` or `Runic.step` construction.
  Conflicting identity evidence raises `Runic.Workflow.IdentityConflictError`
  before Fact insertion. See [#16](https://github.com/zblanco/runic/issues/16).
- Projected structs cannot encode as ordinary tuples; external function
  bindings cannot alias literal MFA tuple data.
- Binding-dependent Step, Condition, Reduce, and Accumulator macros use the
  same portable binding projection, including pinned external function captures.

### Upgrading from `0.1.0-alpha.8` or `0.1.0-alpha.9`

The identity change shipped in `0.1.0-alpha.10`. For earlier Git checkouts
that reported `0.1.0-alpha.9`, check the Git revision and identity scheme
before reusing stored data.

1. Update the Runic requirement in the consuming application's `mix.exs`.
   Run `mix deps.update runic`, review transitive changes, and commit `mix.lock`.

2. Audit integer-only hash guards, parsing, database columns, and UI identifiers.
   Use typed identities for internal maps and graph lookup. At JSON or other
   text boundaries, use `Runic.Identity.to_string/1`; do not use shortened
   display strings, truncate digests, or rehash them through `phash2` for lookup.
   Keep application-authored node names and business IDs separate from these keys.
   Integer database columns need an explicit migration: a full tagged identity
   fits a text column, not a SQL integer. Update both write and lookup paths.
   Preserve legacy keys separately or tag them with their original scheme;
   converting an old integer to text does not turn it into a SHA-256 identity.

3. Audit values passed into Facts and captured bindings. Plain maps, lists,
   tuples, binaries, atoms, integers, and finite floats are supported. Registered
   struct projections are explicit; arbitrary structs, PIDs, ports, references,
   and live functions are not portable payloads. External function captures in
   closure bindings are projected by MFA. Keep process handles and executable
   callbacks in runtime context instead of content-addressed data.
   This restriction also applies to familiar structs such as `DateTime` and
   `MapSet`, and to nested `%Runic.Workflow{}` values. A map containing an
   unsupported struct is still unsupported. For timestamp-only interchange,
   explicitly convert to ISO 8601 at the application boundary; otherwise define
   a projection that preserves the timestamp semantics your application needs.
   Canonical version 1 also defaults to limits of 64 nesting levels, 100,000
   items, and 16 MiB of encoded bytes.

4. Rebuild compiled workflow caches from authored definitions under the new
   code. There is no general old-hash-to-new-hash upcaster. Preserve old logs and
   snapshots with their original runtime; do not mix old and new graph identities
   in one continuing execution. For disposable development runs, start fresh
   executions after rebuilding definitions. For retained executions, finish or
   isolate them on the old runtime, or implement and validate an application-specific
   migration of every node, Fact, edge, event, and store reference. Do not delete
   durable history merely to get tests passing.

5. Exercise construction, execution, serialization, replay, and storage in the
   consuming application. New Store payload callbacks are optional; a custom
   store must still accept typed keys wherever it stores generated Fact IDs.
   Register custom projections in application source before protocol consolidation,
   and include every field that changes the value's meaning.

   For example, a value object can define its complete versioned document in a
   separate implementation file:

   ```elixir
   defimpl Runic.Identity.Projectable, for: MyApp.Money do
     def identity_document(%MyApp.Money{currency: currency, minor_units: amount}) do
       %{version: 1, currency: currency, minor_units: amount}
     end
   end
   ```

   This defines identity, not serialization or reconstruction. Nested structs
   need their own projections. Do not add an unrestricted `Any` fallback or
   drop meaningful fields merely to make hashing succeed.
