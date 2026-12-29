defmodule Runic.Runner do
  @moduledoc """
  Built-in workflow execution infrastructure.

  Provides supervision, persistence, registry, and lifecycle management
  for running workflows as managed processes.

  ## Starting a Runner

      {:ok, _pid} = Runic.Runner.start_link(name: MyApp.Runner)

  ## Store Ownership

  If no `:store` is configured, the Runner starts its built-in ETS store as
  part of the supervision tree. This preserves the zero-configuration,
  in-memory execution path.

  If `:store` is configured explicitly, the Runner assumes that store's
  supervision and lifecycle are managed elsewhere. This applies to custom
  adapters and to built-in stores when you want to own their startup in your
  application's supervision tree.

  For adapters backed by an externally supervised dependency such as an Ecto
  repo:

      {:ok, _pid} =
        Runic.Runner.start_link(
          name: MyApp.Runner,
          store: MyApp.SQLiteStore,
          store_opts: [repo: MyApp.Repo]
        )

  To use the built-in ETS store explicitly, start it before the Runner:

      children = [
        {Runic.Runner.Store.ETS, runner_name: MyApp.Runner},
        {Runic.Runner, name: MyApp.Runner, store: Runic.Runner.Store.ETS}
      ]

  ## Running Workflows

      {:ok, pid} = Runic.Runner.start_workflow(MyApp.Runner, :my_workflow, workflow)
      :ok = Runic.Runner.run(MyApp.Runner, :my_workflow, input)
      {:ok, results} = Runic.Runner.get_results(MyApp.Runner, :my_workflow)

      # Structured results using output port contracts
      {:ok, %{total: value}} = Runic.Runner.get_results(MyApp.Runner, :my_workflow, [])

      # Select specific components
      {:ok, %{price: p}} = Runic.Runner.get_results(MyApp.Runner, :id, components: [:price])
  """

  use Supervisor

  alias Runic.Workflow

  @snapshot_tag :runic_workflow_snapshot
  @snapshot_version 1
  @cancel_grace_timeout 250
  @execution_poll_interval 10

  # --- Public API ---

  def start_link(opts) do
    name = Keyword.fetch!(opts, :name)
    Supervisor.start_link(__MODULE__, opts, name: name)
  end

  @impl Supervisor
  def init(opts) do
    name = Keyword.fetch!(opts, :name)

    store_module = Keyword.get(opts, :store, Runic.Runner.Store.ETS)
    store_opts = Keyword.get(opts, :store_opts, []) |> Keyword.put(:runner_name, name)
    explicit_store? = Keyword.has_key?(opts, :store)

    task_supervisor_opts = Keyword.get(opts, :task_supervisor, [])

    children =
      build_store_children(store_module, store_opts, explicit_store?) ++
        [
          {Registry,
           keys: :unique,
           name: Module.concat(name, Registry),
           meta: [
             partitioned_task_supervisor: match?({:partition, _}, task_supervisor_opts),
             store_config: {store_module, store_opts}
           ]},
          build_task_supervisor_child(name, task_supervisor_opts),
          {DynamicSupervisor, name: Module.concat(name, WorkerSupervisor), strategy: :one_for_one}
        ]

    Supervisor.init(children, strategy: :rest_for_one)
  end

  defp build_store_children(_store_module, _store_opts, true), do: []
  defp build_store_children(store_module, store_opts, false), do: [{store_module, store_opts}]

  defp build_task_supervisor_child(name, opts) when is_list(opts) do
    {Task.Supervisor, Keyword.put(opts, :name, Module.concat(name, TaskSupervisor))}
  end

  defp build_task_supervisor_child(name, {:partition, n}) do
    {PartitionSupervisor,
     child_spec: Task.Supervisor, name: Module.concat(name, TaskSupervisor), partitions: n}
  end

  # --- Workflow Lifecycle ---

  @doc """
  Starts a new workflow under this runner.

  ## Options

  - `:dispatch_mode` - Controls when ready work is dispatched. Use
    `:automatic` (default) for normal execution or `:manual` to dispatch one
    scheduler unit at a time with `step/2`.
  - `:prepare_one` - In manual mode, prepare only the next ready activation.
    Order is unspecified. A Join records the arrival without a speculative
    join context. The coordinator checks completion after each arrival.
    Defaults to false.
  - `:atomic_facts` - Try combined publication for a bounded receipt batch
    on supporting Stores. Larger batches keep the normal fact-first path.
    Defaults to false. Set again on resume.
  - `:prepare_slots` - In automatic mode with the default scheduler, prepare
    ready activations only up to available concurrency. Skip in-flight
    occurrences and finalize Joins on the coordinator as with `:prepare_one`.
    Defaults to false. Use for wide frontiers with asynchronous execution.
    Supports unspecified order or `{:by_input, fun}`. Transforms and custom
    schedulers keep the full frontier. The limit applies to preparation only.
    Fan-out, retained facts and task memory have their own costs.
  - `:runnable_order` - Unspecified by default. `:stable` orders by activation
    identity within the lowest ready or active causal depth. A unary function
    sorts that depth by a full Runnable. Both use eager preparation.
    `{:by_input, fun}` calls `fun.(node, input_fact)` at that depth and uses
    activation identity for ties. Use a pure key. With `:prepare_slots`, the
    Worker can queue references for Steps, SingleOutput nodes, input bindings
    and Joins. Unresolved inputs, graph hooks and unsupported activations
    use eager ordering. The queue costs linear space in the sibling count.
    Supply runtime options again on resume.
  - `:owner` - `:background` (default) lets the workflow outlive its caller.
    A local PID selects owned execution: owner death cancels the Worker and
    its native work without persistence. Owned Workers are not restarted
    automatically. Supply the owner again when resuming.

  Returns `{:ok, pid}` or `{:error, {:already_started, pid}}`.
  Initial event-stream persistence failures return
  `{:error, {:persistence_failed, reason}}` without starting a Worker.
  """
  def start_workflow(runner, workflow_id, workflow, opts \\ []) do
    worker_spec =
      {Runic.Runner.Worker,
       Keyword.merge(opts,
         runner: runner,
         workflow_id: workflow_id,
         workflow: workflow
       )}

    DynamicSupervisor.start_child(
      Module.concat(runner, WorkerSupervisor),
      worker_spec
    )
  end

  @doc """
  Feeds input to a running workflow.

  ## Options

  - `:run_context` - A map of external values keyed by component name, made available
    to components that use `context/1` expressions. Supports a `:_global` key for
    values available to all components.
  """
  def run(runner, workflow_id, input, opts \\ []) do
    case lookup(runner, workflow_id) do
      nil -> {:error, :not_found}
      pid -> GenServer.cast(pid, {:run, input, opts})
    end
  end

  @doc """
  Starts one observable execution scope with one input occurrence.

  Returns `{:ok, execution_id}` after the input is admitted to the Worker. The
  call does not wait for computation or persistence. Use `execution/3` to
  observe progress or `await_execution/4` to wait for scope quiescence.
  Input and execution-ID validation run before the reply. Inline work, Store
  writes, and completion callbacks run after the reply and can delay later
  Worker queries.

  Supply an `%Runic.Identity{domain: :execution}` in `:execution_id` when a
  caller owns the correlation identity. Equal repeated inputs receive
  different generated execution and input occurrence identities. Dispatch
  order stays under the Worker's `:runnable_order` configuration.

  Only one observed scope can make progress in a Worker at a time. The call
  returns `{:error, :busy}` while the current observed scope is active or ready.
  It returns `{:error, :admission_stopped}` until the caller makes an explicit
  recovery decision with the existing admission API.
  """
  @spec start_execution(Supervisor.supervisor(), term(), term(), keyword()) ::
          {:ok, Runic.Identity.t()} | {:error, term()}
  def start_execution(runner, workflow_id, input, opts \\ []) do
    case lookup(runner, workflow_id) do
      nil ->
        {:error, :not_found}

      pid ->
        GenServer.call(pid, {:start_execution, input, opts})
    end
  end

  @doc """
  Returns the current observation for an execution scope.

  Active and ready units are scoped to the execution input ancestry. Outcomes
  preserve actual Worker acceptance order. The current scope reports live
  Worker-wide Store acknowledgement, which can remain pending after computation
  is quiescent. A retained observation keeps the persistence snapshot captured
  when another scope or admission starts. Use `persistence_status/2` for current
  acknowledgement after later work or recovery.
  """
  @spec execution(Supervisor.supervisor(), term(), Runic.Identity.t()) ::
          {:ok, Runic.Workflow.Execution.t()} | {:error, :not_found}
  def execution(runner, workflow_id, execution_id) do
    case lookup(runner, workflow_id) do
      nil -> {:error, :not_found}
      pid -> GenServer.call(pid, {:execution, execution_id})
    end
  end

  @doc """
  Removes a quiescent process-local execution observation from a Worker.

  This does not change the workflow, event stream, or Store. It returns
  `{:error, :busy}` while the execution can still make progress.
  """
  @spec forget_execution(Supervisor.supervisor(), term(), Runic.Identity.t()) ::
          :ok | {:error, :not_found | :busy}
  def forget_execution(runner, workflow_id, execution_id) do
    case lookup(runner, workflow_id) do
      nil -> {:error, :not_found}
      pid -> GenServer.call(pid, {:forget_execution, execution_id})
    end
  end

  @doc """
  Waits until an execution scope is quiescent.

  Returns `{:ok, execution}` when no admitted work remains and the scope either
  has no ready work or has stopped admission. Ready work remains visible on a
  stopped execution. Returns `{:error, :timeout}` when the deadline expires.

  This wait observes computation state. A quiescent execution can still report
  pending or failed persistence. `timeout` is in milliseconds or `:infinity`.
  A zero timeout makes one snapshot query with a 10-millisecond allowance and
  does not poll. Worker disappearance returns `{:error, :not_found}`.
  """
  @spec await_execution(Supervisor.supervisor(), term(), Runic.Identity.t(), timeout()) ::
          {:ok, Runic.Workflow.Execution.t()} | {:error, :not_found | :timeout}
  def await_execution(runner, workflow_id, execution_id, timeout \\ 5_000)

  def await_execution(runner, workflow_id, execution_id, 0) do
    case await_execution_snapshot(runner, workflow_id, execution_id, @execution_poll_interval) do
      {:ok, %{quiescent?: false}} -> {:error, :timeout}
      result -> result
    end
  end

  def await_execution(runner, workflow_id, execution_id, timeout)
      when timeout == :infinity or (is_integer(timeout) and timeout > 0) do
    deadline =
      if timeout == :infinity,
        do: :infinity,
        else: System.monotonic_time(:millisecond) + timeout

    do_await_execution(runner, workflow_id, execution_id, deadline)
  end

  def await_execution(_runner, _workflow_id, _execution_id, timeout) do
    raise ArgumentError,
          "timeout must be a non-negative integer or :infinity, got: #{inspect(timeout)}"
  end

  defp do_await_execution(runner, workflow_id, execution_id, deadline) do
    timeout = remaining_execution_timeout(deadline)

    case await_execution_snapshot(runner, workflow_id, execution_id, timeout) do
      {:ok, %{quiescent?: true} = execution} ->
        {:ok, execution}

      {:ok, _execution} ->
        case remaining_wait(deadline) do
          0 ->
            {:error, :timeout}

          wait ->
            receive do
            after
              wait -> do_await_execution(runner, workflow_id, execution_id, deadline)
            end
        end

      error ->
        error
    end
  end

  defp await_execution_snapshot(runner, workflow_id, execution_id, timeout) do
    case lookup(runner, workflow_id) do
      nil ->
        {:error, :not_found}

      pid ->
        try do
          GenServer.call(pid, {:execution, execution_id}, timeout)
        catch
          :exit, {:timeout, {GenServer, :call, _}} ->
            {:error, :timeout}

          :exit, {_reason, {GenServer, :call, _}} = reason ->
            if Process.alive?(pid),
              do: :erlang.raise(:exit, reason, __STACKTRACE__),
              else: {:error, :not_found}
        end
    end
  end

  defp remaining_execution_timeout(:infinity), do: :infinity

  defp remaining_execution_timeout(deadline),
    do: max(deadline - System.monotonic_time(:millisecond), 0)

  defp remaining_wait(:infinity), do: @execution_poll_interval

  defp remaining_wait(deadline) do
    min(remaining_execution_timeout(deadline), @execution_poll_interval)
  end

  @doc """
  Dispatches one ready scheduler unit from a manually dispatched workflow.

  The call returns after the unit is dispatched. It returns `{:error, :busy}`
  while prior work is active and `{:error, :not_runnable}` when the workflow
  has no ready work.

  After a final node failure or outer executor loss, returns
  `{:error, :admission_stopped}`. Inspect `admission_status/2` before using
  `continue/2` to open a new automatic admission scope.

  `:ok` acknowledges admission, not completion or persistence. An inline unit
  may finish during the call. A Promise is one unit and may contain several
  components. Manual mode is Worker-local configuration, not a durable pause
  or human-approval record; pass `dispatch_mode: :manual` again when resuming.
  """
  def step(runner, workflow_id) do
    case lookup(runner, workflow_id) do
      nil -> {:error, :not_found}
      pid -> GenServer.call(pid, :step)
    end
  end

  @doc """
  Changes a manually dispatched workflow to automatic dispatch, or opens a new
  admission scope after a failure.

  Ready work is dispatched immediately. The workflow stays in automatic mode
  for the rest of the Worker process.

  Reopening a stopped scope returns `{:error, :busy}` while prior units drain.
  Continuing an open scope retains its current active units. Reopening clears
  admission causes, but does not clear a persistence error or pending events.

  An uncertain unit remains ready. By calling `continue/2`, the caller accepts
  that its external effects can run again. `stop/3` followed by `resume/3` also
  starts a new scope; admission causes are not part of the persisted graph.
  """
  def continue(runner, workflow_id) do
    case lookup(runner, workflow_id) do
      nil -> {:error, :not_found}
      pid -> GenServer.call(pid, :continue)
    end
  end

  @doc """
  Returns the current Worker's admission state.

  The result is `{:ok, %{status: :open | :stopped, active_units: count, causes: causes}}`.
  Each cause has `kind` (`:failed` or `:uncertain`), `unit` (`{:runnable, id}` or
  `{:promise, id}`), and `reason`. A failed cause is a returned node failure.
  An uncertain cause means the outer executor ended without a result. It does
  not prove whether work ran or produced external effects.

  A stopped scope accepts results from active units but admits no new units.
  `run/4` can add input while stopped. `continue/2` opens a new scope after all
  active units drain. Causes are local to the Worker and are not replayed from
  graph history. This state does not report persistence acknowledgement; use
  `persistence_status/2` for that boundary.

  Do not call this synchronously from a Worker callback or hook. Have the hook
  notify an observer process, which can query after the callback returns.
  """
  def admission_status(runner, workflow_id) do
    case lookup(runner, workflow_id) do
      nil -> {:error, :not_found}
      pid -> GenServer.call(pid, :admission_status)
    end
  end

  @doc """
  Returns the raw productions from a running workflow.

  For structured results using port contracts, use `get_results/3`.
  """
  def get_results(runner, workflow_id) do
    case lookup(runner, workflow_id) do
      nil -> {:error, :not_found}
      pid -> GenServer.call(pid, :get_results)
    end
  end

  @doc """
  Returns structured results from a running workflow.

  ## Options

    - `:components` — list of component names to extract. When `nil` (default),
      uses the workflow's output port contract.
    - `:facts` — when `true`, returns `%Fact{}` structs. Default `false`.
    - `:all` — when `true`, returns all produced values as lists. Default `false`.

  ## Examples

      # Use output port contract
      {:ok, %{total: 42.50}} = Runner.get_results(runner, :order_pipeline, [])

      # Explicit component selection
      {:ok, %{price: 42.50}} = Runner.get_results(runner, :order_pipeline, components: [:price])

      # All values as facts
      {:ok, %{total: [%Fact{}, ...]}} = Runner.get_results(runner, :id, facts: true, all: true)
  """
  def get_results(runner, workflow_id, opts) when is_list(opts) do
    case lookup(runner, workflow_id) do
      nil -> {:error, :not_found}
      pid -> GenServer.call(pid, {:get_results, opts})
    end
  end

  @doc """
  Compute a small result inside the Worker, avoiding a copy of the workflow
  in the calling process. Only use trusted, short, pure functions. They run
  synchronously on the Worker and must never call it or perform I/O.
  A timeout stops waiting for a reply and does not cancel the projection.
  """
  @spec project(Supervisor.supervisor(), term(), (Workflow.t() -> result), timeout()) ::
          {:ok, result} | {:error, :not_found | :projection_failed}
        when result: term()
  def project(runner, workflow_id, projection, timeout \\ 5_000)
      when is_function(projection, 1) do
    case lookup(runner, workflow_id) do
      nil -> {:error, :not_found}
      pid -> GenServer.call(pid, {:project, projection}, timeout)
    end
  end

  @doc """
  Like `project/4`, returning the saved Store position alongside the result.
  Uses the same idle, fully persisted Worker check as the outbox. Requires a
  receipt-capable Store. The position is an observation, not a lock. Use it
  as a precondition on any subsequent write.
  """
  @spec project_saved(Supervisor.supervisor(), term(), (Workflow.t() -> result), timeout()) ::
          {:ok, Runic.Runner.Store.Append.position(), result} | {:error, term()}
        when result: term()
  def project_saved(runner, workflow_id, projection, timeout \\ 5_000)
      when is_function(projection, 1) do
    case lookup(runner, workflow_id) do
      nil -> {:error, :not_found}
      pid -> GenServer.call(pid, {:project_saved, projection}, timeout)
    end
  end

  @doc """
  Returns the full workflow struct from a running workflow.
  """
  def get_workflow(runner, workflow_id) do
    case lookup(runner, workflow_id) do
      nil -> {:error, :not_found}
      pid -> GenServer.call(pid, :get_workflow)
    end
  end

  @doc """
  Stops a running workflow.

  Options:
    - `persist: true` (default) — saves final state to the store before stopping
    - `persist: false` — stops without saving

  If persistence fails, returns `{:error, {:persistence_failed, reason}}` and
  leaves the Worker alive with its pending data for retry. `persist: false`
  explicitly discards the Worker's in-memory progress and stops without saving.
  A successful stop waits for default-executor native work to stop. Inline
  work must return before this call can be handled; use `cancel/2` to interrupt
  an unresponsive Worker.
  """
  def stop(runner, workflow_id, opts \\ []) do
    case lookup(runner, workflow_id) do
      nil -> {:error, :not_found}
      pid -> GenServer.call(pid, {:stop, opts})
    end
  end

  @doc """
  Cancels a Worker without saving, and waits for its native work to stop.

  Cancellation removes the Worker from its supervisor, including an inline
  Worker that cannot handle calls. `:ok` confirms that the Worker and its task
  scope have stopped. It does not acknowledge persistence or undo completed
  external effects. Custom executors retain their own cleanup contract.
  Cancellation first gives the Worker 250 milliseconds to stop without saving
  and run executor cleanup. It then uses supervisor termination if the Worker
  is still alive. Forced termination can interrupt or bypass custom cleanup.
  If the scope registration is unavailable, the Worker is still stopped, but
  cancellation returns an error because native quiescence cannot be confirmed.
  If another Worker is registered for the same ID before confirmation,
  returns `{:error, :worker_replaced}`. The replacement is left alive so the
  caller can decide whether to cancel it in a new call.

  Cancelling a Worker cancels all of its inputs. A concurrent result already
  accepted by the Worker remains accepted; later results cannot be applied by
  the cancelled Worker. A new or resumed Worker rejects the old handles.
  """
  def cancel(runner, workflow_id) do
    case lookup(runner, workflow_id) do
      nil ->
        {:error, :not_found}

      worker ->
        scope =
          case Registry.lookup(Module.concat(runner, Registry), {Runic.TaskScope, worker}) do
            [{pid, _}] -> {pid, Process.monitor(pid)}
            [] -> nil
          end

        cancel_gracefully(worker)

        case DynamicSupervisor.terminate_child(Module.concat(runner, WorkerSupervisor), worker) do
          result when result in [:ok, {:error, :not_found}] ->
            confirm_cancel(runner, workflow_id, scope)

          error ->
            if scope, do: Process.demonitor(elem(scope, 1), [:flush])
            error
        end
    end
  end

  defp cancel_gracefully(worker) do
    # A responsive Worker closes native work, then runs all executor cleanup callbacks.
    GenServer.call(worker, {:stop, [persist: false]}, @cancel_grace_timeout)
  catch
    :exit, _reason -> :ok
  end

  defp confirm_cancel(_runner, _workflow_id, nil),
    do: {:error, :ownership_scope_unavailable}

  defp confirm_cancel(runner, workflow_id, {scope, ref}) do
    case Runic.TaskScope.await_closed(ref, scope) do
      :ok ->
        case lookup(runner, workflow_id) do
          nil -> :ok
          _replacement -> {:error, :worker_replaced}
        end

      error ->
        error
    end
  end

  @doc """
  Triggers an explicit checkpoint for a running workflow.

  Persists the current workflow state to the store regardless of
  the configured checkpoint strategy. Useful with `checkpoint_strategy: :manual`.

  Returns `:ok` only after the Store acknowledges persistence, or
  `{:error, {:persistence_failed, reason}}` with pending data retained for retry.
  Store acknowledgement has the durability guarantees of the configured adapter;
  the default ETS Store only survives Worker restarts within the same VM.
  """
  def checkpoint(runner, workflow_id) do
    case lookup(runner, workflow_id) do
      nil -> {:error, :not_found}
      pid -> GenServer.call(pid, :checkpoint)
    end
  end

  @doc """
  Returns the persistence status of a workflow Worker.

  Returns `{:ok, %{status: status, event_cursor: cursor, pending_events: count}}`,
  or `{:error, :not_found}`. Status is `:saved`, `:pending`, or
  `{:error, {:persistence_failed, reason}}`. Computation may finish while
  persistence remains pending or failed. The cursor is the latest Store cursor
  acknowledged by this Worker (zero until an append is acknowledged). Legacy
  snapshot Stores have no cursor and the event count only covers stream buffers.

  No retries are scheduled by this query. Use `checkpoint/2` to retry. Like other
  Worker calls, do not call this synchronously from a Worker lifecycle hook.
  """
  def persistence_status(runner, workflow_id) do
    case lookup(runner, workflow_id) do
      nil -> {:error, :not_found}
      pid -> GenServer.call(pid, :persistence_status)
    end
  end

  @doc """
  Lists all active workflow IDs managed by this runner.
  """
  def list_workflows(runner) do
    registry = Module.concat(runner, Registry)

    Registry.select(registry, [
      {{{Runic.Runner.Worker, :"$1"}, :_, :_}, [], [:"$1"]}
    ])
  end

  @doc """
  Looks up the PID of a running workflow by ID.

  Returns `pid` or `nil`.
  """
  def lookup(runner, workflow_id) do
    registry = Module.concat(runner, Registry)

    case Registry.lookup(registry, {Runic.Runner.Worker, workflow_id}) do
      [{pid, _value}] -> if Process.alive?(pid), do: pid
      [] -> nil
    end
  end

  @doc """
  Encodes a workflow snapshot for stores implementing `Runic.Runner.Store`.

  The encoded format is tagged and versioned so `resume/3` can distinguish
  Runic workflow snapshots from legacy adapter-specific blobs.

  Top-level `run_context` is omitted and must be supplied again on resume.
  This does not sanitize captured bindings, policies, or resources embedded
  elsewhere in the graph; raw snapshots are trusted, version-coupled data,
  not a portable or secret-free workflow format.
  """
  @spec encode_snapshot(Workflow.t()) :: binary()
  def encode_snapshot(%Workflow{} = workflow) do
    workflow = %{workflow | run_context: %{}}
    :erlang.term_to_binary({@snapshot_tag, @snapshot_version, workflow})
  end

  @doc """
  Decodes a workflow snapshot produced by `encode_snapshot/1`.
  """
  @spec decode_snapshot(binary()) ::
          {:ok, Workflow.t()} | {:error, :invalid_snapshot | {:unsupported_snapshot, term()}}
  def decode_snapshot(snapshot) when is_binary(snapshot) do
    case :erlang.binary_to_term(snapshot) do
      {@snapshot_tag, @snapshot_version, %Workflow{} = workflow} ->
        {:ok, normalize_snapshot_workflow(workflow)}

      {@snapshot_tag, version, _workflow} ->
        {:error, {:unsupported_snapshot, version}}

      _other ->
        {:error, :invalid_snapshot}
    end
  rescue
    ArgumentError -> {:error, :invalid_snapshot}
  end

  defp normalize_snapshot_workflow(workflow) do
    workflow
    |> Map.put(:run_context, %{})
    |> Workflow.mark_call_sites()
  end

  @doc """
  Resumes a workflow from persisted state.

  Loads persisted workflow state from the configured store and starts a new
  Worker. Event-sourced stores are replayed through `Workflow.from_events/2`.
  If a replay event addresses an unknown or ambiguous node, recovery returns
  `{:error, {reason, event_module, node_hash}}` before starting the Worker.
  The reason is `:unknown_replay_node` or `:ambiguous_replay_node`.
  Stores that implement snapshots plus cursor-aware replay can resume from a
  saved workflow snapshot and replay only events after its cursor.

  ## Options

    - `:rehydration` — Controls how fact values are loaded during recovery.
      - `:full` (default) — Resolve references in both the snapshot and the
        event stream. Missing or invalid fact values return
        `{:error, :unresolved_fact}` before Worker startup.
      - `:hybrid` — Uses lean replay to create `FactRef` vertices, classifies
        hot/cold facts, then resolves only hot values from the fact store.
        Requires a store that implements `save_fact/3` and `load_fact/2`.
      - `:lazy` — Resolve current accumulator states, non-Step activation inputs
        and outstanding join and reduction arrivals before Worker startup.
        Ordinary Step inputs can stay cold until dispatch. Both lazy and hybrid
        recovery reject missing or invalid required values.
    - `:share_vertex_ids` — Rebuild graph indexes in the resumed Worker to
      share repeated vertex IDs. Defaults to false. Trades extra resume work
      and temporary allocation for lower retained graph memory.
    - `:share_on_resume` — Optional pure unary function for restoring term
      sharing inside the Worker after process copying and vertex ID sharing.
      Its result must be exactly equal (`===`) to its input. A changed
      workflow fails startup before dispatch. Never persisted.
    - `:run_context` — Runtime-only component context. It is applied before
      pending work is recovered and is not loaded from persisted state.
    - `:scheduler_policies` — Runtime policy overrides. They are applied before
      pending work is recovered.
    - `:scheduler_policies_mode` — `:merge` (default) or `:replace`.
  """
  def resume(runner, workflow_id, opts \\ []) do
    {store_mod, store_state} = get_store(runner)
    store_state = Runic.Runner.Store.for_workflow(store_mod, workflow_id, store_state)

    with {:ok, position} <- Runic.Runner.Store.position(store_mod, workflow_id, store_state) do
      opts = Keyword.put(opts, :resume_position, position)
      resume_at_position(runner, workflow_id, store_mod, store_state, opts)
    end
  rescue
    e in Workflow.ReplayError -> {:error, {e.reason, e.event, e.node_hash}}
  end

  defp resume_at_position(runner, workflow_id, store_mod, store_state, opts) do
    if Runic.Runner.Store.supports_stream?(store_mod) do
      rehydration = Keyword.get(opts, :rehydration, :full)
      store = {store_mod, store_state}

      case resume_from_streaming_store(workflow_id, rehydration, store) do
        {:ok, workflow, resolver} ->
          worker_opts =
            opts
            |> Keyword.put(:resumed, true)
            |> Keyword.put(:resolver, resolver)

          start_workflow(runner, workflow_id, workflow, worker_opts)

        {:error, :not_found} ->
          # Fall back to legacy load
          resume_from_log(runner, workflow_id, store_mod, store_state, opts)

        {:error, _} = error ->
          error
      end
    else
      resume_from_log(runner, workflow_id, store_mod, store_state, opts)
    end
  end

  defp resume_from_streaming_store(workflow_id, rehydration, {store_mod, store_state} = store) do
    if Runic.Runner.Store.supports_snapshots?(store_mod) and
         Runic.Runner.Store.supports_stream_options?(store_mod) do
      case store_mod.load_snapshot(workflow_id, store_state) do
        {:ok, {cursor, snapshot}} ->
          resume_from_snapshot(workflow_id, cursor, snapshot, rehydration, store)

        {:error, :not_found} ->
          resume_from_full_stream(workflow_id, rehydration, store)

        {:error, _} = error ->
          error
      end
    else
      resume_from_full_stream(workflow_id, rehydration, store)
    end
  end

  defp resume_from_snapshot(workflow_id, cursor, snapshot, rehydration, store) do
    case decode_snapshot(snapshot) do
      {:ok, %Workflow{} = base_workflow} ->
        resume_from_snapshot_tail(workflow_id, cursor, base_workflow, rehydration, store)

      {:error, _reason} ->
        resume_from_full_stream(workflow_id, rehydration, store)
    end
  end

  defp resume_from_snapshot_tail(
         workflow_id,
         cursor,
         %Workflow{} = base_workflow,
         rehydration,
         {store_mod, store_state} = store
       ) do
    case store_mod.stream(workflow_id, store_state, after_cursor: cursor) do
      {:ok, event_stream} ->
        resume_from_events(event_stream, rehydration, store, base_workflow)

      {:error, :not_found} ->
        resume_from_events([], rehydration, store, base_workflow)

      {:error, _} = error ->
        error
    end
  end

  defp resume_from_full_stream(workflow_id, rehydration, {store_mod, store_state} = store) do
    case store_mod.stream(workflow_id, store_state) do
      {:ok, event_stream} ->
        resume_from_events(event_stream, rehydration, store)

      {:error, _} = error ->
        error
    end
  end

  defp resume_from_events(events, rehydration, store, base_workflow \\ nil)

  defp resume_from_events(events, rehydration, store, base_workflow) do
    if rehydration in [:lazy, :hybrid] and not is_nil(base_workflow) and
         Runic.Workflow.Batch.present?(base_workflow) do
      {:error, {:unsupported_batch_rehydration, rehydration}}
    else
      case do_resume_from_events(events, rehydration, store, base_workflow) do
        {:error, _} = error -> error
        {workflow, resolver} -> {:ok, workflow, resolver}
      end
    end
  end

  defp do_resume_from_events(events, :full, store, base_workflow) do
    workflow = Workflow.from_events(events, base_workflow, fact_mode: :ref)

    with {:ok, hydrated} <- Workflow.FactResolver.resolve_all(workflow, store),
         do: {hydrated, nil}
  end

  defp do_resume_from_events(events, mode, store, base_workflow) when mode in [:hybrid, :lazy] do
    workflow = Workflow.from_events(events, base_workflow, fact_mode: :ref)

    if Runic.Workflow.Batch.present?(workflow) do
      {:error, {:unsupported_batch_rehydration, mode}}
    else
      required = Workflow.Rehydration.required_hashes(workflow, mode)

      hot =
        if mode == :hybrid,
          do: Workflow.Rehydration.hot_hashes(workflow, required),
          else: required

      {restored, resolver} =
        Workflow.Rehydration.resolve_hot(workflow, hot, Workflow.FactResolver.new(store))

      if Enum.all?(required, &is_struct(restored.graph.vertices[&1], Workflow.Fact)),
        do: {restored, resolver},
        else: {:error, :unresolved_fact}
    end
  end

  defp resume_from_log(runner, workflow_id, store_mod, store_state, opts) do
    case store_mod.load(workflow_id, store_state) do
      {:ok, log} ->
        workflow = Runic.Workflow.from_events(log)
        mode = Keyword.get(opts, :rehydration, :full)

        if mode in [:lazy, :hybrid] and Runic.Workflow.Batch.present?(workflow),
          do: {:error, {:unsupported_batch_rehydration, mode}},
          else: start_workflow(runner, workflow_id, workflow, Keyword.put(opts, :resumed, true))

      {:error, _} = error ->
        error
    end
  end

  @doc """
  Returns the via tuple for addressing a worker through the registry.
  """
  def via(runner, workflow_id) do
    {:via, Registry, {Module.concat(runner, Registry), {Runic.Runner.Worker, workflow_id}}}
  end

  @doc """
  Returns the `{store_module, store_state}` tuple for this runner.

  The store state is initialized lazily and cached for the lifetime of this
  runner's Registry. A replacement runner can safely reuse the same name.
  """
  def get_store(runner) do
    registry = Module.concat(runner, Registry)
    # A slow initializer from a stopped registry must not populate its replacement's cache.
    key = {__MODULE__, :store, Process.whereis(registry)}

    case Registry.meta(registry, key) do
      {:ok, store} ->
        store

      :error ->
        {:ok, {module, opts}} = Registry.meta(registry, :store_config)
        {:ok, state} = module.init_store(opts)
        store = {module, state}
        :ok = Registry.put_meta(registry, key, store)
        store
    end
  end
end
