defmodule Runic.Runner.Store.GroupCommit do
  @moduledoc """
  Optional FIFO for single-writer Store owners. Requests can be conditional
  appends, appends with their immutable facts, or independent fact saves. The owner supplies an atomic
  multi-append returning cursors in input order, and flushes before other calls.
  A repeated stream ID starts a new group. The wait budget starts at admission
  to the owner and excludes mailbox delay and storage time. Zero (default)
  sends a flush marker to the back of the mailbox with no deliberate sleep.
  A positive timer is checked again at admission under continuous traffic.
  Each event or fact counts as a row. Byte estimates use the external term size of
  the encoded request. An indivisible oversized request runs alone.
  """
  defstruct [
    :group_facts,
    :max_rows,
    :max_bytes,
    :max_wait_ms,
    :observer,
    :timer,
    :since,
    pending: [],
    ids: %{},
    rows: 0,
    bytes: 0
  ]

  def new(false), do: nil

  def new(opts) do
    opts =
      Keyword.validate!(opts,
        group_facts: false,
        max_rows: 256,
        max_bytes: 262_144,
        max_wait_ms: 0,
        observer: nil
      )

    unless is_boolean(opts[:group_facts]) and
             Enum.all?([opts[:max_rows], opts[:max_bytes]], &(is_integer(&1) and &1 > 0)) and
             opts[:max_wait_ms] in 0..29_999 and
             (is_nil(opts[:observer]) or is_pid(opts[:observer])) do
      raise ArgumentError, "invalid group commit limits or observer"
    end

    struct!(__MODULE__, opts)
  end

  def enqueue(group, request, from, write) do
    {id, rows} =
      case request do
        {:facts, facts} -> {make_ref(), length(facts)}
        {id, events, _, facts} -> {id, length(events) + length(facts)}
        {id, events, _} -> {id, length(events)}
      end

    bytes = :erlang.external_size(request)

    group =
      if Map.has_key?(group.ids, id) or group.rows + rows > group.max_rows or
           group.bytes + bytes > group.max_bytes or expired?(group) do
        flush(group, write)
      else
        group
      end

    group =
      if group.pending == [] do
        %{group | since: clock(), timer: schedule(group.max_wait_ms)}
      else
        group
      end

    group = %{
      group
      | pending: [{from, request} | group.pending],
        ids: Map.put(group.ids, id, true),
        rows: group.rows + rows,
        bytes: group.bytes + bytes
    }

    if group.rows >= group.max_rows or group.bytes >= group.max_bytes,
      do: flush(group, write),
      else: group
  end

  defp schedule(0) do
    ref = make_ref()
    send(self(), {:timeout, ref, __MODULE__})
    ref
  end

  defp schedule(ms), do: :erlang.start_timer(ms, self(), __MODULE__)

  defp clock, do: System.monotonic_time(:microsecond)
  defp expired?(%{since: nil}), do: false
  defp expired?(%{max_wait_ms: 0}), do: false
  defp expired?(group), do: clock() - group.since >= group.max_wait_ms * 1000

  def timeout(%{timer: ref} = group, ref, write), do: flush(group, write)
  def timeout(group, _, _), do: group

  def flush(nil, _), do: nil
  def flush(%{pending: []} = group, _), do: group

  def flush(group, write) do
    if group.max_wait_ms > 0, do: :erlang.cancel_timer(group.timer, async: true, info: false)
    {callers, requests} = group.pending |> Enum.reverse() |> Enum.unzip()
    wait = clock() - group.since

    {results, split} =
      case write.(requests) do
        {:ok, cursors} when length(cursors) == length(requests) ->
          {Enum.map(cursors, &{:ok, &1}), false}

        {:error, reason} = error ->
          # Only a known pre-publication rejection permits splitting. A storage
          # error can have an unknown outcome. Return it to every participant.
          if length(requests) > 1 and rejected?(reason) do
            results =
              Enum.map(requests, fn request ->
                case write.([request]) do
                  {:ok, [cursor]} -> {:ok, cursor}
                  {:error, _} = error -> error
                end
              end)

            {results, true}
          else
            {List.duplicate(error, length(requests)), false}
          end
      end

    if group.observer do
      send(
        group.observer,
        {__MODULE__, self(),
         %{
           requests: length(requests),
           fact_calls: Enum.count(requests, &match?({:facts, _}, &1)),
           fact_rows:
             Enum.sum(
               Enum.map(requests, fn
                 {:facts, facts} -> length(facts)
                 {_, _, _, facts} -> length(facts)
                 _ -> 0
               end)
             ),
           rows: group.rows,
           bytes: group.bytes,
           wait_us: wait,
           split: split,
           errors: Enum.count(results, &match?({:error, _}, &1))
         }}
      )
    end

    Enum.zip_reduce([callers, requests, results], :ok, fn
      [caller, {:facts, _}, {:ok, :saved}], _ -> GenServer.reply(caller, :ok)
      [caller, _, result], _ -> GenServer.reply(caller, result)
    end)

    %{group | pending: [], ids: %{}, rows: 0, bytes: 0, timer: nil, since: nil}
  end

  @doc """
  Combine independent saves and appends for one owner transaction. Validate
  shared encoded fact keys across callers before handing them to the writer.
  The writer returns one cursor per append. A fact-only call receives :ok.
  """
  def combine(requests, writer) do
    if Enum.all?(requests, &(tuple_size(&1) == 3)) do
      writer.(requests, [])
    else
      combine_facts(requests, writer)
    end
  end

  defp combine_facts(requests, writer) do
    {appends, rows} =
      Enum.reduce(requests, {[], []}, fn
        {:facts, facts}, {ops, acc} -> {ops, facts ++ acc}
        {id, events, op, facts}, {ops, acc} -> {[{id, events, op} | ops], facts ++ acc}
        request, {ops, acc} -> {[request | ops], acc}
      end)

    with {:ok, values} <- Runic.Runner.Store.FactBatch.unique(rows),
         {:ok, cursors} when length(cursors) == length(appends) <-
           writer.(Enum.reverse(appends), Map.to_list(values)) do
      {results, []} =
        Enum.map_reduce(requests, cursors, fn
          {:facts, _}, rest -> {:saved, rest}
          _, [cursor | rest] -> {cursor, rest}
        end)

      {:ok, results}
    end
  end

  defp rejected?({:incompatible_runic_identity_scheme, _}), do: true

  defp rejected?(reason),
    do: reason in [:fact_conflict, :sequence_mismatch, :operation_conflict, :stale_generation]
end
