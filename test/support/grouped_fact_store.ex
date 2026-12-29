defmodule Runic.TestSupport.GroupedFactStore do
  @moduledoc false
  alias Runic.TestSupport.{FailingStore, ReceiptStore}

  defdelegate init_store(opts), to: FailingStore
  defdelegate save(id, log, agent), to: FailingStore
  defdelegate load(id, agent), to: FailingStore
  defdelegate append(id, events, agent), to: FailingStore
  defdelegate stream(id, agent), to: FailingStore
  defdelegate position(id, agent), to: ReceiptStore
  defdelegate append_once(id, events, op, agent), to: ReceiptStore
  defdelegate load_fact(key, agent), to: FailingStore
  defdelegate save_payload(key, bytes, agent), to: FailingStore
  defdelegate load_payload(key, agent), to: FailingStore

  def save_fact(_, _, _), do: raise("unexpected single write after a batch failure")

  def save_facts(rows, agent) do
    Agent.get_and_update(agent, fn data ->
      groups = Map.get(data, :groups, [])
      {:ok, values} = Runic.Runner.Store.FactBatch.validate(rows)

      updated =
        Map.merge(data.facts, values, fn _, left, right ->
          true = left === right
          left
        end)

      next = data |> Map.put(:groups, [rows | groups]) |> Map.put(:facts, updated)

      if length(groups) == 1 and data.failures[:lose_group] do
        {{:error, :outcome_unknown}, next}
      else
        {:ok, next}
      end
    end)
  end
end
