defmodule Runic.TestSupport.ReceiptStore do
  @moduledoc false
  @behaviour Runic.Runner.Store
  alias Runic.TestSupport.FailingStore

  defdelegate init_store(opts), to: FailingStore
  defdelegate load(id, agent), to: FailingStore
  defdelegate save(id, log, agent), to: FailingStore
  defdelegate append(id, events, agent), to: FailingStore
  defdelegate stream(id, agent), to: FailingStore

  def position(id, agent) do
    {:ok, %{generation: 0, cursor: Map.get(FailingStore.data(agent).cursors, id, 0)}}
  end

  # This test double commits to a non-unit cursor and loses the first reply
  # when armed. It records every attempt separately from accepted events.
  def append_once(id, events, intent, agent) do
    Agent.get_and_update(agent, fn data ->
      key = {id, intent.operation_id}
      receipts = Map.get(data, :receipts, %{})
      data = %{data | calls: data.calls ++ [{:attempt, intent, events}]}
      head = Map.get(data.cursors, id, 0)

      case Map.get(receipts, key) do
        {^intent, ^events, cursor} ->
          {{:ok, cursor}, data}

        nil when head == intent.expected_cursor ->
          cursor = head + 10 * length(events)

          next =
            data
            |> put_in([:cursors, id], cursor)
            |> Map.update!(:events, &Map.update(&1, id, events, fn prior -> prior ++ events end))
            |> Map.put(:receipts, Map.put(receipts, key, {intent, events, cursor}))
            |> Map.put(:failures, %{})

          if data.failures[:drop_reply],
            do: {{:error, :outcome_unknown}, next},
            else: {{:ok, cursor}, next}

        _ ->
          {{:error, :invalid_retry}, data}
      end
    end)
  end
end
