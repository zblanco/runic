defmodule Runic.Workflow.ReplayError do
  @moduledoc """
  Raised when a replay event addresses a missing or ambiguous node.
  Check the build history and snapshot boundary before retrying recovery.
  """
  defexception [:event, :node_hash, reason: :unknown_replay_node]

  @impl true
  def message(%{event: event, node_hash: hash, reason: reason}) do
    "cannot replay #{inspect(event)} with #{inspect(reason)} for #{inspect(hash)}. " <>
      "Check the original definition, producer identities and snapshot boundary."
  end
end
