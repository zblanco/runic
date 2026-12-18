Code.require_file("graph_cases.exs", __DIR__)

defmodule Runic.Bench.MixedCases do
  @moduledoc "Deterministic overlapping demand for two tenants. Times in microseconds."
  alias Runic.Bench.GraphCases
  alias Runic.Workflow
  @mix ~w(cpu bytes skew short wide skew cpu short)
  @specs %{
    "short" => {:branches, 1, 3, 128, 0},
    "cpu" => {:branches, 8, 2, 128, 5000},
    "skew" => {:branches, 8, 2, 128, {:skew, 5000}},
    "bytes" => {:branches, 8, 1, 65_536, 0},
    "wide" => {:branches, 32, 2, 128, 0}
  }
  @windows [{"quiet", 8, 25}, {"steady", 32, 80}, {"burst", 64, 640}, {"recovery", 24, 40}]

  def schedule do
    {entries, _} =
      Enum.map_reduce(@windows, {0, 0}, fn {window, count, rate}, {offset, base} ->
        batch =
          for i <- 0..(count - 1) do
            shape = Enum.at(@mix, rem(i, length(@mix)))
            tenant = if shape == "short", do: "small", else: "bulk"

            %{
              id: base + i + 1,
              window: window,
              shape: shape,
              tenant: tenant,
              due: offset + div(i * 1_000_000, rate)
            }
          end

        {batch, {offset + div(count * 1_000_000, rate), base + count}}
      end)

    List.flatten(entries)
  end

  def build do
    Map.new(@specs, fn {shape, spec} ->
      {w, [_]} = GraphCases.build(spec)
      {shape, w}
    end)
  end

  def input(id), do: <<id::64, 0::960>>

  # A compact digest over every intermediate output in graph order and
  # the ordered reduction. Do not ship the full graph back to the client.
  def digest(w, shape) do
    [] = Workflow.next_runnables(w)
    {:branches, width, depth, _, _} = Map.fetch!(@specs, shape)
    results = Workflow.raw_productions_by_component(w)

    values =
      for i <- 1..width, j <- 1..depth do
        [value] = Map.fetch!(results, "#{i}.#{j}")
        value
      end

    join = if width > 1, do: Map.fetch!(results, :collect), else: []
    true = length(join) == if(width > 1, do: 1, else: 0)
    hash([values, join])
  end

  defp hash(values), do: Base.encode16(:crypto.hash(:sha256, values))
end
