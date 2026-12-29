defmodule Runic.Runner.PendingRecoveryTest do
  use ExUnit.Case, async: true
  @moduletag capture_log: true
  require Runic
  alias Runic.{Runner, Workflow}
  alias Runic.Workflow.{Fact, FanIn, FanOut, Invokable, Join, Rehydration}

  setup do
    runner = :"pending_recovery_#{System.unique_integer([:positive])}"
    start_supervised!({Runner, name: runner, store: Runic.TestSupport.SnapshotTailStore})
    %{runner: runner, store: Runner.get_store(runner)}
  end

  defp advance(w, predicate) do
    {_, ready} = Workflow.prepare_for_dispatch(w)
    r = Enum.find(ready, &predicate.(&1.node))
    Workflow.apply_runnable(w, Invokable.execute(r.node, r))
  end

  defp planned(:join) do
    Workflow.new()
    |> Workflow.add(Runic.step(fn n -> n end, name: :left))
    |> Workflow.add(Runic.step(fn n -> abs(n) end, name: :right))
    |> Workflow.add(Runic.step(fn a, b -> {a, b} end, name: :pair), to: [:left, :right])
    |> Workflow.plan_eagerly(-5)
  end

  defp planned(:reduce) do
    Workflow.new()
    |> Workflow.add(Runic.map(fn n -> n * 2 end, name: :double))
    |> Workflow.add(Runic.reduce([], fn n, acc -> [n | acc] end, map: :double, name: :sum),
      to: :double
    )
    |> Workflow.plan_eagerly([1, 4, 2])
  end

  defp partial(:join) do
    planned(:join)
    |> advance(&(&1.name == :right))
    |> advance(&is_struct(&1, Join))
    |> advance(&(&1.name == :left))
  end

  defp partial(:reduce) do
    planned(:reduce)
    |> advance(&is_struct(&1, FanOut))
    |> advance(&is_struct(&1, Runic.Workflow.Step))
    |> advance(&is_struct(&1, FanIn))
  end

  defp snapshot({mod, state}, w) do
    facts = for {id, %Fact{value: v}} <- w.graph.vertices, into: %{}, do: {id, v}
    lean = Rehydration.dehydrate(w, Map.keys(facts))
    {:ok, cursor} = mod.append(:wf, Workflow.build_log(w), state)
    :ok = mod.save_snapshot(:wf, cursor, Runner.encode_snapshot(lean), state)
    facts
  end

  defp arrival(:join, w) do
    [%{v1: fact}] = Multigraph.edges(w.graph, by: :joined)
    fact.hash
  end

  defp arrival(:reduce, w) do
    [hash] =
      for {{_, _}, seen} when is_non_struct_map(seen) <- w.mapped,
          hash <- Map.values(seen),
          do: hash

    hash
  end

  for mode <- [:full, :hybrid, :lazy],
      {kind, node, result} <- [{:join, :pair, {-5, 5}}, {:reduce, :sum, [4, 8, 2]}] do
    test "#{mode} resumes every sequential dispatch prefix for #{kind}", %{
      runner: runner,
      store: {mod, state} = store
    } do
      # Breadth first so a failure reports a shortest reproducing prefix.
      cuts =
        Stream.unfold([{planned(unquote(kind)), []}], fn
          [] ->
            nil

          level ->
            next =
              for {w, path} <- level,
                  {_, ready} = Workflow.prepare_for_dispatch(w),
                  r <- ready do
                child = Workflow.apply_runnable(w, Invokable.execute(r.node, r))
                {child, [{r.node.hash, r.input_fact.hash} | path]}
              end

            {level, next}
        end)

      prefixes =
        for level <- cuts, {w, path} <- level, Workflow.is_runnable?(w), reduce: 0 do
          count ->
            for {key, value} <- snapshot(store, w), do: :ok = mod.save_fact(key, value, state)
            options = [rehydration: unquote(mode), dispatch_mode: :manual, executor: :inline]
            assert {:ok, _} = Runner.resume(runner, :wf, options)

            assert {:ok, true} =
                     Runner.project(runner, :wf, fn restored ->
                       same =
                         Enum.sort(Workflow.activation_descriptors(restored)) ==
                           Enum.sort(Workflow.activation_descriptors(w))

                       same and
                         Enum.all?(
                           Multigraph.edges(restored.graph, by: [:joined, :runnable, :matchable]),
                           fn e ->
                             is_struct(e.v2, Runic.Workflow.Step) or is_struct(e.v1, Fact)
                           end
                         )
                     end),
                   "frontier mismatch after #{inspect(Enum.reverse(path))}"

            assert {:error, :not_runnable} =
                     Enum.reduce_while(1..10, :ok, fn _, _ ->
                       case Runner.step(runner, :wf) do
                         :ok -> {:cont, :ok}
                         error -> {:halt, error}
                       end
                     end)

            assert {:ok, [unquote(Macro.escape(result))]} =
                     Runner.project(runner, :wf, &Workflow.raw_productions(&1, unquote(node))),
                   "wrong result after #{inspect(Enum.reverse(path))}"

            :ok = Runner.stop(runner, :wf, persist: false)
            count + 1
        end

      assert prefixes == Map.fetch!(%{join: 19, reduce: 92}, unquote(kind))
    end

    test "#{mode} rejects a missing or corrupt prior #{kind} arrival", %{
      runner: runner,
      store: {mod, state} = store
    } do
      w = partial(unquote(kind))
      id = arrival(unquote(kind), w)

      for {key, value} <- snapshot(store, w),
          key != id,
          do: :ok = mod.save_fact(key, value, state)

      for value <- [:missing, :corrupt] do
        if value == :corrupt, do: :ok = mod.save_fact(id, value, state)

        assert {:error, :unresolved_fact} =
                 Runner.resume(runner, :wf, rehydration: unquote(mode), dispatch_mode: :manual)

        refute Runner.lookup(runner, :wf)
      end
    end
  end
end
