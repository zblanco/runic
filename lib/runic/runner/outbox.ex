defmodule Runic.Runner.Outbox do
  @moduledoc """
  Deliver commands emitted by a durable workflow, outside its Worker.

  The workflow is the outbox. Its saved state must project a list of unique
  `{effect_id, immutable_request}` pairs until a deterministic acknowledgement
  input consumes their IDs. IDs are nonempty binaries, never reused within a
  workflow generation. A caller must own the workflow, its journal and the
  tenant namespace. Serialize deletion and replacement against delivery.

  `drain/4` pins one Worker, runs the supplied dispatcher in the caller, and
  feeds the ordered `{effect_id, terminal_value}` pairs back through `:ack`.
  A changed head, busy Worker, timeout or persistence error is not success.
  Resume the workflow and drain again with the same scope and journal. An
  unknown external outcome needs evidence and `Command.resolve/4` first.
  Use `pending/3` to discover keys. Keep the journal across workflow restarts.

  Only use an event-sourced workflow with replayable pending state. The caller
  schedules recovery and must not also dispatch the same effects directly.
  """
  alias Runic.Runner
  alias Runic.Runner.Command

  def pending(runner, workflow_id, opts) do
    with {:ok, pid} <- worker(runner, workflow_id),
         {:ok, _, effects} <- read(pid, workflow_id, opts) do
      {:ok, effects}
    end
  end

  def drain(runner, workflow_id, journal, opts) do
    invoke = Keyword.fetch!(opts, :dispatch)
    ack = Keyword.fetch!(opts, :ack)

    with {:ok, pid} <- worker(runner, workflow_id),
         {:ok, position, effects} <- read(pid, workflow_id, opts),
         {:ok, replies} <- deliver(journal, effects, invoke),
         :ok <- acknowledge(pid, workflow_id, position, replies, ack, opts) do
      {:ok,
       Enum.zip_with(effects, replies, fn effect, {_, result} ->
         Map.put(effect, :result, result)
       end)}
    end
  end

  defp worker(runner, id) do
    case Runner.lookup(runner, id) do
      nil -> {:error, :not_found}
      pid -> {:ok, pid}
    end
  end

  defp read(pid, id, opts) do
    scope = Keyword.fetch!(opts, :scope)
    project = Keyword.fetch!(opts, :project)

    with {:ok, position, pairs} <- call(pid, {:project_saved, project}, opts) do
      if is_binary(scope) and scope != "" and valid?(pairs) do
        effects =
          for {effect, request} <- pairs do
            key =
              :erlang.term_to_binary({:runic_outbox_v1, scope, id, position.generation, effect}, [
                :deterministic
              ])

            %{id: effect, key: key, request: request}
          end

        {:ok, position, effects}
      else
        {:error, :invalid_outbox}
      end
    end
  end

  defp valid?(pairs) do
    is_list(pairs) and Enum.all?(pairs, &match?({id, _} when is_binary(id) and id != "", &1)) and
      MapSet.size(MapSet.new(pairs, &elem(&1, 0))) == length(pairs)
  end

  defp deliver(journal, effects, invoke) do
    Enum.reduce_while(effects, {:ok, []}, fn effect, {:ok, acc} ->
      with :ok <- Command.admit(journal, effect.key, effect.request),
           {:ok, value} <- Command.execute(journal, effect.key, invoke) do
        {:cont, {:ok, [{effect.id, value} | acc]}}
      else
        {:error, reason} -> {:halt, {:error, {:command, effect.id, reason}}}
      end
    end)
    |> case do
      {:ok, results} -> {:ok, Enum.reverse(results)}
      error -> error
    end
  end

  defp acknowledge(_, _, _, [], _, _), do: :ok

  defp acknowledge(pid, id, position, replies, ack, opts) do
    ids = MapSet.new(replies, &elem(&1, 0))

    with :ok <- call(pid, {:outbox_ack, position, ack.(replies)}, opts) do
      deadline = System.monotonic_time(:millisecond) + Keyword.get(opts, :timeout, 5000)
      await(pid, id, position, ids, opts, deadline)
    end
  end

  defp await(pid, id, pos, ids, opts, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      {:error, :outbox_timeout}
    else
      case read(pid, id, Keyword.put(opts, :timeout, remaining)) do
        {:ok, next, effects} ->
          if next.generation == pos.generation and next.cursor > pos.cursor and
               Enum.all?(effects, &(not MapSet.member?(ids, &1.id))) do
            :ok
          else
            {:error, :acknowledgement_missing}
          end

        {:error, :busy} ->
          Process.sleep(5)
          await(pid, id, pos, ids, opts, deadline)

        error ->
          error
      end
    end
  end

  defp call(pid, message, opts) do
    GenServer.call(pid, message, Keyword.get(opts, :timeout, 5000))
  catch
    :exit, {:timeout, _} -> {:error, :outbox_timeout}
    :exit, _ -> {:error, :worker_unavailable}
  end
end
