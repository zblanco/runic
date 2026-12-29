defmodule Runic.Bench.GraphCases do
  @moduledoc "Deterministic graph fixtures with independent completion checks."
  require Runic
  alias Runic.Workflow

  def build({:map, size}) do
    w =
      Workflow.new()
      |> Workflow.add(Runic.map(fn n -> 2 * n end, name: :double))
      |> Workflow.add(Runic.reduce(0, fn n, acc -> n + acc end, map: :double, name: :sum),
        to: :double
      )

    {w, [Enum.to_list(1..size)]}
  end

  def build({:state, size}) do
    machine =
      Runic.state_machine(
        name: :counter,
        init: 0,
        reducer: fn n, acc -> n + acc end,
        reactors: [even: fn state when rem(state, 2) == 0 -> {:even, state} end]
      )

    {Workflow.add(Workflow.new(), machine), Enum.to_list(1..size)}
  end

  def build({:branches, width, depth, bytes, rounds}) do
    w =
      Enum.reduce(1..width, Workflow.new(), fn i, w ->
        Enum.reduce(1..depth, w, fn j, w ->
          name = "#{i}.#{j}"

          step =
            Runic.step(
              fn input -> Runic.Bench.GraphCases.work(input, ^i, ^j, ^bytes, ^rounds) end,
              name: ^name
            )

          Workflow.add(w, step, if(j == 1, do: [], else: [to: "#{i}.#{j - 1}"]))
        end)
      end)

    w =
      if width == 1 do
        w
      else
        parents = Enum.map(1..width, &"#{&1}.#{depth}")

        Workflow.add(
          w,
          Runic.step(fn values -> :crypto.hash(:sha256, values) end, name: :collect),
          to: parents
        )
      end

    {w, [:binary.copy(<<0>>, bytes)]}
  end

  # Keep the aggregate hash count of eight uniform branches. Concentrate
  # the work on one branch so a barrier must wait for its straggler.
  def work(input, i, j, bytes, {:skew, rounds}) do
    work(input, i, j, bytes, if(i == 1, do: 8 * rounds, else: 0))
  end

  def work(<<prev::64, _::binary>>, i, j, bytes, rounds) do
    tag = <<prev + i + j::64, i::32, j::32>>
    hash = Enum.reduce(1..rounds//1, tag, fn _, v -> :crypto.hash(:sha256, v) end)
    tag <> hash <> :binary.copy(<<0>>, bytes - 16 - byte_size(hash))
  end

  def check(w, spec) do
    [] = Workflow.next_runnables(w)
    validate(w, spec)
  end

  def check(w, {:branches, _, _, _, _} = spec, input) do
    [] = Workflow.next_runnables(w)
    check_branches(w, spec, input)
  end

  defp validate(w, {:branches, _, _, bytes, _} = spec) do
    check_branches(w, spec, :binary.copy(<<0>>, bytes))
  end

  defp validate(w, {:map, n}) do
    expected = n * (n + 1)
    [^expected] = Workflow.raw_productions(w, :sum)
    true = Enum.sort(Workflow.raw_productions(w, :double)) == Enum.map(1..n, &(2 * &1))
    expected
  end

  defp validate(w, {:state, n}) do
    sums = for i <- 1..n, do: div(i * (i + 1), 2)
    even = for i <- sums, rem(i, 2) == 0, do: {:even, i}
    true = Enum.sort(Workflow.raw_productions(w)) == Enum.sort([0 | sums ++ even])
    List.last(sums)
  end

  defp check_branches(w, {:branches, width, depth, bytes, rounds}, input) do
    results = Workflow.raw_productions_by_component(w)

    tails =
      for i <- 1..width do
        Enum.reduce(1..depth, input, fn j, prior ->
          value = work(prior, i, j, bytes, rounds)
          [^value] = Map.fetch!(results, "#{i}.#{j}")
          value
        end)
      end

    if width > 1 do
      expected = :crypto.hash(:sha256, tails)
      [^expected] = results.collect
    end

    :crypto.hash(:sha256, tails)
  end
end
