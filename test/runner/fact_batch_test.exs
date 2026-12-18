defmodule Runic.Runner.FactBatchTest do
  use ExUnit.Case, async: true
  alias Runic.Runner.Store.FactBatch

  test "a consumer stopping at the row limit does not read the rest" do
    pairs =
      Stream.map(1..1000, fn i ->
        assert i <= 64
        {i, i}
      end)

    assert Enum.take(FactBatch.stream(pairs), 1) == [for(i <- 1..64, do: {i, i})]
    assert Enum.to_list(FactBatch.stream([])) == []
  end

  test "mixed sizes preserve order across the byte limit and isolate oversized values" do
    pair = {1, :binary.copy("x", 131_072)}
    big = {:big, :binary.copy("x", 262_144)}
    rows = [pair, pair, big, big, {nil, nil}, {1.0, false}]
    groups = Enum.to_list(FactBatch.stream(rows))
    assert Enum.map(groups, &length/1) == [1, 1, 1, 1, 2]
    assert Enum.concat(groups) == rows
    assert Enum.all?(groups, &match?({:ok, _}, FactBatch.validate(&1)))
  end
end
