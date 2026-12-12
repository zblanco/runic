defmodule Runic.Workflow.RunScalingBoundTest do
  # Growth is checked in reductions, so the bounds need no wall-clock threshold.
  use ExUnit.Case, async: true

  alias Runic.Runner
  alias Runic.Workflow
  alias Runic.Workflow.{Call, ChildInvocation, Fact, FactRef, Step}

  # Steps are content addressed, so each one needs its own hash.
  defp step(name, work) do
    Step.new(
      work: work,
      name: name,
      hash: Runic.Identity.digest(:component_definition, {__MODULE__, name})
    )
  end

  # Every step joins the workflow input with its predecessor.
  defp chain(size) do
    workflow =
      Workflow.new()
      |> Workflow.add(step(:input, fn value -> value end))
      |> Workflow.add(step(:s1, fn value -> value + 1 end), to: :input)

    Enum.reduce(2..size//1, workflow, fn index, workflow ->
      Workflow.add(workflow, step(:"s#{index}", fn _input, prior -> prior + 1 end),
        to: [:input, :"s#{index - 1}"]
      )
    end)
  end

  defp fan_in(size) do
    workflow = Workflow.add(Workflow.new(), step(:input, fn value -> value end))

    workflow =
      Enum.reduce(1..size, workflow, fn index, workflow ->
        Workflow.add(workflow, step(:"s#{index}", fn value -> value + 1 end), to: :input)
      end)

    Workflow.add(workflow, step(:collect, fn values -> length(values) end),
      to: Enum.map(1..size, &:"s#{&1}")
    )
  end

  defp reductions(fun) do
    task =
      Task.async(fn ->
        fun.()
        {:reductions, before} = Process.info(self(), :reductions)
        fun.()
        {:reductions, later} = Process.info(self(), :reductions)
        later - before
      end)

    Task.await(task, 60_000)
  end

  # A fourfold size gives a ratio near 4 for linear growth and near 16 for
  # quadratic growth.
  defp growth(build, run) do
    small = build.(60)
    large = build.(240)
    reductions(fn -> run.(large) end) / reductions(fn -> run.(small) end)
  end

  defp walked_depth(_vertices, %{ancestry: nil}), do: 0

  defp walked_depth(vertices, %{ancestry: {_producer, parent}}) do
    case Map.get(vertices, parent) do
      nil -> 1
      fact -> 1 + walked_depth(vertices, fact)
    end
  end

  test "the recorded depth of a fact equals its walked depth" do
    workflow = Workflow.react_until_satisfied(chain(40), 1)
    facts = Workflow.facts(workflow)

    assert length(facts) > 40

    for fact <- facts do
      assert Workflow.ancestry_depth(workflow, fact) ==
               walked_depth(workflow.graph.vertices, fact)
    end
  end

  test "a default production weight does not reset the depth of a custom node" do
    first = step(:first, &Function.identity/1)
    custom = step(:custom, &Function.identity/1)
    last = step(:last, &Function.identity/1)

    workflow =
      Workflow.new()
      |> Workflow.add(first)
      |> Workflow.add(custom, to: :first)
      |> Workflow.add(last, to: :custom)
      |> Workflow.react(1)

    [parent] = Workflow.productions(workflow, :first)
    fact = Fact.new(value: 1, ancestry: {custom.hash, parent.hash})

    workflow =
      workflow
      |> Workflow.log_fact(fact)
      |> Workflow.draw_connection(custom, fact, :produced)
      |> Workflow.mark_runnable_as_ran(custom, parent)
      |> Workflow.prepare_next_runnables(custom, fact)
      |> Workflow.react()

    [child] = Workflow.productions(workflow, :last)
    assert Workflow.ancestry_depth(workflow, fact) == 2
    assert Workflow.ancestry_depth(workflow, child) == 3
  end

  test "an accumulator initial state follows its own ancestry" do
    require Runic
    sum = Runic.accumulator(0, fn x, total -> x + total end, name: :sum)

    workflow =
      Workflow.new()
      |> Workflow.add(step(:first, fn x -> x + 1 end))
      |> Workflow.add(sum, to: :first)
      |> Workflow.react_until_satisfied(9)

    for label <- [:state_initiated, :state_produced] do
      [%{v2: fact}] = Multigraph.out_edges(workflow.graph, sum, by: label)

      assert Workflow.ancestry_depth(workflow, fact) ==
               walked_depth(workflow.graph.vertices, fact)
    end
  end

  test "a fact without a recorded production walks to its nearest recorded ancestor" do
    workflow = Workflow.react_until_satisfied(chain(10), 1)
    [last] = Workflow.productions(workflow, :s10)
    detached = Fact.new(value: :detached, ancestry: {:unknown_producer, last.hash})
    reference = %FactRef{hash: :reference, ancestry: {:unknown_producer, detached.hash}}

    workflow = workflow |> Workflow.log_fact(detached) |> Workflow.log_fact(reference)
    depth = Workflow.ancestry_depth(workflow, last)

    assert Workflow.ancestry_depth(workflow, detached) == depth + 1
    assert Workflow.ancestry_depth(workflow, reference) == depth + 2
    assert Workflow.ancestry_depth(workflow, Fact.new(value: 1, ancestry: {:n, :missing})) == 1
  end

  test "validating many target paths on the same input avoids pairwise comparisons" do
    workflow = Workflow.add(Workflow.new(), step(:input, fn value -> value end))
    target = step(:target, fn value -> value end)

    paths = fn n ->
      for i <- 1..n, do: [from: {:input, :out}, to: :in, target_path: [:payload, i]]
    end

    assert growth(paths, &Workflow.add(workflow, target, connections: &1)) < 6
  end

  test "one-at-a-time dispatch completes a wide join with bounded preparation cost" do
    assert growth(&fan_in/1, fn workflow ->
             completed = workflow |> Workflow.plan_eagerly(1) |> drain_one()
             refute Workflow.is_runnable?(completed)
             assert [count] = Workflow.raw_productions(completed, :collect)
             assert count in [60, 240]
           end) < 7
  end

  defp drain_one(workflow) do
    case Workflow.prepare_one(workflow) do
      {done, []} ->
        done

      {pending, [unit]} ->
        result = Runic.Workflow.Invokable.execute(unit.node, unit)
        drain_one(Workflow.apply_runnable(pending, result))
    end
  end

  test "a run grows linearly with the depth of a joined chain" do
    assert growth(&chain/1, &Workflow.react_until_satisfied(&1, 1)) < 6
  end

  test "an observed run grows linearly with the depth of a joined chain" do
    assert growth(&chain/1, &Workflow.execute(&1, 1)) < 6
  end

  test "an observed run records every activation of a deep chain in its scope" do
    {workflow, execution} = Workflow.execute(chain(40), 1)

    assert execution.quiescent?
    assert Workflow.raw_productions(workflow, :s40) == [41]
    # One per step, and one per join arrival: the input and 39 two-parent joins.
    assert length(execution.outcomes) == 41 + 78
    assert Enum.all?(execution.outcomes, &(&1.kind == :completed))
    assert Enum.map(execution.outcomes, & &1.sequence) == Enum.to_list(1..119)
    assert execution.lineage == %{}
  end

  test "the join count also works with a saved Join that has no count" do
    alias Runic.Workflow.Join

    join = Join.new([:a, :b, :c])
    assert Join.required_count(join) == 3
    legacy = join |> Map.delete(:required_count) |> :erlang.term_to_binary()
    assert Join.required_count(:erlang.binary_to_term(legacy, [:safe])) == 3
  end

  test "an execution scope leaves another input's work out" do
    workflow = chain(5)
    {workflow, first} = Workflow.execute(workflow, 1)
    {_workflow, second} = Workflow.execute(workflow, 10)

    assert length(first.outcomes) == length(second.outcomes)
    assert MapSet.disjoint?(activations(first), activations(second))
  end

  defp activations(execution),
    do: execution.outcomes |> Enum.flat_map(& &1.runnable_ids) |> MapSet.new()

  test "a wide join grows close to linearly with its number of parents" do
    assert growth(&fan_in/1, &Workflow.react_until_satisfied(&1, 1)) < 8
  end

  test "a wide join completes once with every parent in order" do
    workflow = Workflow.react_until_satisfied(fan_in(50), 1)

    assert Workflow.raw_productions(workflow, :collect) == [50]
  end

  test "a snapshot saved before the call-site edge gains it on decode" do
    request =
      step(:request, fn value ->
        ChildInvocation.new(target: step(:target, fn input -> input end), input: value)
      end)

    call = Call.new(request, name: :call)
    workflow = Workflow.add(Workflow.new(), call)

    assert [_site] = Multigraph.edges(workflow.graph, by: :call_site)

    legacy = %{
      workflow
      | graph: Multigraph.delete_edge(workflow.graph, call, call.output, :call_site)
    }

    assert [] = Multigraph.edges(legacy.graph, by: :call_site)
    legacy = Map.delete(legacy, :call_sites_indexed?)
    snapshot = :erlang.term_to_binary({:runic_workflow_snapshot, 1, legacy})
    assert {:ok, restored} = Runner.decode_snapshot(snapshot)
    assert restored.call_sites_indexed?
    assert [_site] = Multigraph.edges(restored.graph, by: :call_site)
  end
end
