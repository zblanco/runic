defmodule Runic.Runner.OrderedSlotsTest do
  use ExUnit.Case, async: true
  require Runic

  alias Runic.{Runner, Workflow}
  alias Runic.Workflow.{Fact, Join, Runnable}

  @moduletag capture_log: true

  setup do
    runner = __MODULE__.Host
    start_supervised!({Runner, name: runner})
    %{runner: runner}
  end

  defp held(name, owner) do
    Runic.step(
      fn x ->
        send(owner, {:started, name, x, self()})

        receive do
          :release -> x
          :fail -> raise "failed"
        end
      end,
      name: ^name
    )
  end

  defp start(runner, workflow, opts) do
    owner = self()

    defaults = [
      runnable_order: {:by_input, fn node, _ -> Map.get(node, :name) end},
      prepare_slots: true,
      max_concurrency: 1,
      checkpoint_strategy: :manual,
      on_complete: fn _, _ -> send(owner, :done) end
    ]

    {:ok, worker} = Runner.start_workflow(runner, :test, workflow, Keyword.merge(defaults, opts))
    :ok = Runner.run(runner, :test, 1)
    worker
  end

  test "refills siblings immediately and holds a faster branch's child behind a failing sibling",
       %{runner: runner} do
    owner = self()
    fast = Runic.step(fn x -> x end, name: :a)

    child =
      Runic.step(
        fn x ->
          send(owner, :child)
          x
        end,
        name: :aa
      )

    workflow =
      Runic.workflow(steps: [held(:d, owner), held(:c, owner), held(:b, owner), {fast, [child]}])

    pid = start(runner, workflow, max_concurrency: 2)

    assert_receive {:started, :b, 1, b}, 2000
    assert_receive {:started, :c, 1, c}, 2000
    refute_received :child
    send(c, :release)
    assert_receive {:started, :d, 1, d}, 2000
    send(d, :release)
    send(b, :fail)
    assert_receive :done, 2000
    assert {:ok, %{status: :stopped, active_units: 0}} = Runner.admission_status(runner, :test)
    refute_received :child
    assert is_nil(:sys.get_state(pid).ordered_queue)
  end

  test "a new input can outrank pending siblings while the first task is active", %{
    runner: runner
  } do
    workflow = Runic.workflow(steps: [held(:b, self()), held(:a, self())])

    start(runner, workflow,
      runnable_order: {:by_input, fn node, fact -> {-fact.value, node.name} end}
    )

    assert_receive {:started, :a, 1, first}, 2000
    :ok = Runner.run(runner, :test, 2)
    assert {:ok, %{active_units: 1}} = Runner.admission_status(runner, :test)
    send(first, :release)

    for {name, value} <- [a: 2, b: 2, b: 1] do
      assert_receive {:started, ^name, ^value, task}, 2000
      send(task, :release)
    end

    assert_receive :done, 2000
    refute_received {:started, _, _, _}
  end

  for slots <- [1, 4, 8] do
    test "first failure closes admission before the next refill at concurrency #{slots}", %{
      runner: runner
    } do
      owner = self()
      names = ~w(i h g f e d c b a)
      steps = Enum.map(names, &held(&1, owner))
      active = names |> Enum.reverse() |> Enum.take(unquote(slots))
      hooks = [on_failed: fn r, _, _ -> send(owner, {:failed, r.node.name}) end]
      start(runner, Runic.workflow(steps: steps), max_concurrency: unquote(slots), hooks: hooks)

      tasks =
        for name <- active do
          assert_receive {:started, ^name, 1, pid}, 2000
          {name, pid}
        end

      for {name, pid} <- Enum.reverse(tasks) do
        send(pid, :fail)
        assert_receive {:failed, ^name}, 2000
      end

      assert_receive :done, 2000
      assert {:ok, %{status: :stopped, causes: causes}} = Runner.admission_status(runner, :test)
      assert length(causes) == unquote(slots)
      refute_received {:started, _, _, _}
    end

    test "ranks once and breaks ties by identity with #{slots} slots", %{runner: runner} do
      owner = self()
      steps = for i <- 1..13, do: Runic.step(fn n -> n + ^i end, name: "step-#{i}")
      workflow = Runic.workflow(steps: steps)

      rank = fn node, %Fact{value: 1} ->
        send(owner, {:rank, node.name})
        :tie
      end

      hook = fn r, _ -> send(owner, {:dispatch, Runnable.activation_id(r)}) end

      start(runner, workflow,
        max_concurrency: unquote(slots),
        runnable_order: {:by_input, rank},
        hooks: [on_dispatch: hook]
      )

      assert_receive :done, 2000

      ids =
        for _ <- steps do
          assert_received {:rank, _}
          assert_received {:dispatch, id}
          id
        end

      assert ids == Enum.sort(Enum.uniq(ids))
      refute_received {:rank, _}
      refute_received {:dispatch, _}
    end
  end

  test "inline join arrivals use the coordinator and preserve contribution order", %{
    runner: runner
  } do
    owner = self()
    steps = for i <- 1..8, do: Runic.step(fn x -> x + ^i end, name: "step-#{i}")

    workflow =
      Workflow.add(Runic.workflow(steps: steps), Runic.step(fn xs -> xs end, name: :all),
        to: Enum.map(steps, & &1.name)
      )

    hook = fn
      %{node: %Join{}, context: ctx}, _ -> send(owner, {:arrival, ctx.join_context})
      _, _ -> :ok
    end

    start(runner, workflow, executor: :inline, max_concurrency: 3, hooks: [on_dispatch: hook])
    assert_receive :done, 2000
    for _ <- steps, do: assert_received({:arrival, nil})
    refute_received {:arrival, _}
    {:ok, workflow} = Runner.get_workflow(runner, :test)
    assert [Enum.to_list(2..9)] == Workflow.raw_productions(workflow, :all)
  end

  test "a transform sees every eligible candidate in key order", %{runner: runner} do
    owner = self()
    workflow = Runic.workflow(steps: [Runic.step(& &1, name: :z), Runic.step(& &1, name: :a)])

    transform = fn rs, _ ->
      send(owner, {:choices, Enum.map(rs, & &1.node.name)})
      rs
    end

    start(runner, workflow, hooks: [transform_runnables: transform])
    assert_receive {:choices, [:a, :z]}, 2000
    assert_receive :done, 2000
  end

  test "automatic lazy resume ranks resolved inputs and preserves equal occurrences", %{
    runner: runner
  } do
    owner = self()
    map = Runic.map(fn x -> x end, name: :item)
    collect = Runic.reduce([], fn x, acc -> [x | acc] end, name: :all, map: :item)
    workflow = Workflow.new() |> Workflow.add(map) |> Workflow.add(collect, to: :item)

    {:ok, _} =
      Runner.start_workflow(runner, :map, workflow, dispatch_mode: :manual, executor: :inline)

    :ok = Runner.run(runner, :map, [2, 1, 2])
    :ok = Runner.step(runner, :map)
    :ok = Runner.stop(runner, :map)

    hook = fn
      %{node: %Workflow.Step{}, input_fact: fact}, _ ->
        send(owner, {:item, fact.value, fact.hash})

      _, _ ->
        :ok
    end

    assert {:ok, _} =
             Runner.resume(runner, :map,
               rehydration: :lazy,
               max_concurrency: 1,
               runnable_order: {:by_input, fn _, %Fact{value: x} -> x end},
               prepare_slots: true,
               hooks: [on_dispatch: hook],
               on_complete: fn _, _ -> send(owner, :done) end
             )

    assert_receive :done, 2000

    ids =
      for expected <- [1, 2, 2] do
        assert_received {:item, value, id}
        assert value == expected
        id
      end

    assert length(Enum.uniq(ids)) == 3
    refute_received {:item, _, _}
    {:ok, done} = Runner.get_workflow(runner, :map)
    assert [[2, 1, 2]] == Workflow.raw_productions(done, :all)
  end

  for mode <- [:skip, :defer] do
    test "falls back before a custom #{mode} reducer changes the graph", %{runner: runner} do
      probe = %Runic.Test.DispatchProbe{hash: 1234, owner: self(), mode: unquote(mode)}

      workflow =
        Workflow.new(name: :initial)
        |> Workflow.add_step(probe)
        |> Workflow.add(Runic.step(& &1, name: :ok))

      start(runner, workflow, executor: :inline)
      assert_receive :done, 2000
      assert_received {:prepared, 1234, :initial}
      refute_received {:prepared, _, _}
      assert {:ok, %{name: unquote(mode)} = result} = Runner.get_workflow(runner, :test)
      assert [1] == Workflow.raw_productions(result, :ok)
    end
  end

  test "an inline policy skip discards the plan and suppresses only its own child", %{
    runner: runner
  } do
    owner = self()
    bad = Runic.step(fn _ -> raise "skip me" end, name: :a)
    other = Runic.step(fn x -> x end, name: :b)
    child = Runic.step(fn _ -> send(owner, :unexpected) end, name: :child)

    workflow =
      Runic.workflow(steps: [{bad, [child]}, other])
      |> Workflow.set_scheduler_policies([{:a, %{on_failure: :skip}}])

    start(runner, workflow, executor: :inline)
    assert_receive :done, 2000
    refute_received :unexpected
    {:ok, done} = Runner.get_workflow(runner, :test)
    assert [1] == Workflow.raw_productions(done, :b)
  end
end
