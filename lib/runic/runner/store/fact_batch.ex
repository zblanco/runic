defmodule Runic.Runner.Store.FactBatch do
  @moduledoc """
  Ordered, bounded groups of occurrence IDs and fact values. The byte budget
  sums external term sizes of pairs, before adapter encoding. An indivisible
  fact larger than the budget travels alone. No value is serialized here.
  """

  alias Runic.Workflow.Events.FactProduced
  @rows 64
  @bytes 256 * 1024

  @doc "Lazily group pairs. The source may be a one-shot enumerable."
  def stream(pairs) do
    Stream.chunk_while(pairs, {[], 0, 0}, &add/2, fn
      {[], _, _} = acc -> {:cont, acc}
      {pending, _, _} -> {:cont, Enum.reverse(pending), {[], 0, 0}}
    end)
  end

  defp add(pair, {pending, count, bytes}) do
    size = :erlang.external_size(pair)

    cond do
      count > 0 and bytes + size > @bytes ->
        {:cont, Enum.reverse(pending), {[pair], 1, size}}

      count + 1 == @rows or bytes + size >= @bytes ->
        {:cont, Enum.reverse([pair | pending]), {[], 0, 0}}

      true ->
        {:cont, {[pair | pending], count + 1, bytes + size}}
    end
  end

  @doc "Extract a single bounded immutable set or defer to streaming fact writes."
  def extract(events) do
    result =
      Enum.reduce_while(events, {[], 0, 0}, fn
        %FactProduced{hash: id, value: value}, {acc, count, bytes} ->
          pair = {id, value}
          total = bytes + :erlang.external_size(pair)

          if count == @rows or total > @bytes,
            do: {:halt, :separate},
            else: {:cont, {[pair | acc], count + 1, total}}

        _, acc ->
          {:cont, acc}
      end)

    case result do
      {[_ | _] = pairs, _, _} ->
        with {:ok, values} <- unique(pairs, %{}), do: {:ok, strip_values(events), values}

      _ ->
        :separate
    end
  end

  @doc false
  def strip_values(events) do
    Enum.map(events, fn
      %FactProduced{} = e -> %{e | value: nil}
      other -> other
    end)
  end

  @doc "Check direct adapter calls and reject conflicting IDs before a write."
  def validate(pairs) when is_list(pairs) do
    case Enum.take(stream(pairs), 2) do
      [group] -> unique(group, %{})
      _ -> {:error, :invalid_fact_batch}
    end
  end

  def validate(_), do: {:error, :invalid_fact_batch}

  @doc false
  def unique(rows), do: unique(rows, %{})

  defp unique([], values), do: {:ok, values}

  defp unique([{key, value} | rest], values) do
    case values do
      %{^key => ^value} -> unique(rest, values)
      %{^key => _} -> {:error, :fact_conflict}
      _ -> unique(rest, Map.put(values, key, value))
    end
  end

  defp unique(_, _), do: {:error, :invalid_fact_batch}
end
