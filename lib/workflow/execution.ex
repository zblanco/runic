defmodule Runic.Workflow.Execution do
  @moduledoc """
  A process-local observation of one workflow admission scope.

  An execution starts with one explicit input occurrence. It ends when the
  scope has no active work and either has no ready work or admission has
  stopped. The workflow remains reusable after the scope ends.

  `outcomes` are in actual acceptance or observation order. Use
  `ordered_outcomes/2` with `order: :stable` when a consumer needs selection
  that is independent of concurrent completion timing.

  `persistence` reports the existing Runner Worker persistence boundary. It is
  not an exactly-once external-effect acknowledgement. Immediate execution uses
  `:not_managed` because it has no Runner Store acknowledgement.
  Retained earlier scopes keep their final snapshot, including persistence.
  Use `Runic.Runner.persistence_status/2` for the current Worker acknowledgement
  after another scope starts or stopped admission resumes.
  """

  alias Runic.Identity
  alias Runic.Workflow

  alias Runic.Workflow.{Fact, FactRef, Runnable}

  alias Runic.Workflow.Execution.Outcome

  @type admission :: :open | :stopped
  @type status :: :active | :ready | :stopped | :quiescent

  @type persistence :: %{
          status: :not_managed | :saved | :pending | {:error, term()},
          event_cursor: non_neg_integer() | nil,
          pending_events: non_neg_integer()
        }

  @type unit :: %{
          kind: :runnable | :promise,
          id: term(),
          runnable_ids: [term()],
          node_names: [term()],
          order_key: term()
        }

  @type ready :: %{
          id: term(),
          activation_id: Identity.t() | nil,
          node_hash: term(),
          node_name: term(),
          input_fact_id: term(),
          order_key: term()
        }

  @type t :: %__MODULE__{
          id: Identity.t(),
          input_id: Identity.t(),
          input_fact_id: Identity.t(),
          status: status(),
          admission: admission(),
          active: [unit()],
          ready: [ready()],
          outcomes: [Outcome.t()],
          failures: [Outcome.t()],
          quiescent?: boolean(),
          persistence: persistence(),
          started_at: integer(),
          observed_at: integer()
        }

  @enforce_keys [:id, :input_id, :input_fact_id, :started_at]
  defstruct [
    :id,
    :input_id,
    :input_fact_id,
    :started_at,
    :observed_at,
    status: :ready,
    admission: :open,
    active: [],
    ready: [],
    outcomes: [],
    failures: [],
    quiescent?: false,
    persistence: %{status: :not_managed, event_cursor: nil, pending_events: 0},
    # Fact hashes already resolved against this scope's input. Private.
    lineage: %{},
    pending_outcomes: nil,
    outcome_count: 0
  ]

  @doc false
  @spec start(Workflow.t(), term(), keyword()) :: {t(), Fact.t()}
  def start(%Workflow{} = workflow, input, opts \\ []) do
    execution_id = execution_id(workflow, Keyword.get(opts, :execution_id))
    draft = Fact.new(value: input)
    input_id = Identity.derive(:input_command, [execution_id, draft.payload_digest])
    input_fact_id = Identity.derive(:fact_occurrence, [input_id, :root])
    input_fact = Fact.new(value: input, id: input_fact_id)
    now = System.monotonic_time(:millisecond)

    {%__MODULE__{
       id: execution_id,
       input_id: input_id,
       input_fact_id: input_fact_id,
       started_at: now,
       observed_at: now
     }, input_fact}
  end

  # A workflow or Worker publishes outcomes only at observation boundaries.
  # Keep the direct recorder eager for callers that inspect it after each input.
  @doc false
  def start_buffered(workflow, input, opts) do
    {execution, fact} = start(workflow, input, opts)
    {%{execution | pending_outcomes: []}, fact}
  end

  @doc false
  @spec record(t() | nil, Workflow.t(), Runnable.t()) :: t() | nil
  def record(nil, _workflow, _runnable), do: nil

  def record(%__MODULE__{} = execution, %Workflow{} = workflow, %Runnable{} = runnable) do
    {in_scope?, execution} = in_scope(execution, workflow, runnable.input_fact)

    if in_scope? do
      outcome = Outcome.from_runnable(execution.id, runnable, execution.outcome_count + 1)
      add_outcome(execution, outcome)
    else
      execution
    end
  end

  @doc false
  @spec record_uncertain(t() | nil, Workflow.t(), term(), term()) :: t() | nil
  def record_uncertain(nil, _workflow, _unit, _reason), do: nil

  def record_uncertain(%__MODULE__{} = execution, %Workflow{} = workflow, unit, reason) do
    {in_scope?, execution} = any_in_scope(execution, workflow, unit_runnables(unit))

    if in_scope? do
      outcome = Outcome.uncertain(execution.id, unit, reason, execution.outcome_count + 1)
      add_outcome(execution, outcome)
    else
      execution
    end
  end

  defp add_outcome(%{pending_outcomes: nil} = execution, outcome) do
    %{execution | outcomes: execution.outcomes ++ [outcome], outcome_count: outcome.sequence}
  end

  defp add_outcome(%{pending_outcomes: pending} = execution, outcome) do
    %{execution | pending_outcomes: [outcome | pending], outcome_count: outcome.sequence}
  end

  defp materialize(%{pending_outcomes: [_ | _] = pending} = execution) do
    %{execution | outcomes: execution.outcomes ++ Enum.reverse(pending), pending_outcomes: []}
  end

  defp materialize(execution), do: execution

  @doc false
  @spec observe(t(), Workflow.t(), [term()], admission(), persistence()) :: t()
  def observe(
        %__MODULE__{} = execution,
        %Workflow{} = workflow,
        active_units,
        admission,
        persistence
      ) do
    {active, execution} =
      Enum.flat_map_reduce(active_units, execution, fn unit, execution ->
        {in_scope?, execution} = any_in_scope(execution, workflow, unit_runnables(unit))
        {if(in_scope?, do: [unit_descriptor(unit)], else: []), execution}
      end)

    active = Enum.sort_by(active, & &1.order_key)

    {ready, execution} =
      workflow
      |> Workflow.next_runnables()
      |> Enum.flat_map_reduce(execution, fn {node, fact}, execution ->
        {in_scope?, execution} = in_scope(execution, workflow, fact)
        {if(in_scope?, do: [ready_descriptor(workflow, node, fact)], else: []), execution}
      end)

    ready = Enum.sort_by(ready, & &1.order_key)

    quiescent? = active == [] and (admission == :stopped or ready == [])

    status =
      cond do
        admission == :stopped -> :stopped
        active != [] -> :active
        ready != [] -> :ready
        true -> :quiescent
      end

    execution = materialize(execution)
    failures = Enum.filter(execution.outcomes, &(&1.kind in [:failed, :skipped, :uncertain]))

    %{
      execution
      | status: status,
        admission: admission,
        active: active,
        ready: ready,
        failures: failures,
        quiescent?: quiescent?,
        lineage: if(quiescent?, do: %{}, else: execution.lineage),
        persistence: persistence,
        observed_at: System.monotonic_time(:millisecond)
    }
  end

  @doc "Returns outcomes in observed order or stable consumer-selection order."
  @spec ordered_outcomes(t(), keyword()) :: [Outcome.t()]
  def ordered_outcomes(%__MODULE__{} = execution, opts \\ []) do
    execution = materialize(execution)

    case Keyword.get(opts, :order, :observed) do
      :observed -> execution.outcomes
      :stable -> Enum.sort_by(execution.outcomes, &{&1.order_key, &1.sequence})
      other -> raise ArgumentError, "invalid outcome order: #{inspect(other)}"
    end
  end

  @doc """
  Returns accepted completed Runnable results in observed or stable order.

  A direct `Fact` result is unwrapped to its value. Other result shapes remain
  unchanged, including condition booleans, coordination markers, and lists of
  Facts. Facts produced by a coordinator during application are graph
  productions; this function does not add them to the accepted results.
  """
  @spec outputs(t(), keyword()) :: [term()]
  def outputs(%__MODULE__{} = execution, opts \\ []) do
    execution
    |> ordered_outcomes(opts)
    |> Enum.filter(&(&1.kind == :completed))
    |> Enum.map(fn
      %Outcome{result: %Fact{value: value}} -> value
      %Outcome{result: result} -> result
    end)
  end

  @doc "Returns failed, skipped, and uncertain outcomes in observed or stable order."
  @spec failures(t(), keyword()) :: [Outcome.t()]
  def failures(%__MODULE__{} = execution, opts \\ []) do
    execution
    |> ordered_outcomes(opts)
    |> Enum.filter(&(&1.kind in [:failed, :skipped, :uncertain]))
  end

  @doc "Returns true when the execution scope cannot make more progress by itself."
  @spec quiescent?(t()) :: boolean()
  def quiescent?(%__MODULE__{quiescent?: quiescent?}), do: quiescent?

  defp execution_id(_workflow, %Identity{domain: :execution} = id), do: id

  defp execution_id(_workflow, %Identity{} = id) do
    raise ArgumentError, "expected an :execution identity, got: #{inspect(id.domain)}"
  end

  defp execution_id(workflow, nil) do
    Identity.derive(:execution, [workflow.hash, workflow.name, :crypto.strong_rand_bytes(16)])
  end

  defp execution_id(_workflow, other) do
    raise ArgumentError, "expected :execution_id to be a Runic.Identity, got: #{inspect(other)}"
  end

  defp any_in_scope(execution, workflow, runnables) do
    Enum.reduce_while(runnables, {false, execution}, fn runnable, {_found, execution} ->
      case in_scope(execution, workflow, runnable.input_fact) do
        {true, execution} -> {:halt, {true, execution}}
        {false, execution} -> {:cont, {false, execution}}
      end
    end)
  end

  # Reports whether a fact descends from this scope's input, as
  # `Workflow.root_ancestor_hash/2` does. A resolved fact is remembered, so a
  # later fact walks only to its nearest resolved ancestor. A chain that leaves
  # the graph is not remembered, because its missing ancestor can still arrive.
  defp in_scope(%__MODULE__{lineage: lineage, input_fact_id: root} = execution, workflow, fact) do
    case resolve_scope(workflow.graph.vertices, fact, root, lineage, []) do
      {:unknown, _path} ->
        {false, execution}

      {in_scope?, []} ->
        {in_scope?, execution}

      {in_scope?, path} ->
        {in_scope?,
         %{execution | lineage: Enum.reduce(path, lineage, &Map.put(&2, &1, in_scope?))}}
    end
  end

  defp resolve_scope(_vertices, %{ancestry: nil, hash: hash}, root, _lineage, path),
    do: {hash == root, path}

  defp resolve_scope(vertices, %{ancestry: {_producer, parent}, hash: hash}, root, lineage, path) do
    case lineage do
      %{^hash => in_scope?} ->
        {in_scope?, path}

      _unresolved ->
        case Map.get(vertices, parent) do
          parent_fact when is_struct(parent_fact, Fact) or is_struct(parent_fact, FactRef) ->
            resolve_scope(vertices, parent_fact, root, lineage, [hash | path])

          _missing ->
            {:unknown, path}
        end
    end
  end

  defp ready_descriptor(workflow, node, fact) do
    activation_id = Runnable.runnable_id(node, fact)

    %{
      id: activation_id,
      activation_id: activation_id,
      node_hash: node.hash,
      node_name: Map.get(node, :name, node.hash),
      input_fact_id: fact.hash,
      order_key: {Workflow.ancestry_depth(workflow, fact), activation_id}
    }
  end

  defp unit_descriptor({:runnable, %Runnable{} = runnable}) do
    %{
      kind: :runnable,
      id: runnable.id,
      runnable_ids: [runnable.id],
      node_names: [Map.get(runnable.node, :name, runnable.node.hash)],
      order_key: Runnable.order_key(runnable)
    }
  end

  defp unit_descriptor({:promise_progress, original, frontier}) do
    order_source = if frontier == [], do: original.runnables, else: frontier

    %{
      kind: :promise,
      id: original.id,
      runnable_ids: Enum.map(frontier, & &1.id),
      node_names: Enum.map(frontier, &Map.get(&1.node, :name, &1.node.hash)),
      order_key: order_source |> Enum.map(&Runnable.order_key/1) |> Enum.min(),
      control_pending?: frontier == []
    }
  end

  defp unit_descriptor({:promise, promise}) do
    order_key = promise.runnables |> Enum.map(&Runnable.order_key/1) |> Enum.min()

    %{
      kind: :promise,
      id: promise.id,
      runnable_ids: Enum.map(promise.runnables, & &1.id),
      node_names: Enum.map(promise.runnables, &Map.get(&1.node, :name, &1.node.hash)),
      order_key: order_key
    }
  end

  defp unit_runnables({:runnable, %Runnable{} = runnable}), do: [runnable]
  defp unit_runnables({:promise_progress, original, _frontier}), do: original.runnables
  defp unit_runnables({:promise, promise}), do: promise.runnables
end
