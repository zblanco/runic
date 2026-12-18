defmodule Runic.Workflow.MapReduceReplayTest do
  use ExUnit.Case, async: true

  require Runic
  alias Runic.Workflow

  defp pipeline(scale) do
    Workflow.new()
    |> Workflow.add(Runic.map(fn n -> n * ^scale end, name: :mul))
    |> Workflow.add(Runic.reduce(0, fn n, acc -> acc + n * ^scale end, map: :mul, name: :sum),
      to: :mul
    )
  end

  test "captured map and reduce producers survive execution before the first replay" do
    original = pipeline(2)
    done = original |> Workflow.enable_event_emission() |> Workflow.react_until_satisfied([1, 2])
    assert [12] = Workflow.raw_productions(done, :sum)
    log = Workflow.build_log(done) ++ Enum.reverse(done.uncommitted_events)
    replay = log |> :erlang.term_to_binary() |> :erlang.binary_to_term() |> Workflow.from_events()

    for node <- Multigraph.vertices(original.graph) do
      assert Multigraph.has_vertex?(replay.graph, node)
    end

    assert [12] = Workflow.raw_productions(replay, :sum)

    assert Enum.sort(Workflow.raw_productions(done)) ==
             Enum.sort(Workflow.raw_productions(replay))

    assert [] = Workflow.next_runnables(replay)
    assert Workflow.build_log(original) == Workflow.build_log(replay)
  end

  test "legacy definitions without nested ids still build executable pipelines" do
    legacy = pipeline(3) |> Workflow.build_log() |> Enum.map(&Map.delete(&1, :node_ids))
    done = legacy |> Workflow.from_log() |> Workflow.react_until_satisfied([1, 2])
    assert [27] = Workflow.raw_productions(done, :sum)
  end

  defp replay(w) do
    events = Workflow.build_log(w) ++ Enum.reverse(w.uncommitted_events)
    events |> :erlang.term_to_binary() |> :erlang.binary_to_term() |> Workflow.from_events()
  end

  defp frontier(w) do
    Enum.sort(for {step, fact} <- Workflow.next_runnables(w), do: {step.hash, fact.hash})
  end

  test "a checkpoint on either side of fan-in resumes exactly its pending consumers" do
    before =
      pipeline(2)
      |> Workflow.add(Runic.step(fn n -> n + 1 end, name: :finish), to: :sum)
      |> Workflow.enable_event_emission()
      |> Workflow.plan_eagerly([1, 2])
      |> Workflow.react()
      |> Workflow.react()

    for {cut, count} <- [{before, 2}, {Workflow.react(before), 1}] do
      restored = replay(cut)
      assert length(frontier(cut)) == count
      assert frontier(restored) == frontier(cut)
      done = Workflow.react_until_satisfied(restored)
      assert [12] = Workflow.raw_productions(done, :sum)
      assert [13] = Workflow.raw_productions(done, :finish)
      assert [] = frontier(done)
    end
  end

  test "parallel branches preserve named and anonymous outputs through build and runtime replay" do
    map =
      Runic.map([Runic.step(fn n -> n * 2 end, name: :double), Runic.step(fn n -> n * 3 end)],
        name: :fork
      )

    w = Workflow.new() |> Workflow.add(map) |> Workflow.enable_event_emission()
    assert [%Workflow.ComponentAdded{name: :fork}] = Workflow.build_log(w)
    done = Workflow.react_until_satisfied(w, [1, 2])

    for graph <- [done, replay(done), Workflow.react_until_satisfied(replay(w), [1, 2])] do
      assert Enum.sort(Workflow.raw_productions(graph)) == [2, 3, 4, 6]
      assert Enum.sort(Workflow.raw_productions(graph, :double)) == [2, 4]

      for node <- Multigraph.vertices(w.graph),
          do: assert(Multigraph.has_vertex?(graph.graph, node))
    end
  end

  test "map joins pair sibling contributions by item and preserve the declared order" do
    map =
      Runic.map(
        {[Runic.step(fn n -> n * 2 end), Runic.step(fn n -> n * 3 end)],
         [Runic.step(fn a, b -> {a, b} end, name: :pair)]}
      )

    start =
      Workflow.new()
      |> Workflow.add(map)
      |> Workflow.enable_event_emission()
      |> Workflow.plan_eagerly([1, 2, 3, 4])

    ready = start |> Workflow.react() |> Workflow.react()
    assert length(frontier(ready)) == 8
    assert frontier(ready) == frontier(replay(ready))

    done = Workflow.react_until_satisfied(ready)
    resumed = Workflow.react_until_satisfied(replay(ready))

    for w <- [done, replay(done), resumed] do
      assert Enum.sort(Workflow.raw_productions(w, :pair)) == [{2, 3}, {4, 6}, {6, 9}, {8, 12}]
      assert [] = frontier(w)
    end
  end

  test "a reduction after a parallel join sees one leaf and one result per input occurrence" do
    map =
      Runic.map(
        {[Runic.step(fn n -> n * 2 end), Runic.step(fn n -> n * 3 end)],
         [Runic.step(fn a, b -> a + b end, name: :pair)]},
        name: :parallel
      )

    start =
      Workflow.new()
      |> Workflow.add(map)
      |> Workflow.add(Runic.reduce(0, fn n, acc -> n + acc end, name: :total, map: :parallel),
        to: :parallel
      )

    done = start |> Workflow.enable_event_emission() |> Workflow.react_until_satisfied([1, 1, 2])

    for w <- [done, replay(done)] do
      assert [%{name: :pair}] = Workflow.get_component!(w, {:parallel, :leaf})
      assert Enum.sort(Workflow.raw_productions(w, :pair)) == [5, 5, 10]
      assert [20] = Workflow.raw_productions(w, :total)
    end
  end
end
