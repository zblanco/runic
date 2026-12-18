defmodule Runic.Runner.AccumulatorRecoveryTest do
  use ExUnit.Case, async: true
  require Runic
  alias Runic.{Runner, Workflow}
  alias Runic.Workflow.{Fact, FactRef, Rehydration}

  setup do
    runner = :"state_recovery_#{System.unique_integer([:positive])}"
    start_supervised!({Runner, name: runner, store: Runic.TestSupport.SnapshotTailStore})
    {mod, state} = Runner.get_store(runner)
    acc = Runic.accumulator(0, fn x, total -> x + total end, name: :total)

    graph =
      Workflow.new()
      |> Workflow.add(acc)
      |> Workflow.add(Runic.step(fn n -> n * 10 end, name: :emit), to: :total)

    completed = graph |> Workflow.react_until_satisfied(2) |> Workflow.react_until_satisfied(3)
    latest = Workflow.latest_state_fact(completed, acc)
    assert latest.value == 5

    [prior] =
      for {_, %Fact{value: 2, ancestry: {producer, _}} = fact} <- completed.graph.vertices,
          producer == acc.hash,
          do: fact

    :ok = mod.save_fact(prior.hash, prior.value, state)
    lean = Rehydration.dehydrate(completed, [prior.hash, latest.hash])
    {:ok, cursor} = mod.append(:state, Workflow.build_log(graph), state)
    :ok = mod.save_snapshot(:state, cursor, Runner.encode_snapshot(lean), state)

    %{
      runner: runner,
      mod: mod,
      state: state,
      acc: acc,
      prior: prior,
      latest: latest,
      graph: completed
    }
  end

  test "latest state remains hot after a downstream consumer has used it", c do
    assert MapSet.member?(Rehydration.classify(c.graph).hot, c.latest.hash)
    {lean, _} = Rehydration.rehydrate(c.graph, {c.mod, c.state})
    assert Workflow.latest_state_fact(lean, c.acc) == c.latest
  end

  for mode <- [:hybrid, :lazy] do
    test "#{mode} restores the current total and leaves historical state cold", c do
      :ok = c.mod.save_fact(c.latest.hash, c.latest.value, c.state)
      owner = self()
      hook = fn s -> send(owner, {:idle, s.persistence}) end

      assert {:ok, _} =
               Runner.resume(c.runner, :state, rehydration: unquote(mode), hooks: [on_idle: hook])

      assert {:ok, {%Fact{value: 5}, %FactRef{}}} =
               Runner.project(c.runner, :state, fn w ->
                 {Workflow.latest_state_fact(w, c.acc), w.graph.vertices[c.prior.hash]}
               end)

      :ok = Runner.run(c.runner, :state, 7)
      assert_receive {:idle, :saved}, 2000

      assert {:ok, %Fact{value: 12}} =
               Runner.project(c.runner, :state, &Workflow.latest_state_fact(&1, c.acc))
    end

    test "#{mode} refuses missing or corrupt current state before starting a Worker", c do
      for value <- [:missing, :corrupt] do
        if value == :corrupt, do: :ok = c.mod.save_fact(c.latest.hash, value, c.state)

        assert {:error, :unresolved_fact} =
                 Runner.resume(c.runner, :state, rehydration: unquote(mode))

        refute Runner.lookup(c.runner, :state)
      end
    end
  end
end
