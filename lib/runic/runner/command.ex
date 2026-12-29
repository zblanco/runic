defmodule Runic.Runner.Command do
  @moduledoc """
  Durable admission and result reconciliation for one external action.

  Use a dedicated, receipt-capable Store with a single authority and fresh
  streams starting at generation and cursor zero. Pass `{store_module, state}`
  from `init_store/1`. Choose a stable binary key per logical action, scoped
  by tenant, workflow generation and activation. Keep it across Worker death.
  Never recycle keys or delete the journal while redelivery is possible.

  The journal records the request, a unique dispatch attempt and a terminal
  result. Use trusted serializable values or artifact references. Keep
  credentials and large payloads outside the journal. The dispatch function
  receives the stored request and attempt token, and must return
  `{:ok, terminal_value}` or `{:error, reason}`. Encode definite business
  failures as terminal values. An error or caller death leaves an unresolved
  attempt. No lease expiry or automatic retry can invoke that action again.

  Use `status/2` and `resolve/4` with independently verified evidence to
  settle an outstanding attempt. The caller owns authorization, command
  discovery and reconciliation. This journal does not atomically commit a
  workflow checkpoint or an external provider operation.
  """

  alias Runic.Runner.Store
  alias Runic.Runner.Store.Append

  @enforce_keys [:phase, :value]
  defstruct [:phase, :value]

  @type journal :: {module(), Store.state()}
  @type key :: nonempty_binary()
  @type attempt :: binary()
  @type status :: {:admitted, term()} | {:pending, attempt()} | {:completed, attempt(), term()}

  @doc "Persist an immutable request. Redelivery of the same key and input is safe."
  @spec admit(journal(), key(), term()) :: :ok | {:error, term()}
  def admit(journal, key, request) do
    with {:ok, stream} <- stream(journal, key),
         {:ok, _} <- append(stream, 0, :admitted, request) do
      :ok
    end
  end

  @doc "Read the recorded disposition without dispatching."
  @spec status(journal(), key()) :: {:ok, status()} | {:error, term()}
  def status(journal, key) do
    with {:ok, stream} <- stream(journal, key),
         {:ok, _, status} <- read(stream) do
      {:ok, status}
    end
  end

  @doc "Dispatch an admitted request once or return the durable result on replay."
  @spec execute(journal(), key(), (term(), attempt() -> {:ok, term()} | {:error, term()})) ::
          {:ok, term()} | {:error, term()}
  def execute(journal, key, invoke) when is_function(invoke, 2) do
    with {:ok, stream} <- stream(journal, key),
         {:ok, cursor, status} <- read(stream) do
      case status do
        {:completed, _, result} -> {:ok, result}
        {:pending, attempt} -> {:error, {:outcome_unknown, attempt}}
        {:admitted, request} -> dispatch(stream, cursor, request, invoke)
      end
    end
  end

  defp dispatch(stream, cursor, request, invoke) do
    attempt = :crypto.strong_rand_bytes(16)

    # Each contender has a different payload under the same claim operation.
    # A receipt conflict is never permission to dispatch.
    with {:ok, claimed} <- append(stream, cursor, :pending, attempt) do
      case invoke.(request, attempt) do
        {:ok, result} -> finish(stream, claimed, attempt, result)
        {:error, reason} -> {:error, {:dispatch_failed, attempt, reason}}
        _ -> {:error, {:invalid_dispatch_reply, attempt}}
      end
    end
  end

  @doc "Record a verified result for a specific pending attempt. Reject competing outcomes."
  @spec resolve(journal(), key(), attempt(), term()) :: {:ok, term()} | {:error, term()}
  def resolve(journal, key, attempt, result) do
    with {:ok, stream} <- stream(journal, key),
         {:ok, cursor, status} <- read(stream) do
      case status do
        {:pending, ^attempt} -> finish(stream, cursor, attempt, result)
        {:completed, ^attempt, ^result} -> {:ok, result}
        {:completed, ^attempt, _} -> {:error, :operation_conflict}
        _ -> {:error, :invalid_attempt}
      end
    end
  end

  defp finish(stream, cursor, attempt, result) do
    with {:ok, _} <- append(stream, cursor, :completed, {attempt, result}) do
      {:ok, result}
    end
  end

  defp stream({mod, state}, key) when is_binary(key) and byte_size(key) > 0 do
    if Code.ensure_loaded?(mod) and function_exported?(mod, :append_once, 4) and
         function_exported?(mod, :position, 2) and
         Store.supports_stream_options?(mod) do
      id = "command-v1-" <> Base.url_encode64(:crypto.hash(:sha256, key), padding: false)
      {:ok, {mod, id, Store.for_workflow(mod, id, state)}}
    else
      {:error, :unsupported_store}
    end
  end

  defp stream(_, _), do: {:error, :invalid_command_key}

  defp append({mod, id, state}, cursor, phase, value) do
    op = Append.new(%{generation: 0, cursor: cursor}, Atom.to_string(phase))
    mod.append_once(id, [%__MODULE__{phase: phase, value: value}], op, state)
  end

  defp read({mod, id, state}) do
    with {:ok, %{generation: 0, cursor: cursor}} <- mod.position(id, state),
         {:ok, events} <- mod.stream(id, state, limit: 4) do
      case Enum.to_list(events) do
        [%__MODULE__{phase: :admitted, value: request}] ->
          {:ok, cursor, {:admitted, request}}

        [%__MODULE__{phase: :admitted}, %__MODULE__{phase: :pending, value: attempt}] ->
          {:ok, cursor, {:pending, attempt}}

        [
          %__MODULE__{phase: :admitted},
          %__MODULE__{phase: :pending, value: attempt},
          %__MODULE__{phase: :completed, value: {attempt, result}}
        ] ->
          {:ok, cursor, {:completed, attempt, result}}

        _ ->
          {:error, :invalid_command_history}
      end
    else
      {:ok, %{generation: _}} -> {:error, :stale_generation}
      {:error, _} = error -> error
    end
  end
end
