defmodule Runic.Runner.Store.AppendTest do
  use ExUnit.Case, async: true
  alias Runic.Runner.Store.Append

  test "bounded decision table for stale writers, advanced heads and receipt conflicts" do
    for generation <- 0..2,
        requested <- 0..2,
        head <- [0, 1, 17, 40],
        expected <- [0, 1, 17, 40],
        receipt <- [nil, {"original", 17}, {"different", 17}] do
      actual = %{generation: generation, cursor: head}
      intent = Append.new(%{generation: requested, cursor: expected}, "op")
      result = Append.decide(intent, "original", actual, receipt)

      assert result == :commit ==
               (generation == requested and head == expected and is_nil(receipt))

      assert result == {:ok, 17} == (generation == requested and receipt == {"original", 17})
      assert result == {:error, :stale_generation} == (generation != requested)

      assert result == {:error, :operation_conflict} ==
               (generation == requested and receipt == {"different", 17})

      assert result == {:error, :sequence_mismatch} ==
               (generation == requested and head != expected and is_nil(receipt))
    end
  end

  test "the digest binds position, ordering and multiplicity while the receipt key distinguishes operations" do
    position = %{cursor: 17, generation: 4}
    op = Append.new(position, "a")
    events = [1, 2, 1]
    digest = Append.digest(op, events)
    assert digest == Append.digest(Append.new(position, "b"), events)
    refute digest == Append.digest(op, [1, 1, 2])
    refute digest == Append.digest(op, [1, 2])
    refute digest == Append.digest(%{op | expected_cursor: 18}, events)
    refute digest == Append.digest(%{op | generation: 5}, events)
  end
end
