defmodule Runic.Alpha14ReplayTest do
  use ExUnit.Case, async: true
  alias Runic.{Runner, Workflow}
  alias Runic.Workflow.{ComponentAdded, ReplayError}

  # Trusted ETF from the alpha.14 writer in .docs/alpha-15-replay-check.exs.
  # Keep the missing keys on the original structs during deserialization.
  @fixture Path.join(__DIR__, "fixtures/alpha14/captured.etf")

  setup do
    logs = @fixture |> File.read!() |> :erlang.binary_to_term()
    ids = (@fixture <> ".ids") |> File.read!() |> :erlang.binary_to_term()
    %{logs: logs, ids: ids}
  end

  test "unmatched alpha.14 producers stop replay before dispatch in all modes", %{logs: logs} do
    runner = :"legacy_replay_#{System.unique_integer([:positive])}"
    start_supervised!({Runner, name: runner, store: Runic.TestSupport.SnapshotTailStore})
    {store, state} = Runner.get_store(runner)

    for {name, events} <- logs do
      refute Map.has_key?(hd(events), :node_ids)
      error = assert_raise ReplayError, fn -> Workflow.from_events(events) end
      {:ok, _} = store.append(name, events, state)

      for mode <- [:full, :hybrid, :lazy] do
        assert Runner.resume(runner, name, rehydration: mode) ==
                 {:error, {:unknown_replay_node, error.event, error.node_hash}}

        assert Runner.lookup(runner, name) == nil
      end
    end
  end

  test "exact producer IDs from the original compiler recover the recorded work", %{
    logs: logs,
    ids: ids
  } do
    for {kind, events} <- logs do
      repaired =
        Stream.map(events, fn
          %ComponentAdded{name: name, hash: hash} = event ->
            Map.put(event, :node_ids, Map.fetch!(ids, {name, hash}))

          event ->
            event
        end)

      restored = Workflow.from_events(repaired)

      case kind do
        :pending ->
          assert [_] = Workflow.next_runnables(restored)

          assert restored |> Workflow.react_until_satisfied() |> Workflow.raw_productions() == [
                   :left
                 ]

        :complete ->
          assert [] == Workflow.next_runnables(restored)
          assert Workflow.raw_productions(restored) == [:left]

        :total ->
          assert [] == Workflow.next_runnables(restored)
          assert Workflow.raw_productions(restored, :sum) == [12]
      end
    end
  end
end
