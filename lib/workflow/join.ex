defmodule Runic.Workflow.Join do
  alias Runic.Workflow.Components
  defstruct [:hash, :joins, :required_count, same_input: false]

  # The manual Worker can issue the receipt without copying earlier arrivals
  # into the task. Finalize reads their current values after apply.
  @doc false
  def prepare_arrival(join, workflow, fact, snapshot \\ nil) do
    context =
      Runic.Workflow.CausalContext.new(
        node_hash: join.hash,
        input_fact: fact,
        ancestry_depth: Runic.Workflow.ancestry_depth(workflow, fact),
        hooks: Runic.Workflow.get_hooks(workflow, join.hash),
        join_context: snapshot
      )

    {:ok, Runic.Workflow.Runnable.new(join, fact, context)}
  end

  @doc false
  def satisfied_parents(_join, []), do: %{}

  def satisfied_parents(join, edges) do
    edges
    |> Enum.reduce(%{}, fn edge, acc ->
      Map.put_new(acc, elem(edge.v1.ancestry, 0), edge.v1)
    end)
    |> Map.take(join.joins)
  end

  # A saved Join or a manually constructed Join may predate the count.
  @doc false
  def required_count(%__MODULE__{required_count: count}) when is_integer(count), do: count
  def required_count(%__MODULE__{joins: joins}), do: length(joins)

  def new(joins) when is_list(joins) do
    %__MODULE__{joins: joins, required_count: length(joins), hash: Components.fact_hash(joins)}
  end
end

defimpl Runic.Workflow.Coordinator, for: Runic.Workflow.Join do
  alias Runic.Workflow
  alias Runic.Workflow.Fact
  alias Runic.Workflow.Join
  alias Runic.Workflow.Runnable
  alias Runic.Workflow.Private
  alias Runic.Workflow.Events.JoinCompleted
  alias Runic.Workflow.Events.JoinEdgeRelabeled

  def finalize(%Join{} = join, %Workflow{} = wf, %Runnable{
        input_fact: fact,
        context: ctx
      }) do
    # Only the coordinator can know whether this arrival completes the join.
    # Do not rebuild the parent set for each partial arrival.
    required = Join.required_count(join)

    if Workflow.joined_count(wf, join) < required do
      {wf, []}
    else
      finish(join, wf, fact, ctx, required)
    end
  end

  defp finish(join, wf, fact, ctx, required) do
    joined_edges = Workflow.joined_edges(wf, join, fact)
    satisfied = Join.satisfied_parents(join, joined_edges)

    if map_size(satisfied) == required do
      contributions = Enum.map(join.joins, &Map.fetch!(satisfied, &1))
      collected_values = Enum.map(contributions, & &1.value)

      join_fact = Fact.new(value: collected_values, ancestry: {join.hash, fact.hash})

      wf = Workflow.run_before_hooks(wf, join, fact)

      completion_event = %JoinCompleted{
        join_hash: join.hash,
        result_fact_hash: join_fact.hash,
        result_value: join_fact.value,
        result_ancestry: join_fact.ancestry,
        contribution_fact_hashes: Enum.map(contributions, & &1.hash),
        weight: ctx.ancestry_depth + 1
      }

      relabel_events =
        joined_edges
        |> Enum.map(fn edge ->
          %JoinEdgeRelabeled{
            fact_hash: edge.v1.hash,
            join_hash: join.hash,
            from_label: :joined,
            to_label: :join_satisfied
          }
        end)

      derived_events = [completion_event | relabel_events]

      wf = Enum.reduce(derived_events, wf, fn event, w -> Workflow.apply_event(w, event) end)
      wf = Workflow.run_after_hooks(wf, join, join_fact)

      # Record delivery as well as completion, so a checkpoint with pending
      # consumers has the same frontier after replay.
      {wf, activation_events} = Private.activate_downstream_with_events(wf, join, join_fact)
      {wf, derived_events ++ activation_events}
    else
      {wf, []}
    end
  end
end
