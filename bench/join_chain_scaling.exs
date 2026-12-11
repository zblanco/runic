# Measures how one run grows with workflow size, for the shapes a compiled
# dataflow produces: every step joins the workflow input with its predecessor.
#
#     mix run bench/join_chain_scaling.exs
#
# The exponent is the log-log slope between the smallest and largest size.
# Near 1 is linear growth and near 2 is quadratic. Reductions are steadier
# than wall time.

alias Runic.Workflow

defmodule JoinChainScaling do
  # Steps are content addressed, so each one needs its own hash.
  defp step(name, work) do
    Runic.Workflow.Step.new(
      work: work,
      name: name,
      hash: Runic.Identity.digest(:component_definition, {__MODULE__, name})
    )
  end

  def chain(size) do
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

  def fan_in(size) do
    workflow = Workflow.add(Workflow.new(), step(:input, fn value -> value end))

    workflow =
      Enum.reduce(1..size, workflow, fn index, workflow ->
        Workflow.add(workflow, step(:"s#{index}", fn value -> value + 1 end), to: :input)
      end)

    Workflow.add(workflow, step(:collect, fn values -> length(values) end),
      to: Enum.map(1..size, &:"s#{&1}")
    )
  end

  def validate!(workflow, size, run) do
    workflow =
      case run.(workflow) do
        {%Workflow{} = workflow, _execution} -> workflow
        %Workflow{} = workflow -> workflow
      end

    expected = map_size(workflow.components)

    produced =
      workflow
      |> Workflow.productions_by_component()
      |> Enum.count(fn {_, facts} -> facts != [] end)

    unless produced == expected and expected > size do
      raise "expected #{expected} components to produce, got #{produced}"
    end
  end

  def measure(workflow, run) do
    for _ <- 1..2, do: run.(workflow)

    samples =
      for _ <- 1..5 do
        :erlang.garbage_collect()
        before = elem(:erlang.statistics(:reductions), 0)
        {elapsed, _} = :timer.tc(fn -> run.(workflow) end)
        {elapsed, elem(:erlang.statistics(:reductions), 0) - before}
      end

    {samples |> Enum.map(&elem(&1, 0)) |> Enum.sort() |> Enum.at(2),
     samples |> Enum.map(&elem(&1, 1)) |> Enum.sort() |> Enum.at(2)}
  end

  def exponent([{size, first} | _] = points) do
    {last_size, last} = List.last(points)
    Float.round(:math.log(last / first) / :math.log(last_size / size), 2)
  end

  def report(name, sizes, build, run) do
    points =
      for size <- sizes do
        workflow = build.(size)
        validate!(workflow, size, run)
        {size, measure(workflow, run)}
      end

    IO.puts(
      "#{name}: time^#{exponent(Enum.map(points, fn {s, {t, _}} -> {s, t} end))} " <>
        "reductions^#{exponent(Enum.map(points, fn {s, {_, r}} -> {s, r} end))}"
    )

    for {size, {elapsed, reductions}} <- points do
      IO.puts("  #{size}: #{Float.round(elapsed / 1000, 1)} ms, #{reductions} reductions")
    end
  end
end

react = &Workflow.react_until_satisfied(&1, 1)
execute = &Workflow.execute(&1, 1)

JoinChainScaling.report(
  "chain react_until_satisfied",
  [50, 100, 200, 400],
  &JoinChainScaling.chain/1,
  react
)

JoinChainScaling.report("chain execute", [50, 100, 200, 400], &JoinChainScaling.chain/1, execute)

JoinChainScaling.report(
  "fan-in execute",
  [64, 128, 256, 512],
  &JoinChainScaling.fan_in/1,
  execute
)
