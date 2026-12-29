# Ordering sibling activations before preparation

29 December 2026 · [Scheduling guide](../guides/scheduling.md#ordering-by-node-and-input) · [Runic benchmark](../bench/ordered_slots.exs) · [Mike Hostetler's experiment](https://gist.github.com/mikehostetler/f91249b404cdb4c2e9fa6ab7db4e180e)

A Worker using a full Runnable sort key has to prepare the frontier on every
refill. Wide forks repeatedly build the same invocation contexts. At the
following Join, each speculative context also reads earlier arrivals.
The [follow-up to #57](https://github.com/zblanco/runic/pull/57#issuecomment-7858693695)
asked whether Runic could preserve ordering without paying both costs.

## What changes

```mermaid
flowchart TD
  A[Automatic Worker with by_input and prepare_slots] --> B{Can this depth be queued?}
  B -->|No| C[Prepare all and apply the same key after resolution]
  B -->|Yes| D[Sort the lowest depth by key and activation ID]
  D --> E[Keep only pending edge references]
  E --> F[Check each selected edge and prepare free slots]
  F --> G{Task settled}
  G -->|More siblings| E
  G -->|Only active siblings| H[Wait for those tasks]
  H --> G
  G -->|Depth drained| B
  G -->|Failure or loss| I[Discard queue and stop admission]
```

Queue construction starts with no in-flight tasks. The queue removes a
prefix when the default scheduler admits it. Only ordinary completions
can reuse the suffix. Supported nodes consume one activation and produce
deeper work. A queued Join dispatches a receipt and its coordinator decides
completion against the latest graph. A new input or policy skip invalidates
the queue. If tasks are still active, the eager path accounts for their
identities and depth. There is no queue in a checkpoint or event.

The opt-in requires a pure key. Sorting uses O(w) temporary space and retains
O(w) references at width w. Constructing contexts is bounded by free slots.
Total workflow history, task data and fan-out emission can still grow.

## Jido measurements

Median milliseconds for complete calls at four slots. Values are eager → ordered.
These are local, in-memory results with deterministic Actions. There was no
network inference or durable storage in these timings.

| Workload | [Jido main at test time](https://github.com/agentjido/jido/commit/858229dfc40c9ae055f061211a082c71bf4aa1b6) | [Mike's revision](https://github.com/agentjido/jido/commit/f60c15d306942a3514f3d75ca80882da4b0e54f8) |
|---|---:|---:|
| AgentServer, 8 serial steps | 11.32 → 12.47 | 12.33 → 11.22 |
| AgentServer, 32 siblings | 72.98 → 24.82 | 75.75 → 29.84 |
| AgentServer, 96 siblings | 801.36 → 65.07 | 760.89 → 65.23 |
| AgentServer, 96 failing siblings | 133.39 → 41.94 | 123.26 → 34.26 |
| AgentServer, 32 siblings sleeping 2 ms | 87.33 → 48.68 | 78.77 → 48.12 |
| AgentServer, 32 Map items | 3.86 → 3.51 | 3.84 → 3.65 |
| Direct Exec, 96 siblings | 57.53 → 56.62 | 55.81 → 58.55 |

At 96 siblings on main, median VM reductions fell from 40.24M to 2.84M.
Separate traces counted 23,390 → 296 calls to `Runnable.new/3`. The exact
eager count varies with completion order. The four block speed ratios
ranged from 11.07× to 14.15×. At 32 siblings and one or eight slots the
ratios were 2.35× and 2.67×. Serial results varied by block. Direct Exec
used 296 constructions in both modes and its code is unchanged.

### Repeating the consumer comparison

Use disposable checkouts of each revision and this Runic branch. Resolve
Jido's locked dependencies with `MIX_ENV=test mix deps.get --check-locked`,
then replace only the Runic requirement with the checkout path. In
`Jido.AgentServer.Worker.Execution.start_runic_worker/6`, compare the
existing `runnable_order: &execution_order/1` against these options.

```elixir
prepare_slots: true,
runnable_order: {:by_input, &input_order/2}
```

```elixir
defp input_order(node, fact) do
  index =
    case Jido.Exec.Fact.value(fact) do
      {:jido_map_item, index, _id, _params} -> index
      _ -> 0
    end

  {Map.get(node, :name), index}
end
```

The temporary comparison patch selected those options for
`:persistent_term.get(:spike, :ordered) == :ordered` and used the existing
key otherwise. That switch belongs only in the benchmark. Use the gist's
`fixtures.exs`, `measure.exs` and `check_order.exs` without its prototype
patch. Replace the prototype detection in both scripts with
`Code.ensure_loaded?(Runic.Runner.OrderedSlots)` and restrict the check
script's PR list to `[:full, :ordered]`. Run from each Jido checkout with
`PROBES` pointing to the adjusted scripts and `OUT` to a fresh directory.

```sh
export MIX_ENV=test ERL_FLAGS='+S 4:4'
mix compile
mix run --no-compile "$PROBES/check_order.exs" pr "$OUT/checks.csv"
for block in 1 2 3 4; do
  modes=full,ordered
  case "$block" in 2|3) modes=ordered,full ;; esac
  mix run --no-compile "$PROBES/measure.exs" "$OUT/samples.csv" "$block" "$modes" 5
done
```

Each cell has two warmups per block and 20 measured calls. One caller,
one attempt, Elixir 1.19.5, OTP 28.5 and Ryzen 7 5800X. The machine was
shared with development work. All 20 results per mode on both revisions
matched the gist's stock CSV after removing the mode column, including
failure selection at 1/4/8 slots, reverse failure completion, immediate
refill, child blocking, repeated occurrences, duplicate effects and
transform visibility. The consumer changes were confined to local copies.

## Runic benchmark

Run `ERL_FLAGS="+S 4:4" mix run bench/ordered_slots.exs` in a fresh VM.
The same node/input key is used with slot preparation disabled and enabled.
The fresh case times Worker startup through idle. Lazy times resume from
a saved pending input through idle. Both include the final ETS save.
The benchmark verifies every ordered output. It alternates mode order,
warms each case once and records five samples per mode.

| 96 branches, 4 slots | Fresh eager | Fresh ordered | Lazy eager | Lazy ordered |
|---|---:|---:|---:|---:|
| Median ms | 477.01 | 19.48 | 664.54 | 174.33 |
| Median Worker reductions | 29.05M | 0.55M | 30.16M | 8.00M |
| Median VM reductions | 29.43M | 0.86M | 36.45M | 14.28M |
| Runnable constructions | 13,873 | 193 | 13,873 | 9,313 |
| Highest Worker memory sampled at dispatch, MB | 7.64 | 2.06 | 13.09 | 7.85 |
| Idle Worker memory after GC, MB | 2.55 | 1.57 | 4.12 | 4.12 |

The last three rows come from a separate instrumented run. Dispatch
samples can miss peaks and exclude task heaps. The VM-wide call counter
requires a dedicated VM. Heap sizes vary with garbage collection.
Lazy recovery can initially encounter unresolved facts and use eager
preparation. The decrease in transient work gives no general guarantee
about retained memory.

### Separating the costs

A separate local experiment varied the fresh 96-branch, four-slot case.
The two intermediate controls were temporary edits to the benchmark VM.
The PR exposes only the eager and queued modes. Median Worker reductions
over five runs were as follows.

| Preparation | Worker reductions | Runnable constructions |
|---|---:|---:|
| Full eager | 29.05M | 13,873 |
| Eager with descriptors and Join receipts | 9.56M | 13,873 |
| Recompute eligible order on every refill | 12.77M | 193 |
| Reuse eligible order until the depth drains | 0.55M | 193 |

The receipt control called `Workflow.prepare_slots/3` with an empty active
set and a limit above the workload size before regular eager filtering.
The recompute control rebuilt and sorted the lowest pending depth on
each completion, excluded in-flight node/fact pairs and prepared only
free slots. Repeated ranking can cost more than the contexts it saves.
The queue avoids both repeated sorts and speculative Join snapshots.
