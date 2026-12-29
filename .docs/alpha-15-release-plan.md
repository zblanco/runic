# Runic 0.1.0-alpha.15 release qualification

29 December 2026 · [PR #57](https://github.com/zblanco/runic/pull/57) · [alpha.14](https://hex.pm/packages/runic/0.1.0-alpha.14) · [Upgrade guide](../guides/durable-execution.md#upgrading-stored-workflows-to-alpha15) · [Ordered preparation experiment](#ordered-preparation-experiment)

**One candidate on `release/alpha-15`.** The maintainer merged #57 at `5ce45ee`. Its tree equals the reviewed `7c9055d` tree. The local branch adds the development lock refresh (`bf4c633`), rule and recovery fixes (`50fa8ea`), release materials (`dba0ef2`), captured function and state-machine isolation (`bac059f`), and state output wiring (`213289d`). There is no interim publication. The tested tarball is `runic-0.1.0-alpha.15.tar`, SHA-256 `046a494d7bee6dcb8db9c08aec6b0cddf871c90587419ea9aee4619374a7b69d`.

## Decision and checks

**Local checks passed for a single alpha.15 release.** Hold publication for maintainer review of the follow-up commits. The changes are local. No release tag or Hex upload has been made.

| Check | Local evidence |
|---|---|
| Clean checkout | Elixir 1.19.5 and OTP 28. Locked resolution, Hex audit, format check, compilation and ExDoc with warnings as errors passed. Two independent builds produced identical tarballs. Hex publication dry run passed. |
| Runic tests | All three runs in the matrix below passed. Two timing assertions failed on an intermediate build during simultaneous consumer compilations. The parallel Promise cancellation and FlowBatch fan-out cases passed 26 focused runs with their original timeouts. |
| Cross-VM replay | New writer and reader agreed on one pending reaction, `:left` after completion, and a reduction of 12. Old unmatched IDs stopped all three resume modes before dispatch. Replaying copies with exact IDs from the original compiler recovered all three results. Every split of the new rule fixture passed snapshot and suffix replay. |
| Verification | All seven standalone Lean models and the five Lynx append laws passed on Lean 4.36.0. The [scope and assumptions](../verification/README.md) still apply. The append source digest matches the recorded proof input. These checks do not establish whole-system crash safety. |
| Adapter packaging | Both test-only contracts ship in `test/support`. A disposable signed registry resolved the actual tarball via Hex in clean adapter dependency directories. SQLite passed 49 tests and RocksDB passed 46. The local PostgreSQL adapter passed 18 on a dedicated PostgreSQL 16 database. |
| Jido | Main `39544a42` passed 3,703 fast tests and one doctest, 509 integration tests and 15 PostgreSQL 17 service tests. The [20 ordering probes](https://gist.github.com/mikehostetler/f91249b404cdb4c2e9fa6ab7db4e180e) matched the baseline CSV on main and `f60c15d3`. Both used the unpatched candidate. No provider calls. |
| Jido upgrade | At `f60c15d3`, a separate BEAM running the locked alpha.14 wrote two completed branches and an approval wait to SQLite. The candidate received the same approval twice, returned 42 both times, and the side-effect log contained each branch exactly once in both packed and separate layouts. |
| Libbit | A disposable copy passed `mix precommit` against the extracted package. Core reported 1,856 tests with 23 skipped and web reported 729 with 78 skipped. Both reported zero failures. A two-VM artifact comparison and a separate SQLite workspace rehearsal confirmed the need to refresh active artifacts. |

The final Libbit run used four schedulers, an isolated PostgreSQL test database and temporary SQLite files on tmpfs. Earlier rehearsals encountered migration timeouts during concurrent builds and a web test database ownership failure. The affected web test passed individually and the final full run passed. The workspace rehearsal preserved the old artifact and revision, restored admission and reused the new artifact on a second snapshot. Workspaces with newer review drafts still need a targeted migration.

SQLite was at `7b31650`. RocksDB was at `3f876e7` plus local changes. PostgreSQL had no commit. Libbit was a working copy based on `bd8660e`. All consumer dependency changes were confined to disposable copies. No public pins changed. These results are local. Hosted CI has yet to run against the follow-up commits.

## Core regression coverage

| Elixir | OTP | Schedulers | Seed | Tests | Doctests | Failures | Skips |
|---|---|---:|---:|---:|---:|---:|---:|
| 1.19.5 | 28.5 | 5 | 57 | 2,078 | 56 | 0 | 0 |
| 1.19.5 | 28.5 | 5 | 15 | 2,078 | 56 | 0 | 0 |
| 1.18.3 | 27.2 | 5 | 15 | 2,078 | 56 | 0 | 0 |

The 1.18.3 test lane used the dependencies already resolved by the primary lane. An online request from its older Hex client encountered a TLS certificate error. No TLS settings were relaxed.

All 13 previously skipped cases now run. Explicitly enabling the old tests on the intermediate candidate exposed two content-addressability failures and four old composition or reactor failures. The four also failed on alpha.14. Two same-site pinned functions with multipliers 2 and 3 originally returned only 10 for input 5. Two captured state machines also shared an accumulator. After the fixes both products appear. After replay and another input of 2 the independent states are 14 and 21.

- Scope keyword and function rule nodes by closure and state-machine internals by binding and reactor position. Reinsert private edges with the new IDs to preserve label indexes. A live waiting Join contribution of 106 now survives lazy replay. Unrelated history stays cold.
- Preserve state-machine registration across transmutation and merge. Connect a consumer to the accumulator when its parent is the state machine. Verify both the named machine and the reducer selector against actual outputs and rebuilds.
- The tests use explicit pins for captured values, `Workflow.add/3` for registered components, and observable lock transitions through quiescence. They no longer assume implicit lexical capture, component registration by low-level `add_step/2`, or a fixed number of internal reaction cycles. A named merge still exercises `Workflow.merge/2`.

## Upgrade boundaries

- Stop inputs, drain and checkpoint Workers. Preserve the original application, Store, facts and snapshots. Use isolated probes before enabling effects. Restart Workers with runtime context, policies, dispatch and persistence options supplied again. Existing open Workers use the previous in-memory buffer order.
- Preserve `ComponentAdded.node_ids`. If `Runner.resume/3` reports `:unknown_replay_node` or `:ambiguous_replay_node`, quarantine that stream. Recover only with a verified mapping from the original compiled application or reconcile effects and rebuild a fresh history. An old reader can fail on new rule identities. Roll back the application and its pre-upgrade data together.
- Receipt-aware Stores fence retries. Legacy adapters retain their previous semantics. Keep `atomic_facts`, snapshot publication, `prepare_slots` and vertex sharing opt-in. A receipt does not make a remote effect exactly once. Mike’s proposed ordering callback remains a measured follow-up below.
- Consumers that fingerprint the Runic version must recompile stored definitions. One pure downstream tool returned 7 on both releases while the new runtime correctly rejected the previous artifact. Preserve the original artifact for old run references.

## Release procedure

1. Review the local follow-up commits against `5ce45ee`. After approval, merge the candidate and confirm the approved tree, including the shipped contract files. Repeat the gates on any changed source or package inputs.
2. Run these checks from a clean checkout. Compare the tarball checksum with the value above. Keep Hex credentials out of the checkout.

```sh
mix deps.get --check-locked
mix hex.audit
mix format --check-formatted
mix compile --warnings-as-errors
mix test --seed 57
mix test --seed 15
mix docs --warnings-as-errors
mix hex.build
sha256sum runic-0.1.0-alpha.15.tar
mix hex.publish --dry-run --yes
```

3. Only after publication approval, publish once with `mix hex.publish`. Verify the Hex version and checksum, docs and clean consumer resolution. Record the released commit and date. Use `mix hex.publish docs` only for a documentation retry. Refresh adapter pins and consumer locks in their own reviews after publication.

To repeat the [Jido upgrade](alpha-15-jido-upgrade.exs), set `PROBE` to its absolute path and `FIXTURE` to a new directory path. In a disposable Jido `f60c15d3` checkout, use the locked alpha.14, run `MIX_ENV=test mix deps.get --check-locked` and `MIX_ENV=test mix run "$PROBE" write "$FIXTURE"`. Change only the disposable Runic requirement to the extracted package path, recompile the dependency and Jido, then run `MIX_ENV=test mix run "$PROBE" read "$FIXTURE"`. Use only trusted fixtures.

## Historical controls before the merge

Elixir 1.19.5, OTP 28, `mix test --seed 57`. Each run also reported 56 doctests and 13 skipped tests.

| Tree | ExUnit | Additional checks |
|---|---:|---|
| Exact PR | 2,068 tests, 0 failures | Changed Elixir files formatted. Docs with warnings as errors passed. Local package built with the existing alpha.14 version. |
| PR + working source, test and lock | 2,070 tests, 0 failures | Working Elixir files formatted. New tests cover factory isolation and legacy definition reconstruction. |
| PR + candidate lock only | 2,068 tests, 0 failures | Locked resolution, Hex audit, full formatting check and docs with warnings as errors passed. |

**Lockfile.** `mix hex.audit` reported 44 findings across Bandit, HPAX, Mint, Plug, Plug Crypto, Req and Tidewave on the PR lock. The initial working lock updated seven packages and removed five entries. It left one [Plug upload advisory](https://osv.dev/vulnerability/EEF-CVE-2026-155471) on 1.20.6. In a disposable copy, the working lock with only Plug moved to [1.21.0](https://hex.pm/packages/plug/1.21.0/files/CHANGELOG.md) passed. A fresh update also moved Telemetry. The tested lock retains 1.4.2. These findings are in development tooling. The package lists only Telemetry, Multigraph, GenStage and Flow as runtime dependencies. The release branch now contains this minimal refresh.

### Why replay needed a release check

Before the follow-up fixes, the [keyword rule compiler](../lib/runic.ex) keyed its internal condition and reaction by syntax. Two bindings from one factory could share nodes. The initial edit scoped them to the closure, recorded both identities in [ComponentAdded](../lib/workflow/component_added.ex) and restored them through [Workflow](../lib/workflow.ex) and [Rule](../lib/workflow/rule.ex). In the live two-rule probe, main and #57 returned no result for the second binding. The working tree returned the correct second result.

The original legacy test cleared `node_ids` on a newly constructed build event. Its expected IDs come from re-evaluating that same closure. A real older execution includes references to the **original** producer IDs. Comparing only reconstructed definitions misses that distinction.

[The probe](alpha-15-replay-check.exs) serialized actual build and execution events in one VM and replayed them in another. One gate had a pending reaction. A second cut had finished it. A captured Map/Reduce had produced 12. These results concern those three fixtures and `Workflow.from_events/1`. They do not describe every old workflow or every snapshot codec.

| Writer → reader | Pending gate | Completed gate | Completed Map/Reduce |
|---|---|---|---|
| alpha.14 → alpha.14, PR or working | 0 ready, no output | Empty | Empty |
| PR → PR or working | 0 ready, no output | Empty | 12 |
| Working → working | 1 ready, then `:left` | `:left` | 12 |
| Working → PR | FunctionClauseError | FunctionClauseError | 12 |

The alpha.14 control already fails these older histories. Passing the new replay tests cannot certify existing stores. The new rule data also makes a blind rollback to #57 unsafe.

The candidate addresses these cases in the [bound rule tests](../test/bound_rule_test.exs) and the [real alpha.14 history tests](../test/alpha14_replay_test.exs). The archived ETF has genuinely absent fields. The accompanying ID file comes from the original compiled definitions. A match on name and public hash alone cannot prove arbitrary old histories safe. This regression uses known bindings, shapes and expected outputs. Never infer a multi-branch mapping from enumeration order.

Reproduce with two disposable directories containing the desired sources, resolved dependencies and `MIX_ENV=test mix compile` output. Run from the checkout containing the probe, pointing `WRITER` and `READER` at those directories. Only read a trusted, freshly generated fixture. A failing reader exits 1. The live pair result prints separately.

```sh
probe="$PWD/.docs/alpha-15-replay-check.exs"
scratch=$(mktemp -d)
(cd "$WRITER" && elixir --erl '+S 4' -pa '_build/test/lib/*/ebin' "$probe" write "$scratch/log")
(cd "$READER" && elixir --erl '+S 4' -pa '_build/test/lib/*/ebin' "$probe" read "$scratch/log")
```

## Ordered preparation experiment

**Yes, pursue Mike's proposal as a follow-up.** In [his first comment](https://github.com/zblanco/runic/pull/57#issuecomment-7856561692), Mike reports 3,579 selected Jido checks on both revisions, 451 integration tests on the PR, 15 Postgres tests and SQLite resume across VMs with packed and separate checkpoints. His 32-branch Worker reductions fell from 2.31 million to 372,000 with `prepare_slots`. That comparison measures Worker reductions only.

[His follow-up](https://github.com/zblanco/runic/pull/57#issuecomment-7858693695) addresses a different path. I recomputed these four-slot medians from the [gist's 1,800 saved timings](https://gist.github.com/mikehostetler/f91249b404cdb4c2e9fa6ab7db4e180e) and compared its 20 ordering probes. Each cell uses 20 in-memory calls. Mike patched both libraries. These timings are from the original experiment. The release checks above reran the ordering probes only.

| Median ms | PR eager | Eager descriptors + cheaper Join | Ordered queue |
|---|---:|---:|---:|
| AgentServer, 32 siblings | 40.84 | 27.73 | 17.49 |
| AgentServer, 96 siblings | 454.40 | 167.87 | 49.08 |
| AgentServer, 8 serial steps | 7.20 | 7.50 | 7.29 |
| Direct Exec, 96 siblings | 40.21 | 38.03 | 41.03 |

The 96-sibling AgentServer result is **9.26×** end to end versus PR eager and **3.42×** versus the intermediate control. Runnable constructions fell from 23,378 to 296. Direct Exec already constructed 296. Leave that path alone. All 20 saved ordering results agree across stock, eager and ordered. Removing ordering changed which error won and allowed a child to start before a shallower sibling failed in 3/3 probes.

[Current Jido main](https://github.com/agentjido/jido/blob/39544a428c695134d39a805569dd5374eea2233e/lib/jido/agent_server/worker/execution.ex#L250-L267) still passes `runnable_order`. Its [key](https://github.com/agentjido/jido/blob/39544a428c695134d39a805569dd5374eea2233e/lib/jido/agent_server/worker/execution.ex#L354-L364) reads depth, component name, Map occurrence index **from the input value**, and activation identity. [Runic descriptors](../lib/workflow.ex) currently expose only two hashes and the activation kind. Passing a partial Runnable to the old callback could silently change results. The [Worker's eager fallback](../lib/runic/runner/worker.ex) is correct.

1. **Port the counterexamples before optimizing.** Use held tasks and explicit release signals. Compare failure selection at 1/4/8 slots, reverse completion, no deeper child while a shallower sibling is outstanding, immediate sibling refill, equal values and duplicate effects. Keep transform visibility and full scheduling inputs.
2. **Separate the costs.** Measure cheaper Join arrivals independently, verifying completion against current coordinator state. Then compare eager, ordered descriptors without caching, and a queue that reuses the sorted eligible depth. Keep direct Exec and serial paths as controls.
3. **Try a small explicit opt-in.** A candidate Worker option such as `activation_order: fun` with `prepare_slots: true` would key a lightweight view. Runic owns minimum active/ready causal depth and stable identity tie-breaking. Jido owns the domain-specific key. Start with one closed input, automatic dispatch and the default scheduler. If ordering needs an unresolved value, preserve the original eager callback and resolved-input semantics. Test it as a fallback pair. Never silently drop the key. Keep arbitrary transforms, custom grouping, promises and unsupported activations on their existing paths.
4. **Bound preparation and invalidate safely.** Reuse `activation_descriptors/1` and the current pending-edge check. Keep only compact ranks and references for eligible work. Do not retain a lazy stream over an old graph in Worker state. Sorting arbitrary keys can still cost linear memory in frontier width. Revalidate membership, in-flight identity and depth on refill. Handle skips, deferrals, inline changes, cancellation, new inputs and resume by discarding stale plans and recomputing from current state. Persist no scheduling cache.
5. **Adopt only on equivalence.** Recheck Mike's pinned Jido revision `f60c15d3` and current main on a supported OTP/Elixir pair. Record call latency, Worker and VM reductions, construction counts and peak/retained memory at 1/4/8 slots, including lazy recovery. Require identical ordering probes, no missing or duplicate work and repeatable gains on wide AgentServer calls before proposing an API. Keep the default unchanged.
