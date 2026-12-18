defmodule Runic.Runner.Store.Append do
  @moduledoc """
  Immutable identity of one ordered append. Scope the operation ID to a
  workflow and its generation. Reuse this value for every retry of that
  intent, even when the original acknowledgement was lost.

  A caller crossing process boundaries must retain or derive the original
  operation ID and position. The Worker holds its intent while alive.
  """
  @enforce_keys [:operation_id, :generation, :expected_cursor]
  defstruct @enforce_keys

  @type position :: %{generation: non_neg_integer(), cursor: non_neg_integer()}
  @type t :: %__MODULE__{
          operation_id: binary(),
          generation: non_neg_integer(),
          expected_cursor: non_neg_integer()
        }

  @spec new(position(), binary()) :: t()
  def new(%{generation: generation, cursor: cursor}, id \\ :crypto.strong_rand_bytes(16))
      when is_integer(generation) and generation >= 0 and is_integer(cursor) and cursor >= 0 and
             is_binary(id) and byte_size(id) > 0 do
    %__MODULE__{generation: generation, expected_cursor: cursor, operation_id: id}
  end

  @doc "Digest of immutable intent, excluding timestamps assigned by the adapter."
  def digest(%__MODULE__{} = op, events) do
    :crypto.hash(
      :sha256,
      :erlang.term_to_binary({1, op.generation, op.expected_cursor, events}, [:deterministic])
    )
  end

  @doc "Check the generation before looking up receipts, then compare the head."
  def decide(%__MODULE__{generation: gen}, _digest, %{generation: other}, _receipt)
      when gen != other,
      do: {:error, :stale_generation}

  def decide(%__MODULE__{}, digest, _position, {digest, cursor}), do: {:ok, cursor}
  def decide(%__MODULE__{}, _digest, _position, {_, _}), do: {:error, :operation_conflict}

  def decide(%__MODULE__{expected_cursor: head}, _digest, %{cursor: head}, nil), do: :commit
  def decide(%__MODULE__{}, _digest, _position, nil), do: {:error, :sequence_mismatch}
end
