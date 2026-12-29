defmodule Runic.Runner.OrderedSlots do
  @moduledoc false

  alias Runic.Workflow
  alias Runic.Workflow.{Activator, Coordinator, Fact, InputBinding, Join, Runnable, SingleOutput}

  # nil means that we have no proof about the active tasks. An empty queue
  # means every sibling was admitted, but its children must still wait.
  def prepare(state, key) do
    active = map_size(state.active_tasks)
    slots = state.max_concurrency - active

    case state.ordered_queue do
      nil when active > 0 -> :eager
      {_, []} when active > 0 -> {state, []}
      {depth, [_ | _] = refs} -> take(state, depth, refs, slots)
      _ -> plan(state, key, slots)
    end
  end

  # Only queue nodes whose normal completion consumes one activation and
  # can add work strictly below this depth. Arbitrary apply hooks, custom
  # activators and prepare-time reducers require the full frontier.
  defp plan(%{workflow: w} = state, key, slots)
       when map_size(w.before_hooks) == 0 and map_size(w.after_hooks) == 0 do
    w = Workflow.Batch.validate!(w)
    state = %{state | workflow: w}

    w
    |> Workflow.activation_descriptors()
    |> Enum.reduce_while({:none, []}, fn ref, {depth, refs} ->
      fact = Map.fetch!(w.graph.vertices, ref.fact_hash)
      node = Map.fetch!(w.graph.vertices, ref.node_hash)

      if ref.activation_kind == :runnable and is_struct(fact, Fact) and eligible?(node) and
           Enum.all?(Workflow.next_steps(w, node), &eligible?/1) do
        case Workflow.ancestry_depth(w, fact) do
          d when depth == :none or d < depth -> {:cont, {d, [ref]}}
          ^depth -> {:cont, {depth, [ref | refs]}}
          _ -> {:cont, {depth, refs}}
        end
      else
        {:halt, :eager}
      end
    end)
    |> case do
      :eager ->
        :eager

      {:none, []} ->
        {%{state | ordered_queue: nil}, []}

      {depth, refs} ->
        # Discard keys (which may refer to payloads) before retaining the queue.
        sorted =
          Enum.sort_by(refs, fn ref ->
            node = Map.fetch!(w.graph.vertices, ref.node_hash)
            fact = Map.fetch!(w.graph.vertices, ref.fact_hash)
            {key.(node, fact), Runnable.runnable_id(node, fact)}
          end)

        take(state, depth, sorted, slots)
    end
  end

  defp plan(_, _, _), do: :eager

  # Check immediate successors too. A newly activated custom prepare/3
  # could otherwise consume queued siblings before the next depth.
  defp eligible?(%Join{} = node), do: is_nil(Activator.impl_for(node))

  defp eligible?(node) when is_struct(node) do
    (is_struct(node, InputBinding) or SingleOutput.supported?(node)) and
      is_nil(Activator.impl_for(node)) and is_nil(Coordinator.impl_for(node))
  end

  defp eligible?(_), do: false

  defp take(state, depth, refs, slots) do
    {selected, rest} = Enum.split(refs, slots)

    # Re-read the edge and prepare against the current graph on every refill.
    # No queued entry is ever put back once submitted to the default scheduler.
    selected
    |> Enum.reduce_while([], fn ref, acc ->
      case Workflow.prepare_activation(state.workflow, ref) do
        {_, [%{context: %{ancestry_depth: ^depth}} = runnable]} ->
          {:cont, [runnable | acc]}

        _ ->
          {:halt, :eager}
      end
    end)
    |> case do
      :eager -> :eager
      ready -> {%{state | ordered_queue: {depth, rest}}, Enum.reverse(ready)}
    end
  end
end
