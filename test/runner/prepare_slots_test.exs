defmodule Runic.Runner.PrepareSlotsTest do
  use ExUnit.Case, async: true
  require Runic
  alias Runic.{Runner, Workflow}

  setup do
    runner = __MODULE__.Host
    start_supervised!({Runner, name: runner})
    %{runner: runner}
  end

  test "refill excludes in-flight occurrences at the same map node and preserves source order", %{
    runner: runner
  } do
    owner = self()

    map =
      Runic.map(
        fn n ->
          send(owner, {:started, n, self()})

          receive do
            :finish -> n
          end
        end,
        name: :held
      )

    collect = Runic.reduce([], fn n, acc -> [n | acc] end, name: :collect, map: :held)
    w = Workflow.new() |> Workflow.add(map) |> Workflow.add(collect, to: :held)

    {:ok, pid} =
      Runner.start_workflow(runner, :map, w,
        prepare_slots: true,
        max_concurrency: 2,
        checkpoint_strategy: :on_complete,
        hooks: [on_idle: fn s -> send(owner, {:done, s.persistence}) end]
      )

    input = [3, 1, 3, 2, 4, 5, 6]
    :ok = Runner.run(runner, :map, input)
    assert_receive {:started, held, first}, 2000
    assert_receive {:started, _, _} = other, 2000
    assert map_size(:sys.get_state(pid).active_tasks) == 2
    send(owner, other)

    remaining =
      for _ <- tl(input) do
        assert_receive {:started, n, worker}, 2000
        refute worker == first
        send(worker, :finish)
        n
      end

    assert Enum.sort([held | remaining]) == Enum.sort(input)
    send(first, :finish)
    assert_receive {:done, :saved}, 2000
    refute_received {:started, _, _}
    {:ok, done} = Runner.get_workflow(runner, :map)
    assert [Enum.reverse(input)] == Workflow.raw_productions(done, :collect)
    assert [] == Workflow.next_runnables(done)
  end

  test "quadrupling a flat join stays below quadratic Worker reductions", %{runner: runner} do
    owner = self()

    cost = fn width ->
      parents =
        for i <- 1..width do
          name = "branch-#{i}"
          Runic.step(fn x -> x + ^i end, name: ^name)
        end

      w =
        Workflow.add(
          Runic.workflow(steps: parents),
          Runic.step(fn xs -> length(xs) end, name: :count),
          to: Enum.map(parents, & &1.name)
        )

      {:ok, pid} =
        Runner.start_workflow(runner, width, w,
          prepare_slots: true,
          max_concurrency: 4,
          checkpoint_strategy: :on_complete,
          hooks: [on_idle: fn s -> send(owner, {:idle, s.id, s.persistence}) end]
        )

      {:reductions, before} = Process.info(pid, :reductions)
      :ok = Runner.run(runner, width, 0)
      assert_receive {:idle, ^width, :saved}, 10_000
      {:reductions, after_run} = Process.info(pid, :reductions)
      assert {:ok, %{count: ^width}} = Runner.get_results(runner, width, components: [:count])
      after_run - before
    end

    cost.(8)
    small = cost.(64)
    assert cost.(256) < small * 9
  end

  test "automatic join receipts omit speculative context and commit once", %{runner: runner} do
    owner = self()

    parents =
      for i <- 1..32 do
        name = "parent-#{i}"
        Runic.step(fn x -> x + ^i end, name: ^name)
      end

    w =
      Workflow.add(Runic.workflow(steps: parents), Runic.step(fn xs -> xs end, name: :all),
        to: Enum.map(parents, & &1.name)
      )

    tap = fn
      %{node: %Workflow.Join{}, context: ctx}, _ -> send(owner, {:arrival, ctx.join_context})
      _, _ -> :ok
    end

    {:ok, _} =
      Runner.start_workflow(runner, :joined, w,
        prepare_slots: true,
        max_concurrency: 4,
        hooks: [on_dispatch: tap]
      )

    {:ok, scope} = Runner.start_execution(runner, :joined, 0)
    assert {:ok, %{quiescent?: true, ready: []}} = Runner.await_execution(runner, :joined, scope)
    for _ <- parents, do: assert_received({:arrival, nil})
    refute_received {:arrival, _}
    {:ok, g} = Runner.get_workflow(runner, :joined)
    assert [Enum.to_list(1..32)] == Workflow.raw_productions(g, :all)
  end

  test "ordering, grouping, manual dispatch and transforms keep their original selection", %{
    runner: runner
  } do
    owner = self()

    transform = fn rs, _ ->
      send(owner, {:choices, length(rs)})
      rs
    end

    w = Runic.workflow(steps: [Runic.step(fn x -> x + 1 end), Runic.step(fn x -> x + 2 end)])

    for {id, opts} <- [
          ordered: [runnable_order: :stable],
          manual: [dispatch_mode: :manual],
          grouping: [scheduler: Runner.Scheduler.FlowBatch],
          transform: [hooks: [transform_runnables: transform]]
        ] do
      {:ok, pid} =
        Runner.start_workflow(runner, id, w, [prepare_slots: true, max_concurrency: 1] ++ opts)

      refute :sys.get_state(pid).prepare_slots
    end

    :ok = Runner.run(runner, :transform, 1)
    assert_receive {:choices, 2}, 2000
  end
end
