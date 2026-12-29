# Durable Execution and Persistence

This guide covers persisting workflow state, recovering from crashes, capturing runnable lifecycle events, and checkpointing long-running workflows. It builds directly on the concepts from the [Building a Workflow Scheduler](scheduling.html) guide.

> **Prerequisites**: Familiarity with the three-phase execution model (prepare → execute → apply) and building schedulers covered in the [scheduling guide](scheduling.html). Basic knowledge of `Runic.Workflow.SchedulerPolicy` and `Runic.Workflow.PolicyDriver`.

## Why Durable Execution?

Runic workflows are in-memory data structures. When the process running a workflow crashes — or the VM restarts — all progress is lost. For short-lived computations this is fine. But many real workflows are long-running, involve unreliable external services, or must survive infrastructure failures:

- **LLM pipelines** where each API call takes seconds and costs money
- **Order fulfillment** workflows spanning minutes of I/O across multiple services
- **ETL pipelines** processing millions of records over hours
- **Approval workflows** that pause for days waiting on human input

Durable execution means: _the workflow can be stopped, crashed, or restarted and resume exactly where it left off_.

Runic achieves this through three mechanisms:

1. **Event sourcing** — `Workflow.log/1` captures the full history of a workflow as a list of events that can rebuild it
2. **Scheduler policies** — per-node retry, timeout, and failure handling declarative configuration
3. **The Runner** — supervised infrastructure that combines dispatch, persistence, and crash recovery

## Event Sourcing: `log/1` and `from_log/1`

Every Runic workflow maintains a build log — a list of events that describe how the workflow was constructed and what it has produced. This log is a complete record, and you can reconstruct a workflow from it:

```elixir
require Runic
alias Runic.Workflow

# Build and run a workflow
workflow =
  Runic.workflow(name: :example, steps: [
    Runic.step(fn x -> x * 2 end, name: :double),
    Runic.step(fn x -> x + 1 end, name: :increment)
  ])
  |> Workflow.react_until_satisfied(5)

# Capture the full event log
log = Workflow.log(workflow)

# Rebuild the workflow from the log — same graph, same produced facts
restored = Workflow.from_log(log)

# Productions are preserved
Workflow.raw_productions(restored) == Workflow.raw_productions(workflow)
# => true
```

The log contains two kinds of events:

1. **Build events** — `%ComponentAdded{}`, edges, and structural changes that define the workflow graph
2. **Reaction events** — `%ReactionOccurred{}` recording which nodes produced which facts

Together these are sufficient to reconstruct both the workflow's structure and its execution state.

### Upgrading stored workflows to alpha.15

Preserve `ComponentAdded.node_ids` in custom codecs. Rules record their
condition and reaction IDs. A single-step map and a reduce record their
internal fan-out, mapper and fan-in IDs. Evaluating a
captured closure can otherwise produce different IDs on replay, hiding a
completed reduction. Older definitions still load. If the original IDs were
never saved, rebuilding the definition alone cannot reliably repair a
mismatched execution history.

Pin values with `^` when building multiple keyword rules, function rules or
state machines from one factory. Captured values now distinguish rule paths,
accumulators and reactors. Use distinct names for the instances. Unpinned
lexical values are outside the durable capture contract. Previously saved
bound state machines may refer to old private node IDs.
Before replacing a live Worker, stop new inputs, drain its tasks and confirm
the checkpoint. Keep a copy of the journal, facts, snapshots and original
application build. The in-memory event buffer changed order. Restart the
Worker and supply the same runtime options and context on resume.

Test recovery on an isolated copy with effects disabled. Compare expected
pending activations, outputs and Join arrivals for both full replay and a
snapshot with its tail. A successful decode alone cannot establish that old
events are complete. `Workflow.from_events/2` raises
`Runic.Workflow.ReplayError` on an unknown activation or producer, or a
collision between bound rule paths. `Runner.resume/3` returns
`{:error, {reason, event_module, node_hash}}` before dispatch. The reasons
are `:unknown_replay_node` and `:ambiguous_replay_node`. An external
input can legitimately have a producer outside this graph.

For a mismatch, stop automatic retries. If the original compiler and
definitions are available, verify the bindings, names and component hashes
against the stored build. Restore missing IDs on a copy only when each
internal node has a unique match. Otherwise drain on the old deployment
when possible, reconcile external effects and rebuild in a fresh stream
from trusted inputs. Keep older readers away from streams written by
alpha.15. Rollback requires the old application and pre-upgrade data.

For flat maps consisting of a list of steps, or a pair of step lists with
a join, the map closure is the build record. The ordered branch definition
and each step's position determine its internal producer ID. A join matches
each result to the emitted input occurrence that both branches consumed.
Equal input values at separate positions can each contribute a result.
A step connected to a reduce receives the completed reduction, and a cut
after fan-in retains the downstream activation on replay.

This changes producer IDs and generated names for newly compiled flat maps.
Use fresh histories for changed definitions. Previously saved private
pipeline fragments and old histories lacking downstream activation events
have no automatic migration. Nested graphs and arbitrary components inside
maps need their own replay tests.

### Runnable Lifecycle Events

When scheduler policies are used with `execution_mode: :durable`, three additional event types are captured:

- `%RunnableDispatched{}` — records that a runnable was sent for execution, including the resolved policy and attempt number
- `%RunnableCompleted{}` — records successful completion with duration and the produced fact
- `%RunnableFailed{}` — records permanent failure (retries exhausted) with the error and failure action

These events enable crash recovery: by comparing dispatched events against completed/failed events, you can identify _in-flight_ work that was interrupted.

```elixir
alias Runic.Workflow.SchedulerPolicy
alias Runic.Workflow.PolicyDriver

# Build a policy that emits lifecycle events
policy = SchedulerPolicy.new(%{
  max_retries: 2,
  backoff: :exponential,
  timeout_ms: 5_000,
  execution_mode: :durable
})

# Execute with event emission
{executed_runnable, events} = PolicyDriver.execute(runnable, policy, emit_events: true)

# events is a list of %RunnableDispatched{} and %RunnableCompleted{} or %RunnableFailed{}
```

Append these events to the workflow for persistence:

```elixir
workflow = Workflow.append_runnable_events(workflow, events)

# They're included in the log
log = Workflow.log(workflow)

# And survive round-trip reconstruction
restored = Workflow.from_log(log)
```

### Identifying In-Flight Work

After a crash, use `Workflow.pending_runnables/1` to find dispatched-but-not-completed work:

```elixir
# After restoring from a log
restored = Workflow.from_log(log)

pending = Workflow.pending_runnables(restored)
# => [%RunnableDispatched{node_name: :call_external_api, attempt: 1, ...}]
```

This returns `%RunnableDispatched{}` events that have no corresponding `%RunnableCompleted{}` or `%RunnableFailed{}` event — work that was in progress when the process died.

## Scheduler Policies for Resilient Execution

Before diving into the Runner, let's see how scheduler policies make individual steps resilient. Policies wrap the execute phase with retries, timeouts, and fallbacks — all without changing the workflow graph or the `Invokable` protocol.

### Attaching Policies to a Workflow

Policies are a list of `{matcher, policy_map}` rules stored on the workflow. During execution, each runnable is matched top-to-bottom; the first match wins and its policy map is merged over the defaults:

```elixir
require Runic
alias Runic.Workflow

workflow =
  Runic.workflow(name: :resilient_pipeline, steps: [
    Runic.step(fn order -> call_inventory_api(order) end, name: :check_inventory),
    Runic.step(fn order -> call_fraud_api(order) end, name: :screen_fraud),
    Runic.step(fn order -> compute_shipping(order) end, name: :estimate_shipping)
  ])

# Add policies — higher priority rules first
workflow =
  workflow
  # External API calls get retries with exponential backoff
  |> Workflow.add_scheduler_policy(:check_inventory, %{
    max_retries: 3,
    backoff: :exponential,
    base_delay_ms: 1_000,
    timeout_ms: 10_000
  })
  |> Workflow.add_scheduler_policy(:screen_fraud, %{
    max_retries: 2,
    backoff: :linear,
    timeout_ms: 15_000,
    on_failure: :skip  # fraud check failure shouldn't block the order
  })
  # Local computation — fast fail, no retries
  |> Workflow.append_scheduler_policy(:estimate_shipping, %{
    max_retries: 0,
    timeout_ms: 1_000
  })
```

### Using Policy Presets

`SchedulerPolicy` includes presets for common patterns:

```elixir
alias Runic.Workflow.SchedulerPolicy

# For LLM / external AI calls: 3 retries, exponential backoff, 30s timeout
llm = SchedulerPolicy.llm_policy()

# For I/O operations: 2 retries, linear backoff, 10s timeout, skip on failure
io = SchedulerPolicy.io_policy()

# No retries, 5s timeout, halt on failure
fast = SchedulerPolicy.fast_fail()

# Use preset values as policy maps in workflow rules
workflow =
  workflow
  |> Workflow.add_scheduler_policy(:call_llm, Map.from_struct(llm))
  |> Workflow.add_scheduler_policy({:type, Runic.Workflow.Step}, Map.from_struct(io))
```

### Matchers

Matchers determine which policy applies to which node:

```elixir
# Exact name match
{:check_inventory, %{max_retries: 3}}

# Regex on node name — matches :llm_classify, :llm_summarize, etc.
{{:name, ~r/^llm_/}, %{max_retries: 3, backoff: :exponential}}

# Type match — all Steps get this policy
{{:type, Runic.Workflow.Step}, %{timeout_ms: 10_000}}

# Type match — Steps and Rules
{{:type, [Runic.Workflow.Step, Runic.Workflow.Rule]}, %{timeout_ms: 5_000}}

# Custom predicate
{fn node -> Map.get(node, :name) in [:api_a, :api_b] end, %{max_retries: 2}}

# Catch-all default (should be last)
{:default, %{timeout_ms: 30_000}}
```

### Runtime Policy Overrides

Policies can be overridden at execution time without modifying the workflow:

```elixir
# Prepend runtime overrides (higher priority than workflow policies)
Workflow.react_until_satisfied(workflow, input,
  scheduler_policies: [
    {:check_inventory, %{max_retries: 5, timeout_ms: 30_000}}
  ]
)

# Replace workflow policies entirely
Workflow.react_until_satisfied(workflow, input,
  scheduler_policies: [{:default, %{max_retries: 0}}],
  scheduler_policies_mode: :replace
)
```

### Fallbacks

When all retries are exhausted, a fallback function provides a last-resort recovery:

```elixir
workflow =
  workflow
  |> Workflow.add_scheduler_policy(:call_llm, %{
    max_retries: 3,
    backoff: :exponential,
    timeout_ms: 30_000,
    fallback: fn _runnable, _error ->
      # Return a synthetic value — the workflow continues with this output
      {:value, %{response: "Service unavailable", fallback: true}}
    end
  })
```

Fallbacks receive `(runnable, error)` and can return:

- `{:value, term}` — synthetic output, workflow continues as if the step succeeded
- `{:retry_with, %{key: val}}` — merge overrides into `meta_context` and try once more
- `%Runnable{}` — a modified runnable to execute once (e.g., with different input)

### Deadlines

For time-bounded workflow execution, use `:deadline_ms`:

```elixir
# Entire workflow must complete within 60 seconds
Workflow.react_until_satisfied(workflow, input,
  deadline_ms: 60_000,
  scheduler_policies: [
    {:default, %{max_retries: 2, backoff: :exponential}}
  ]
)
```

The deadline is converted to an absolute monotonic timestamp and checked before each retry attempt and used to cap per-step timeouts. Steps fail with `{:deadline_exceeded, remaining_ms}` when the deadline is reached.

### Checkpointing During Execution

For long-running workflows, persist intermediate state with the `:checkpoint` callback:

```elixir
Workflow.react_until_satisfied(workflow, input,
  checkpoint: fn workflow ->
    log = Workflow.log(workflow)
    MyApp.Repo.save_workflow_log(:my_workflow, log)
  end
)
```

The checkpoint fires after each `react` cycle — after all runnables in a generation execute and their results are applied. If the process crashes mid-execution, load the last checkpoint and resume:

```elixir
{:ok, log} = MyApp.Repo.load_workflow_log(:my_workflow)
workflow = Workflow.from_log(log)

# Continue from where we left off
workflow |> Workflow.react_until_satisfied()
```

## The Runner: Managed Durable Execution

While scheduler policies and manual checkpointing work for programmatic use, the `Runic.Runner` provides a complete managed execution environment:

- **Supervision** — each workflow runs in its own `GenServer` under a `DynamicSupervisor`
- **Task isolation** — runnables dispatch to `Task.Supervisor.async_nolink` for fault isolation
- **Registry** — workflows are addressable by ID via Elixir's `Registry`
- **Persistence** — pluggable `Store` behaviour with built-in ETS and Mnesia adapters
- **Policy integration** — automatic resolution and execution through `PolicyDriver`
- **Crash recovery** — `resume/3` rebuilds from persisted logs and re-dispatches in-flight work
- **Telemetry** — lifecycle events under `[:runic, :runner, ...]` for observability

### Starting a Runner

Add the Runner to your application's supervision tree:

```elixir
defmodule MyApp.Application do
  use Application

  @impl true
  def start(_type, _args) do
    children = [
      {Runic.Runner, name: MyApp.Runner}
    ]

    Supervisor.start_link(children, strategy: :one_for_one)
  end
end
```

The Runner starts a supervision tree internally:

```
MyApp.Runner (Supervisor, :rest_for_one)
├── MyApp.Runner.Store (ETS table owner GenServer)
├── MyApp.Runner.Registry (Elixir Registry, :unique)
├── MyApp.Runner.TaskSupervisor (Task.Supervisor)
└── MyApp.Runner.WorkerSupervisor (DynamicSupervisor)
    ├── Worker<order-123>
    ├── Worker<order-456>
    └── ...
```

### Running Workflows

```elixir
require Runic
alias Runic.Workflow

# Build the workflow with policies
workflow =
  Runic.workflow(name: :order_fulfillment, steps: [
    Runic.step(&MyApp.Orders.validate/1, name: :validate),
    {Runic.step(&MyApp.Inventory.check/1, name: :check_inventory), [
      Runic.step(&MyApp.Fraud.screen/1, name: :screen_fraud),
      Runic.step(&MyApp.Shipping.estimate/1, name: :estimate_shipping)
    ]}
  ])
  |> Workflow.add_scheduler_policy(:check_inventory, %{
    max_retries: 3,
    backoff: :exponential,
    timeout_ms: 10_000,
    execution_mode: :durable
  })
  |> Workflow.add_scheduler_policy(:screen_fraud, %{
    max_retries: 2,
    timeout_ms: 15_000,
    on_failure: :skip,
    execution_mode: :durable
  })
  |> Workflow.append_scheduler_policy(:default, %{timeout_ms: 5_000})

# Start a managed workflow
{:ok, _pid} = Runic.Runner.start_workflow(
  MyApp.Runner,
  "order-#{order.id}",
  workflow,
  max_concurrency: 4,
  checkpoint_strategy: :every_cycle,
  on_complete: fn id, workflow ->
    results = Workflow.raw_productions(workflow)
    MyApp.Orders.finalize(id, results)
  end
)

# Feed input — the Worker handles the full dispatch loop
:ok = Runic.Runner.run(MyApp.Runner, "order-#{order.id}", order)

# Query results (non-blocking — returns current state)
{:ok, results} = Runic.Runner.get_results(MyApp.Runner, "order-#{order.id}")
```

### Checkpoint Strategies

The Worker supports multiple checkpointing strategies to balance durability against performance:

| Strategy | Behavior | Use Case |
|----------|----------|----------|
| `:every_cycle` | Persist after each react cycle (default) | Maximum durability, moderate overhead |
| `:on_complete` | Persist only when workflow satisfies | Fast execution, risk of losing in-progress work |
| `{:every_n, n}` | Persist every Nth completed runnable | Tunable balance between durability and throughput |
| `:manual` | Skip cycle checkpoints; explicit checkpoints and final idle/stop saves still apply | Caller-controlled intermediate checkpoints |

```elixir
# Checkpoint every 5th completed runnable
Runic.Runner.start_workflow(MyApp.Runner, :etl_pipeline, workflow,
  checkpoint_strategy: {:every_n, 5}
)

# Manual checkpointing
Runic.Runner.start_workflow(MyApp.Runner, :approval_flow, workflow,
  checkpoint_strategy: :manual
)

# Later, explicitly checkpoint
:ok = Runic.Runner.checkpoint(MyApp.Runner, :approval_flow)
```

### Persistence Failures and Completion

`checkpoint/2` returns `:ok` after the configured Store acknowledges the write.
If append, fact/payload storage, or a legacy save/checkpoint returns an error,
the call returns `{:error, {:persistence_failed, reason}}`. Pending events retain
their original values and order, and the acknowledged cursor stays unchanged.
A successful retry clears the batch and uses the cursor returned by the Store.

```elixir
case Runic.Runner.checkpoint(MyApp.Runner, :approval_flow) do
  :ok -> :saved
  {:error, {:persistence_failed, reason}} -> {:retry_later, reason}
end

{:ok, %{status: status, event_cursor: cursor, pending_events: count}} =
  Runic.Runner.persistence_status(MyApp.Runner, :approval_flow)
# status: :saved | :pending | {:error, {:persistence_failed, reason}}
```

Receipt-capable Stores restore the cursor at resume. Otherwise the Worker
starts at zero until its first append acknowledgement. Legacy snapshot Stores
do not supply a cursor. `pending_events` counts buffered stream events.
`:saved` refers to the current persisted workflow state. An active task may
still produce further results. ETS acknowledgement survives Worker restarts, but
does not provide durability across VM restarts.

Computation completion remains compatible: `on_complete` still receives
`(workflow_id, workflow)` when execution finishes, even if the final save fails.
The Worker remains idle with unsaved progress available for retry. `on_idle`
receives Worker state including `:persistence`, and workflow `:stop` telemetry
includes the same field. Neither callback nor workflow `:stop` alone claims
durable completion. Applications requiring persistence should act on an acknowledged
checkpoint or check persistence status before announcing saved progress.

`Runic.Runner.execution/3` combines this Worker persistence status with the
current process-local execution observation. Retained earlier observations
keep the status captured when they closed. Use `persistence_status/2` to check
later writes or retries. See
[Execution observation](execution-observation.md) for the exact boundary.

Observe automatic failures through an additive hook:

```elixir
hooks: [
  on_persistence_error: fn operation, reason, worker_state ->
    # Runs inside the Worker: notify a separate application coordinator.
    send(coordinator, {:persistence_error, worker_state.id, operation, reason})
  end
]
```

The operation is `:build`, `:checkpoint`, or `:save`; `reason` is
`{:persistence_failed, store_reason}`. Hook exceptions are logged. Do not
synchronously call Worker APIs from its own hooks. Store `:stop` telemetry means
the callback returned and includes `:operation` and `:result`; returned errors
are distinguishable from successful acknowledgements. Store `:exception`
telemetry covers raised exceptions and exits.

`stop/3` with its default `persist: true` returns a persistence error and keeps
the Worker alive if saving fails. Retry the stop or checkpoint after recovery.
`persist: false` explicitly discards in-memory progress and stops without saving.
Failure to append the initial build log returns a structured startup error rather
than a pattern-match crash, before any workflow work is dispatched.

### Task Ownership and Cancellation

A managed Worker owns the native work that the default Task executor starts.
Its task scope also covers Task executor overrides, timed PolicyDriver tasks,
and the work processes of parallel Flow Promises. Work-process failures remain
isolated from the Worker. Completed tasks release their tracking entries.
A separate monitor stops the Worker after abnormal scope failure, including
inline work that blocks the Worker's message loop and traps exits.
Task startup waits in the requester, so a busy Task Supervisor does not block
the scope's owner-death and cancellation handlers. A new task waits for scope
registration before starting work and monitors its requester while waiting.
Shutdown also stops an unresponsive private Task Supervisor. Shared Task
Supervisors remain owned by the Runner and are not stopped by a task scope.

Managed execution uses `owner: :background` by default. It can outlive the
process that called `start_workflow/4` or `run/4`. For request-owned work, pass
a local owner PID:

```elixir
{:ok, worker} = Runic.Runner.start_workflow(MyApp.Runner, :request, workflow,
  owner: self()
)
:ok = Runic.Runner.run(MyApp.Runner, :request, input)

# Explicit background work can outlive this caller.
{:ok, background} = Runic.Runner.start_workflow(MyApp.Runner, :import, workflow,
  owner: :background
)
```

Owner death cancels an owned Worker and its native work without saving, even
when work traps exits. Owned Workers are not restarted automatically. Resume
with a live owner to select ownership again. Background Workers retain the
existing transient restart behavior; a failed Worker attempt still releases
its old native work.

Use `cancel/2` to discard live execution without attempting persistence:

```elixir
:ok = Runic.Runner.cancel(MyApp.Runner, :request)
```

Cancellation covers the whole Worker, including all admitted inputs. `:ok`
confirms quiescence: the Worker and its native task scope have stopped, no new
work can be admitted to that Worker, and late results cannot be applied. A
replacement Worker rejects old handles. Results accepted before cancellation
remain accepted; cancellation does not reverse them.
Cancellation still stops a known Worker when its scope registration is missing.
An unavailable or failed ownership scope returns an error because native
quiescence cannot be confirmed.
If a replacement Worker is registered for the same ID during cancellation,
the call returns `{:error, :worker_replaced}` instead of reporting success.
The replacement stays alive; the caller can cancel it in a new call.
Cancellation first requests a stop without persistence and gives the Worker
250 milliseconds to finish graceful shutdown and executor cleanup. If it is
still alive, supervisor termination stops it. A blocked callback can be
interrupted, and an unresponsive Worker can stop without invoking custom
cleanup. Native shutdown confirmation still waits for the task scope to close.

`stop/3` first saves when `persist: true`. A failed save leaves the same Worker,
task scope, pending data, and live work available for recovery. A successful
stop confirms native task shutdown. Inline work must return before the Worker
can handle a stop call. Cancellation uses supervisor termination and can stop
an unresponsive inline Worker; work that traps exits may require the Worker's
supervisor shutdown period before it is killed.

Immediate `Workflow.react/3` and `react_until_satisfied/3` calls belong to their
caller. Synchronous work runs in that process. Async work and timed work use
caller-owned scopes and stop after caller death. Timed work reuses an enclosing
managed scope when available, so cancelling an outer task also covers its
native inner work. A queued child dispatch is rejected if its parent has died,
including after timeout cancellation. Native async crashes are failed activations
and cannot leave the same activation running in an endless loop.

Native tasks keep the dispatching process's group leader, Elixir `$callers`
chain, and Logger metadata. Nested timed and async work captures the current
values at each task boundary, including when it reuses a managed scope. Parallel
Flow stages restore these values after each runnable so one runnable cannot
change the next runnable's I/O route or logging context. Other process-dictionary
entries are not copied into tasks.

A managed Worker initially uses its Runner supervisor's group leader. Calling
`run/4` from another process does not change that I/O route. The `owner:` option
selects cancellation ownership; it does not select an I/O device. Shared Task
Supervisors keep their own group leaders. Group-leader membership routes I/O
and is not used to select processes for cancellation. Runtime process context
is not part of a persisted workflow and must be supplied again after resume.

Custom executors must state their own cleanup and owner-death guarantees.
Their optional cleanup callback remains contained if it raises or throws;
that containment does not confirm cancellation of external work. The native
ownership contract does not cover arbitrary detached processes, undo completed
I/O, or provide durable cancellation when no cancellation state was saved.
Resume from an older checkpoint can execute work again.

Close resources opened by a work function before it returns. For a remote
session that can survive process death, an adapter can use a separately
supervised resource owner that monitors the borrower and releases the session
after borrower death. That owner must survive cancellation of native work.
Use bounded acquisition and release requests, and report release failure
separately from the work's original error. Confirmed native shutdown does not
confirm remote resource release.

See [`examples/owned_execution.exs`](../examples/owned_execution.exs) for a small
consumer example that uses only Runic. Run it with `mix run examples/owned_execution.exs`.

**Retry and memory ownership**

Each scheduled or explicit checkpoint and final save makes one attempt per batch.
There is no background retry loop or built-in backoff.
Later cycle checkpoints can retry retained data according to the chosen strategy.
After a workflow becomes idle, retry is caller-driven. Dispatch continues after
failed automatic saves, so buffers can grow during an outage. Applications must
bound admitted work, observe errors/counts, and enforce their own memory limits
and bounded retry/backoff policy. Retained events do not survive Worker death;
application records may remain the recovery authority for unfinished batches.

**Adapter ownership:** Appends should atomically accept a complete ordered batch
or fail without accepting any events. Ambiguous remote acknowledgements require
adapter deduplication or an explicitly documented limitation; resending alone
does not guarantee exactly-once persistence or external effects. Fact and payload
writes must tolerate retries with the same key/value. Unreferenced values from
partially successful multi-callback saves are an adapter retention concern.
Existing event formats remain unchanged.

### Grouped immutable fact writes

A Store can add `save_facts(pairs, state)` alongside `save_fact/3`.
The Worker streams produced facts in event order through
`Runic.Runner.Store.FactBatch.stream/1`. Each group contains at most 64
pairs and 256 KiB summed over their external term sizes. A larger individual
pair travels alone. The stream can look ahead one pair. The original pending
events remain available for retry, so this limit applies to a callback,
not the size of a workflow.

Use `FactBatch.validate/1` before writing. It returns a map of unique IDs
or rejects conflicting duplicates and malformed or oversized groups. Also
check the stored values under writer serialization. An equal value is a
successful retry. A different value at the same ID must fail. Acknowledge
only when every pair is durable under the configured policy.

After all groups succeed the Worker saves any separate payloads and appends
the referencing events. A failed write stops that flush. Earlier groups can
remain unreferenced and a retry may submit every group again. Stores without
this callback retain per-event writes. See the
[retry model](../verification/FactBatch.lean).

### Combined publication

Set `atomic_facts: true` on start and resume to try the optional Store
callback `append_with_facts(id, full_events, intent, state)`. It accepts the
original chronological events. The adapter can use `FactBatch.extract/1`
to gather at most 64 occurrences totaling at most 256 KiB in pair sizes.
The helper returns stripped events and unique values, rejects conflicting
duplicates or returns `:separate` if no values qualify or the batch is too
large. Only return `:separate` **before** any writes. In that case the Worker
uses the existing bounded path. A Store with separate payload writes always
uses that path. This option does not require every checkpoint to be atomic.

For a combined append, check occurrence values and the receipt under a
single writer, then publish values, events, head and receipt together.
Preserve the digest of the ordinary stripped append. An identical retry
through either path returns the same cursor. Errors retain the full pending
batch and frozen intent for a later retry. Existing defaults are unchanged.

### Operation receipts and snapshot publication

Event Stores can implement `position/2` and `append_once/4` together. The Worker uses these callbacks for build and event persistence. An acknowledgement lost after commit leaves a frozen prefix and its operation ID in the live Worker. A later checkpoint retries this prefix first, then uses another ID and the acknowledged cursor for any later events. One checkpoint can therefore issue two appends. The Worker keeps the full event values until acknowledgement.

The Worker collects pending events newest first so a completion copies only
the new list cells. It restores chronological order for Store calls and
configured hooks. Per-task hooks can still spend time proportional to the
pending event count on each invocation. Use `Runner.persistence_status/2`
for counts. The raw Worker state has changed order. Drain and checkpoint
old Workers before replacing live code with this version, then resume from
the Store. The persisted format is unchanged. See the
[event order model](../verification/EventBuffer.lean).

A direct caller can preserve the same intent across process boundaries. For example, given a Store module and its initialized state:

```elixir
{:ok, position} = store.position(workflow_id, state)
intent = Runic.Runner.Store.Append.new(position, operation_id)
# Retain the original intent and events before making the call.
store.append_once(workflow_id, events, intent, state)
```

A matching retry returns the original cursor even after subsequent appends. A different intent under the same operation ID fails. An old generation fails after deletion. Reusing a payload under a new ID at the current position is valid. The Store must commit the head, events and receipt atomically. A fresh start refuses a nonempty stream. Use `resume/3` to continue it. After Worker death, recover committed history before dispatching more work. The Worker does not durably record unsent intents or deduplicate external commands, model calls or tool effects.

For adapters also implementing cursor reads, snapshot save/load and guarded `publish_snapshot/4`, pass `snapshot_strategy: {:after_events, 500}` on both start and resume. The threshold counts acknowledged non-build events during this Worker lifetime. The default is `:never`. Once the pending buffer is clear, the Worker publishes a tagged snapshot at the acknowledged position. The adapter rejects a stale generation or cursor. A returned snapshot error leaves the event commit valid. History remains available for replay. Supply runtime-only context again when resuming.

When a caller needs a small observation, `Runic.Runner.project/3` executes a short trusted function inside the Worker. Return a scalar or a small projection to avoid copying the graph. This runs on the dispatch path. Keep I/O and expensive computation outside the callback.

For observations tied to a durable position, use `Runic.Runner.project_saved/3` or pass a timeout to `project_saved/4`. The same idle and persistence checks used by the outbox run before the trusted function. On success the result is `{:ok, %{generation: generation, cursor: cursor}, projection}`. The position can change after the call. Supply it as a precondition to conditional writes. A projection does not acquire a lease or checkpoint pending work. This requires a receipt-capable Store and automatic dispatch.

### External commands across Worker death

Use `Runic.Runner.Command` when a retried step must distinguish an unstarted request, an action with an unknown outcome and a completed result. Provide a dedicated receipt-capable Store initialized against its own database, starting at generation and cursor zero. Persist or derive the command key before admission. A deterministic tuple encoding preserves boundaries between caller-supplied fields.

```elixir
alias Runic.Runner.Command

{:ok, state} = store.init_store(database: MyApp.CommandDB)
journal = {store, state}
key = :erlang.term_to_binary({tenant, workflow_id, generation, activation_id, tool_call_id}, [:deterministic])

with :ok <- Command.admit(journal, key, request) do
  Command.execute(journal, key, fn stored_request, attempt ->
    MyApp.Tools.invoke(stored_request, idempotency_key: Base.url_encode64(attempt))
  end)
end
```

A successful admission commits the request. One contender may dispatch after its pending record commits. A repeated execution returns the stored result or reports an outstanding attempt. If a concurrent append loses the race, read `Command.status/2` to reconcile. A callback returning `{:error, reason}` leaves the attempt pending. Encode definitive terminal failures as `{:ok, value}` with a suitable domain value. Keep secrets outside persisted requests and use references for large artifacts.

After a timeout or process death read the durable status. For `{:ok, {:pending, attempt}}`, consult an independent provider receipt or operator evidence before using `Command.resolve(journal, key, attempt, verified_result)`. A crash after claiming and before sending is ambiguous too. This deliberately sacrifices progress when evidence is missing. Never infer that a missing reply means the effect did not run. Do not reuse keys, delete command history while delivery is possible, or rely on this API to discover pending work. This contract governs an individual action. A workflow checkpoint, command and remote effect are separate transactions.

### Crash Recovery with `resume/3`

When a Worker crashes (or the VM restarts), the Runner can resume from persisted state:

```elixir
# The original Worker crashed or the VM restarted...

# Resume loads the log from the store, rebuilds the workflow, and starts a new Worker
{:ok, _pid} = Runic.Runner.resume(MyApp.Runner, "order-123")

# If the workflow had durable-mode policies, pending_runnables are re-dispatched automatically
```

Full resume resolves fact references from both the decoded snapshot and its tail, including an empty tail. A missing or invalid required value returns `{:error, :unresolved_fact}` before Worker startup. Retain every referenced payload for the lifetime of the snapshot and its replay history. A snapshot containing references requires a compatible fact Store even when the cursor is already at the head.

`Runic.Workflow.FactResolver.resolve_all(workflow, store)` is the full recovery path. It accepts the scoped Store tuple and returns `{:ok, hydrated}` or `{:error, :unresolved_fact}`. It visits the original graph with an iterator and loads each referenced occurrence separately. Callers remain responsible for selecting a consistent snapshot, tail and generation. For a subset, use `Rehydration.resolve_hot/3` or resolve individual references on demand.

A single full traversal remembers up to 256 verified facts already in its output graph. Two occurrences can share a verified payload only if their complete typed payload identities and loaded values match exactly. Eligible values are atoms, integers, binaries, nonzero floats and lists or plain maps recursively containing only eligible keys and values. Custom projections, tuples and floating-point zeros take the original verification path. Distinct occurrences always retain their own IDs, ancestry, content digests and metadata. Each call starts empty. This optimization changes neither fact retention requirements nor lazy or hybrid recovery.

Consider `share_vertex_ids: true` on resume for large workflows. It rebuilds adjacency and edge indexes inside the resumed Worker to reuse equivalent vertex ID terms after a process copy. This costs one extra traversal and temporary allocations. It leaves payloads and historical facts intact. The option defaults to false.

For streaming Stores the Runner loads a compatible tagged snapshot and reads its exclusive tail when supported. Otherwise it replays the event stream. A missing stream can fall back to the legacy saved log. Receipt-capable Stores report the position before replay and again when starting the Worker. A changed position rejects the resume. A successful resume restores the acknowledged cursor and generation. Pending work then follows the selected dispatch mode.

This is why `execution_mode: :durable` matters: without it, the lifecycle events that track dispatched-vs-completed work aren't captured, and in-flight recovery isn't possible.

### Store Adapters

The Runner's persistence is abstracted behind the `Runic.Runner.Store` behaviour:

```elixir
defmodule Runic.Runner.Store do
  @callback init_store(opts :: keyword()) :: {:ok, state()} | {:error, term()}
  @callback save(workflow_id(), log(), state()) :: :ok | {:error, term()}
  @callback load(workflow_id(), state()) :: {:ok, log()} | {:error, :not_found | term()}
  @callback checkpoint(workflow_id(), log(), state()) :: :ok | {:error, term()}
  @callback delete(workflow_id(), state()) :: :ok | {:error, term()}
  @callback list(state()) :: {:ok, [workflow_id()]} | {:error, term()}
  @callback exists?(workflow_id(), state()) :: boolean()
end
```

`checkpoint/3`, `delete/2`, `list/1`, and `exists?/2` are optional callbacks.

#### Adapter contract tests

The Hex package includes `test/support/durable_store_contract.ex` and
`test/support/group_commit_contract.ex`. An adapter test can load either
source from its Runic dependency. The first covers receipt-aware Stores
with a supervised database owner. The second covers single-owner group
commit. They introduce no runtime dependency on ExUnit.

```elixir
Code.require_file("test/support/durable_store_contract.ex", Mix.Project.deps_paths()[:runic])
```

#### ETS Adapter (Default)

`Runic.Runner.Store.ETS` stores workflow logs in a public ETS table owned by a GenServer. Logs survive Worker restarts within the same VM but are lost on VM restart. Zero configuration needed:

```elixir
# ETS is the default — just start the Runner
{:ok, _} = Runic.Runner.start_link(name: MyApp.Runner)
```

If you configure ETS explicitly, supervise it before the Runner:

```elixir
children = [
  {Runic.Runner.Store.ETS, runner_name: MyApp.Runner},
  {Runic.Runner, name: MyApp.Runner, store: Runic.Runner.Store.ETS}
]
```

#### Mnesia Adapter

`Runic.Runner.Store.Mnesia` uses OTP's built-in Mnesia database for disk persistence and optional distributed storage:

```elixir
children = [
  {Runic.Runner.Store.Mnesia, runner_name: MyApp.Runner, disc_copies: true},
  {Runic.Runner,
   name: MyApp.Runner,
   store: Runic.Runner.Store.Mnesia,
   store_opts: [disc_copies: true]}
]
```

Mnesia tables persist across VM restarts. For distributed clusters, pass `:nodes`:

```elixir
store_opts: [disc_copies: true, nodes: [:"app@node1", :"app@node2"]]
```

#### Writing a Custom Adapter

Implement the `Runic.Runner.Store` behaviour. The Runner only auto-starts its implicit default ETS store. If you configure any store explicitly, the Runner assumes its lifecycle is managed elsewhere. That means adapters that own runtime resources themselves should provide `start_link/1` and `child_spec/1` so you can add them to your supervision tree, while adapters backed by an externally supervised service such as an Ecto repo can remain callback-only.

```elixir
defmodule MyApp.PostgresStore do
  @behaviour Runic.Runner.Store

  @impl true
  def init_store(opts) do
    repo = Keyword.fetch!(opts, :repo)
    {:ok, %{repo: repo}}
  end

  @impl true
  def save(workflow_id, log, %{repo: repo}) do
    serialized = :erlang.term_to_binary(log)
    repo.insert_or_update!(
      %MyApp.WorkflowLog{id: workflow_id, data: serialized}
    )
    :ok
  end

  @impl true
  def load(workflow_id, %{repo: repo}) do
    case repo.get(MyApp.WorkflowLog, workflow_id) do
      nil -> {:error, :not_found}
      record -> {:ok, :erlang.binary_to_term(record.data)}
    end
  end
end
```

If the adapter should be supervised in your application tree, add lifecycle callbacks:

```elixir
defmodule MyApp.PostgresStore do
  @behaviour Runic.Runner.Store

  # ...init_store/1, save/3, load/2...

  # start_link/1 and child_spec/1 for the Runner's supervision tree
  def start_link(opts), do: Agent.start_link(fn -> opts end, name: __MODULE__)
  def child_spec(opts), do: %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}}
end
```

Then start the adapter before the Runner:

```elixir
children = [
  {MyApp.PostgresStore, runner_name: MyApp.Runner, repo: MyApp.Repo},
  {Runic.Runner,
   name: MyApp.Runner,
   store: MyApp.PostgresStore,
   store_opts: [repo: MyApp.Repo]}
]
```

### Telemetry

The Runner emits telemetry events at key lifecycle points:

| Event | When |
|-------|------|
| `[:runic, :runner, :workflow, :start]` | Workflow Worker initialized |
| `[:runic, :runner, :workflow, :stop]` | Computation finished; includes `:persistence` outcome |
| `[:runic, :runner, :runnable, :start]` | Runnable dispatched to a task |
| `[:runic, :runner, :runnable, :stop]` | Runnable completed (includes `duration` measurement) |
| `[:runic, :runner, :runnable, :exception]` | Runnable failed permanently |
| `[:runic, :runner, :store, :start]` | Store operation started |
| `[:runic, :runner, :store, :stop]` | Store callback returned; includes `:operation` and `:result` |
| `[:runic, :runner, :store, :exception]` | Store callback raised or exited |

```elixir
# Attach a handler for monitoring
:telemetry.attach_many(
  "workflow-logger",
  Runic.Runner.Telemetry.event_names(),
  fn event, measurements, metadata, _config ->
    IO.inspect({event, measurements, metadata}, label: "telemetry")
  end,
  nil
)
```

## Putting It All Together: A Durable LLM Pipeline

Here's a complete example combining policies, durable execution, the Runner, and crash recovery for an LLM-powered document processing pipeline:

```elixir
defmodule MyApp.DocumentPipeline do
  require Runic
  alias Runic.Workflow

  def build_workflow do
    extract = Runic.step(
      fn doc -> MyApp.LLM.extract_entities(doc) end,
      name: :extract_entities
    )

    classify = Runic.step(
      fn doc -> MyApp.LLM.classify(doc) end,
      name: :classify_document
    )

    summarize = Runic.step(
      fn doc -> MyApp.LLM.summarize(doc) end,
      name: :summarize
    )

    store_results = Runic.step(
      fn entities, classification, summary ->
        MyApp.Documents.store(%{
          entities: entities,
          classification: classification,
          summary: summary
        })
      end,
      name: :store_results
    )

    Runic.workflow(name: :doc_pipeline)
    |> Workflow.add(extract)
    |> Workflow.add(classify)
    |> Workflow.add(summarize)
    |> Workflow.add(store_results, to: [:extract_entities, :classify_document, :summarize])
    # LLM calls: retry with exponential backoff, durable for crash recovery
    |> Workflow.add_scheduler_policy({:name, ~r/^(extract|classify|summarize)/}, %{
      max_retries: 3,
      backoff: :exponential,
      base_delay_ms: 2_000,
      max_delay_ms: 30_000,
      timeout_ms: 60_000,
      execution_mode: :durable,
      fallback: fn _runnable, error ->
        {:value, %{error: inspect(error), fallback: true}}
      end
    })
    # Database write: fast fail
    |> Workflow.append_scheduler_policy(:store_results, %{
      max_retries: 1,
      timeout_ms: 5_000
    })
  end

  def process_document(runner, doc_id, document) do
    workflow = build_workflow()

    {:ok, _pid} = Runic.Runner.start_workflow(
      runner,
      "doc-#{doc_id}",
      workflow,
      max_concurrency: 3,
      checkpoint_strategy: :every_cycle,
      on_complete: {MyApp.Notifications, :document_processed, []}
    )

    Runic.Runner.run(runner, "doc-#{doc_id}", document)
  end

  def retry_failed(runner, doc_id) do
    # Resume from the last checkpoint — in-flight LLM calls are re-dispatched
    Runic.Runner.resume(runner, "doc-#{doc_id}")
  end
end
```

The three LLM steps (`extract_entities`, `classify_document`, `summarize`) run concurrently with fault isolation. If the process crashes mid-execution:

1. The ETS store (or Mnesia) has the last checkpointed log
2. `resume/3` rebuilds the workflow from the log
3. `pending_runnables/1` identifies any LLM calls that were dispatched but never completed
4. The Worker re-dispatches them with the same policies

The `fallback` ensures that even if an LLM call permanently fails after all retries, the pipeline continues with a fallback value rather than blocking the entire workflow.

## What's Next

This guide covered the full spectrum of durable execution in Runic. For reference:

- `Runic.Workflow.SchedulerPolicy` — policy struct, matchers, presets, and resolution
- `Runic.Workflow.PolicyDriver` — the execution driver handling retries, timeouts, and fallbacks
- `Runic.Runner` — the supervised execution infrastructure
- `Runic.Runner.Store` — the persistence behaviour and built-in adapters
- `Runic.Runner.Telemetry` — telemetry event catalog

### Connecting external actions to durable workflow state

Use `Runic.Runner.Outbox` for workflows that emit immutable requests and keep
them pending until they consume a result. A saved workflow is the source of
pending work. No cross-database transaction is needed to discover an action
after a Worker dies between the workflow save and journal admission.

```elixir
alias Runic.Runner.{Command, Outbox}

opts = [
  scope: workspace_id,
  project: &MyWorkflow.pending_pairs/1,
  dispatch: &MyTool.invoke/2,
  ack: fn results -> {:external_results, results} end
]

# Run this from an authorized process outside the Worker.
Outbox.drain(runner, workflow_id, journal, opts)
```

The pure projection returns an ordered list of unique `{binary_id, request}`
pairs. Run it against the complete durable workflow state. Keep IDs stable
and unique across all turns in the same generation. The command key includes
scope, workflow ID, generation and effect ID. The dispatcher receives the
stored request and a fresh attempt token, and uses the Command return contract.
The acknowledgement builder consumes ordered `{id, terminal_result}` pairs.
The workflow must deterministically record the results and remove only the
corresponding pending entries. Keep the same projection for the final check.
Successful drain returns delivery maps with `id`, `key`, `request` and `result`.

A drain reads an idle, saved automatic Worker on a receipt-capable Store.
The same Worker admits the acknowledgement only at the original generation
and cursor. Success requires a saved higher cursor with the IDs absent.
Concurrent input may cause a busy or changed-head error. A partial batch
can leave earlier commands complete. Retry the entire drain on the recovered
workflow. Completed actions return their receipts. A failed workflow save
requires checkpoint retry or recovery before another drain.

Use `Outbox.pending(runner, workflow_id, opts)` to discover keys on a known
workflow. For a pending command inspect `Command.status(journal, key)` and
settle only with verified evidence and the original token. A caller timeout
does not cancel a Worker call or a provider request. Suppress competing
dispatch paths. Keep one owner per workflow, serialize deletion against
draining and retain the separate journal through the redelivery window.
The application owns the workflow inventory, recovery scheduling, tenant
authorization and reconciliation. These primitives do not fence a remote
provider against stale owners or impose a timeout on the dispatcher.
