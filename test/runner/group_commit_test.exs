defmodule Runic.Runner.GroupCommitTest do
  use ExUnit.Case, async: true
  alias Runic.Runner.Store.{Append, GroupCommit}

  defp request(id, events \\ [:event]) do
    {id, events, Append.new(%{generation: 0, cursor: 0})}
  end

  defp write(requests) do
    send(self(), {:write, Enum.map(requests, &elem(&1, 0))})
    {:ok, Enum.map(requests, fn {_, events, _} -> length(events) end)}
  end

  defp add(g, req), do: GroupCommit.enqueue(g, req, {self(), elem(req, 0)}, &write/1)

  test "disabled by default in owners, rejects invalid budgets" do
    assert GroupCommit.new(false) == nil

    for bad <- [
          [max_rows: 0],
          [max_bytes: -1],
          [max_wait_ms: 30_000],
          [observer: :name],
          [max_row: 1]
        ] do
      assert_raise ArgumentError, fn -> GroupCommit.new(bad) end
    end
  end

  test "a row cap counts events, an indivisible oversize request travels alone" do
    g = GroupCommit.new(max_rows: 3, max_wait_ms: 1000)
    g = add(g, request(:a, [1, 2]))
    refute_received {:write, _}
    g = add(g, request(:b))
    assert_received {:write, [:a, :b]}
    assert_received {:a, {:ok, 2}}
    assert_received {:b, {:ok, 1}}
    g = add(g, request(:c))
    g = add(g, request(:d, [1, 2, 3, 4]))
    assert_received {:write, [:c]}
    assert_received {:write, [:d]}
    assert g.pending == []
  end

  test "a mailbox marker drains the current cohort without a timer" do
    g = GroupCommit.new([]) |> add(request(:a)) |> add(request(:b))
    assert_received {:timeout, ref, GroupCommit}
    assert ref == g.timer
    assert [] = GroupCommit.timeout(g, ref, &write/1).pending
    assert_received {:write, [:a, :b]}
    refute_received {:timeout, _, GroupCommit}
  end

  test "byte cap, stale timer and current timer" do
    a = request(:a)
    b = request(:b)
    cap = :erlang.external_size(a) + :erlang.external_size(b) - 1
    g = GroupCommit.new(max_bytes: cap, max_wait_ms: 1000) |> add(a)
    old = g.timer
    g = add(g, b)
    assert_received {:write, [:a]}
    assert ^g = GroupCommit.timeout(g, old, &write/1)
    refute_received {:b, _}
    g = GroupCommit.timeout(g, g.timer, &write/1)
    assert_received {:write, [:b]}
    assert_received {:b, {:ok, 1}}
    assert [] = add(g, request(:big, [:binary.copy("x", cap)])).pending
    assert_received {:write, [:big]}
  end

  test "a due group closes even if the owner has not dequeued its timer" do
    g = GroupCommit.new(max_wait_ms: 1000) |> add(request(:a))
    g = add(%{g | since: g.since - 1_000_000}, request(:b))
    assert_received {:write, [:a]}
    refute_received {:b, _}
    GroupCommit.flush(g, &write/1)
    assert_received {:write, [:b]}
  end

  test "no reply before storage returns and no split on uncertain publication" do
    g = GroupCommit.new(max_wait_ms: 1000) |> add(request(:a)) |> add(request(:b))

    GroupCommit.flush(g, fn [_, _] ->
      refute_received {:a, _}
      refute_received {:b, _}
      {:error, :outcome_unknown}
    end)

    assert_received {:a, {:error, :outcome_unknown}}
    assert_received {:b, {:error, :outcome_unknown}}
  end
end
