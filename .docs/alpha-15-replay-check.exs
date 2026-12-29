# Run in separate writer and reader VMs as described in alpha-15-release-plan.md.
# Only use a trusted, freshly generated fixture. Workflow replay evaluates closures.
defmodule Runic.ReleaseReplayCheck do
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

  defp pipeline(scale) do
    Workflow.new()
    |> Workflow.add(Runic.map(fn n -> n * ^scale end, name: :mul))
    |> Workflow.add(
      Runic.reduce(0, fn n, acc -> acc + n * ^scale end, map: :mul, name: :sum),
      to: :mul
    )
  end

  defp history(w), do: Workflow.build_log(w) ++ Enum.reverse(w.uncommitted_events)

  def run(["write", path]) do
    original = Workflow.new() |> Workflow.add(gate(:left, 1))
    pair = Workflow.add(original, gate(:right, 2))

    results =
      for n <- [1, 2], do: pair |> Workflow.react_until_satisfied(n) |> Workflow.raw_productions()

    IO.inspect(results, label: "Live pair, expected [[:left], [:right]]")

    pending = original |> Workflow.enable_event_emission() |> Workflow.react(1)
    [_] = Workflow.next_runnables(pending)
    complete = Workflow.react_until_satisfied(pending)
    [:left] = Workflow.raw_productions(complete)

    total =
      pipeline(2) |> Workflow.enable_event_emission() |> Workflow.react_until_satisfied([1, 2])

    [12] = Workflow.raw_productions(total, :sum)

    logs = [pending: history(pending), complete: history(complete), total: history(total)]
    File.write!(path, :erlang.term_to_binary(logs), [:exclusive])

    # Export a trusted reference from the original compiler. The build log
    # alone lacks this information. These patterns cover only this fixture.
    rule = Workflow.get_component!(original, :left)
    map = Workflow.get_component!(total, :mul)
    reduce = Workflow.get_component!(total, :sum)
    [fan] = Multigraph.out_neighbors(map.pipeline.graph, Workflow.root())
    [step] = Multigraph.out_neighbors(map.pipeline.graph, fan)

    ids = %{
      {rule.name, rule.hash} => %{condition: rule.condition_hash, reaction: rule.reaction_hash},
      {map.name, map.hash} => %{fan_out: fan.hash, step: step.hash, name: step.name},
      {reduce.name, reduce.hash} => %{fan_in: reduce.fan_in.hash}
    }

    File.write!(path <> ".ids", :erlang.term_to_binary(ids), [:exclusive])
  end

  def run(["read", path]) do
    [pending: pending, complete: complete, total: total] =
      path |> File.read!() |> :erlang.binary_to_term()

    checks = [
      check(:pending, pending, {1, [:left]}),
      check(:complete, complete, {0, [:left]}),
      check(:total, total, {0, [12]})
    ]

    unless Enum.all?(checks), do: System.halt(1)
  end

  defp check(kind, log, expected) do
    restored = Workflow.from_events(log)

    result =
      case kind do
        :pending -> restored |> Workflow.react_until_satisfied() |> Workflow.raw_productions()
        :complete -> Workflow.raw_productions(restored)
        :total -> Workflow.raw_productions(restored, :sum)
      end

    actual = {length(Workflow.next_runnables(restored)), result}
    IO.inspect({kind, expected, actual}, charlists: :as_lists)
    actual == expected
  rescue
    e ->
      IO.inspect({kind, :error, e.__struct__})
      false
  end
end

Runic.ReleaseReplayCheck.run(System.argv())
