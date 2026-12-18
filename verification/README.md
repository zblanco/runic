# Conditional append proofs

From the Runic root run the following with Lean and Lake 4.36.0 on PATH. With Elan installed the script selects [the toolchain](lean-toolchain) for the isolated Mix install. The first run builds [Lynx](https://github.com/josevalim/lynx/tree/8003771a32767dddaf99633ef697c35e21d90fd9).

```sh
LYNX_CACHE=0 LYNX_DEBUG=lean elixir verification/append.exs
```

The script recompiles the [actual Store decision](../lib/runic/runner/store/append.ex) into an ignored directory, so neither a published dependency nor a hand-translated replica supplies the function. The verification project adds no application dependency. The generated Lean sources are under `tmp/Runic.AppendProofTest`. Lynx reports **one group containing five laws**.

The [laws](append.exs) quantify over integer generations and canonical input terms. They construct an Append struct and an actual position map, and cover the following cases.

| Assumption | Required outcome |
|---|---|
| Different integer generations, arbitrary receipt | Stale generation |
| Same integer generation and matching digest receipt | Original cursor, even after head movement |
| Same integer generation and different exact digest | Operation conflict |
| Same integer generation, no receipt and matching head | Commit |
| Same integer generation, no receipt and different exact head | Sequence mismatch |

Checked locally with OTP 28, Elixir 1.19.5, Lynx revision `8003771a32767dddaf99633ef697c35e21d90fd9` and Lean 4.36.0. The SHA-256 of the checked append source was `c5c405ea2bc648a382ce8f0d23cb9c814c30503c2558c2844e77e5daa9da761a`. In a disposable copy replacing the sequence mismatch return with `:commit` failed the mismatch theorem. The results rely on the Lynx translation and runtime model. Independent proof export has not been checked.

These theorems concern a pure decision on supplied data. They assume a valid receipt lookup and trustworthy digest comparison. Storage atomicity, stream isolation, outcome reconciliation, liveness, snapshot codecs and recovery equivalence require separate arguments. Keep the [bounded table](../test/runner/store_append_test.exs) and [shared adapter regressions](../test/support/durable_store_contract.ex) in the ordinary test loop.

## One-key command model

Run `lean verification/Outbox.lean` from the Runic root with the same toolchain.
[Outbox.lean](Outbox.lean) is a hand-written protocol model. Induction over
all finite histories proves that at most one callback invocation occurs and
each consumed value matches the terminal receipt. Witnesses cover both
successful delivery and loss of the sole permission before dispatch.
Changing the invoke transition to keep the permission caused the invariant
proof to fail locally.

The model abstracts one unique immutable key and linearizable transitions.
The saved pending projection corresponds to emission. A successful exclusive
claim creates one volatile permission. Losing it or sending the request leaves
an uncertain durable state. Settlement abstracts a returned value or valid
evidence from reconciliation. Consumption abstracts the saved workflow
acknowledgement. Racing losers and recovery reads are stuttering steps.
Crashes erase volatile permission and preserve committed state.

This is a model-level safety result. A refinement proof for the Worker,
concurrent Store transactions, the projection and the dispatcher remains
open. No fairness or provider idempotency is assumed. Without evidence an
unknown outcome may remain blocked indefinitely. See the [shared
regressions](../test/support/durable_store_contract.ex) for concrete histories.

## Recovery decisions and catalog pages

The same [model](Outbox.lean) includes a host-side decision over a workspace,
workflow, generation and effect key. Every non-skip decision requires an
authorized exact match. An unknown attempt can never issue a fresh claim,
settlement requires evidence and preserves the single-dispatch bound, and an
acknowledgement requires the corresponding receipt. The page theorem partitions
a frozen remaining cursor interval into a nonempty bounded page and its suffix.
It assumes a positive page size and contiguous retained records.

The model treats matching evidence, authorization, stable ownership and atomic
journal transitions as inputs. It does not prove the host's evidence reader,
lock implementation or database durability. The proof adds no runtime library.

## Full recovery model

Run `lean verification/FactResolution.lean` from the Runic root.
[FactResolution.lean](FactResolution.lean) models the bounded verifier used in
[FactResolver](../lib/workflow/fact_resolver.ex). For every finite sequence
of independently read rows, reuse and direct verification produce the same
ordered occurrence metadata and payloads or both fail. Slot selection can
collide arbitrarily. The proof permits any deterministic verification function
and any eligibility predicate. It assumes that matching the full identity and
an eligible value implies identical verifier inputs.

This is a hand-written model. The implementation tests exercise exact term
comparisons, signed zeros, mismatched digest suffixes, legacy references and
generated histories against independent resolution. The model leaves
Elixir term semantics, canonical encoding, Store reads and generation checks
to those tests and the caller.

## Flat map joins

Run `lean verification/MapJoin.lean` with Lean 4.36.0. The model uses the
producer and input occurrence from each arrival's ancestry. Inserting an
arrival for another input anywhere in the list leaves selection unchanged.
A complete selection has the declared parent order and every contribution
belongs to the same occurrence. The model assumes distinct, stable IDs and
trusted ancestry. The [runtime tests](../test/workflow/map_reduce_replay_test.exs)
exercise live and replayed graphs, equal-valued inputs, a joined reduction
and cuts before and after fan-in. The proof covers selection only.

## Immutable fact groups

Run `lean verification/FactBatch.lean` with Lean 4.36.0. A successful
write preserves existing values and covers every supplied pair. After
any further writes that preserve those values, retrying a committed prefix
and a suffix has exactly the result of saving just the suffix, including
conflict. This assumes exact keys and values, atomic group commits and
serialized writers. The model does not cover adapter encodings, mutable
legacy writes, storage faults, or the separate event publication step.

## Worker event order

Run `lean verification/EventBuffer.lean` with Lean 4.36.0. For arbitrary
batches, reversing the collected buffer gives the initial history followed
by each batch's graph events and then its lifecycle events. Taking the
frozen length recovers the exact prior append. Keeping the reversed suffix
is equivalent to buffering only the later batches. This list model assumes
a correct frozen length. The Worker tests exercise receipt identity, hooks,
lost acknowledgement and failure on the next append. The model does not
verify the Elixir implementation or storage atomicity.

The publication extension of `FactBatch.lean` adds an ordered log of
references. Starting with all references covered, every completed prefix
of a transaction history preserves coverage. A rejected journal operation
or failed fact save leaves both the old facts and log intact. The model
assumes each combined request supplies all referenced pairs. It allows
fact-only transactions with no references. It does not model a subsequent
event-only append of previously saved values or check native atomicity.

## Distinct-stream group commit

Run `lean verification/GroupCommit.lean` with Lean 4.36.0. Each request
supplies a transition on one stream, returning its next state and reply.
For distinct encoded IDs, planning from one snapshot gives the same final
state and ordered replies as applying the transitions serially. A stream's
state can include the generation, head, events and receipts. The result
depends on the per-stream isolation assumption. Repeating a key requires
a new group. This model assumes atomic publication and does not establish
storage durability, queue timing, or correctness of an adapter's encoding.
See `test/support/group_commit_contract.ex` for the shared integration tests.
