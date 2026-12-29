defmodule Runic.BoundRuleTest do
  use ExUnit.Case, async: true
  require Runic
  alias Runic.Workflow

  defp gate(name, label) do
    result = name

    Runic.rule(
      condition: fn input -> input == ^label end,
      reaction: fn _ -> ^result end,
      name: ^name
    )
  end

  test "different bindings at one call site produce independent paths across rebuilds" do
    original = Workflow.new() |> Workflow.add(gate(:left, 1)) |> Workflow.add(gate(:right, 2))

    for workflow <- [original, Workflow.from_log(Workflow.build_log(original))],
        {input, expected} <- [{1, [:left]}, {2, [:right]}, {3, []}] do
      assert workflow |> Workflow.react_until_satisfied(input) |> Workflow.raw_productions() ==
               expected
    end
  end

  test "older build events retain legacy reconstruction of condition and reaction identities" do
    rule = gate(:left, 1)
    [event] = Workflow.new() |> Workflow.add(rule) |> Workflow.build_log()
    assert event.node_ids == %{condition: rule.condition_hash, reaction: rule.reaction_hash}
    restored = Workflow.from_log([%{event | node_ids: nil}])

    {legacy, _} = Runic.Closure.eval(event.closure)

    for id <- Map.values(legacy.legacy_node_ids),
        do: assert(Map.has_key?(restored.graph.vertices, id))

    assert restored |> Workflow.react_until_satisfied(1) |> Workflow.raw_productions() == [:left]
  end

  test "old factories with aliased bindings cannot silently merge" do
    events =
      Workflow.new()
      |> Workflow.add(gate(:left, 1))
      |> Workflow.add(gate(:right, 2))
      |> Workflow.build_log()
      |> Enum.map(&Map.delete(&1, :node_ids))

    error = assert_raise Workflow.ReplayError, fn -> Workflow.from_events(events) end
    assert error.reason == :ambiguous_replay_node
  end

  defp named(name) do
    Runic.rule(condition: fn _ -> true end, reaction: fn n -> n + 1 end, name: ^name)
  end

  test "name-only pins separate factories and equal bindings give stable IDs" do
    a = named(:a)
    assert a.condition_hash == named(:a).condition_hash
    assert a.reaction_hash == named(:a).reaction_hash
    b = named(:b)
    refute a.condition_hash == b.condition_hash
    refute a.reaction_hash == b.reaction_hash

    restored =
      Workflow.new()
      |> Workflow.add(a)
      |> Workflow.add(b)
      |> Workflow.build_log()
      |> Workflow.from_events()
      |> Workflow.react_until_satisfied(1)

    for name <- [:a, :b], do: assert(Workflow.raw_productions(restored, name) == [2])
  end

  test "bound rules preserve context in both nodes on rebuild" do
    increment = 2

    rule =
      Runic.rule(
        condition: fn n -> n + ^increment >= context(:min) end,
        reaction: fn n -> n + ^increment + context(:extra) end,
        name: :adjust
      )

    restored =
      Workflow.new()
      |> Workflow.add(rule)
      |> Workflow.build_log()
      |> Workflow.from_events()
      |> Workflow.put_run_context(%{_global: %{min: 5, extra: 7}})

    assert restored |> Workflow.react_until_satisfied(3) |> Workflow.raw_productions() == [12]
    assert restored |> Workflow.react_until_satisfied(2) |> Workflow.raw_productions() == []
  end

  test "a snapshot and each suffix restore exactly one pending or completed reaction" do
    literal =
      Runic.rule(condition: fn n -> n == 1 end, reaction: fn _ -> :left end, name: :literal)

    guarded = Runic.rule(fn 1 -> :left end, name: :guarded)

    for rule <- [gate(:left, 1), literal, guarded] do
      built = Workflow.new() |> Workflow.add(rule)
      pending = built |> Workflow.enable_event_emission() |> Workflow.react(1)
      complete = Workflow.react_until_satisfied(pending)
      events = Enum.reverse(complete.uncommitted_events)

      assert Enum.take(events, length(pending.uncommitted_events)) ==
               Enum.reverse(pending.uncommitted_events)

      for cut <- 0..length(events) do
        {prefix, suffix} = Enum.split(events, cut)
        partial = Workflow.from_events(Workflow.build_log(built) ++ prefix)

        {:ok, snapshot} =
          partial |> Runic.Runner.encode_snapshot() |> Runic.Runner.decode_snapshot()

        restored = Workflow.from_events(Stream.map(suffix, & &1), snapshot)
        assert Workflow.next_runnables(restored) == []
        assert Workflow.raw_productions(restored) == [:left]
      end

      restored =
        Workflow.from_events(
          Workflow.build_log(built) ++ Enum.reverse(pending.uncommitted_events)
        )

      assert [{node, _}] = Workflow.next_runnables(restored)
      assert node.hash == rule.reaction_hash
      assert restored |> Workflow.react_until_satisfied() |> Workflow.raw_productions() == [:left]
    end
  end

  test "bound function rules expose matching standalone, live and replayed paths" do
    rules = for n <- [2, 3], do: Runic.rule(fn x when is_number(x) -> x * ^n end)
    assert Enum.map(rules, &Workflow.Rule.run(&1, 5)) == [10, 15]

    workflow = Enum.reduce(rules, Workflow.new(), &Workflow.add(&2, &1))

    for base <- [workflow, Workflow.from_log(Workflow.build_log(workflow))] do
      live = base |> Workflow.enable_event_emission() |> Workflow.react_until_satisfied(5)

      replayed =
        Workflow.from_events(Workflow.build_log(base) ++ Enum.reverse(live.uncommitted_events))

      for w <- [live, replayed], do: assert(Enum.sort(Workflow.raw_productions(w)) == [10, 15])
    end
  end

  test "state machine factories isolate accumulators and reactors across two inputs and replay" do
    machines =
      for n <- [2, 3] do
        name = "scaled_#{n}"

        Runic.state_machine(
          name: ^name,
          init: 0,
          reducer: fn x, acc -> acc + x * ^n end,
          reactors: [fn s when s > 0 -> {:state, s} end]
        )
      end

    base = Enum.reduce(machines, Workflow.new(), &Workflow.add(&2, &1))
    live = base |> Workflow.enable_event_emission() |> Workflow.react_until_satisfied(5)

    replayed =
      Workflow.from_events(Workflow.build_log(base) ++ Enum.reverse(live.uncommitted_events))

    for w <- [live, replayed] do
      assert Enum.map(machines, &Workflow.latest_state_fact(w, &1.accumulator).value) == [10, 15]
      next = Workflow.react_until_satisfied(w, 2)

      assert Enum.map(machines, &Workflow.latest_state_fact(next, &1.accumulator).value) == [
               14,
               21
             ]

      states = for {:state, n} <- Workflow.raw_productions(next), do: n
      assert Enum.sort(states) == [10, 14, 15, 21]
    end
  end
end
