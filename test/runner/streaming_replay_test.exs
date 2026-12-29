defmodule Runic.Runner.StreamingReplayTest do
  use ExUnit.Case, async: true

  alias Runic.{Runner, Workflow}

  test "full journal and snapshot tail replay release their streams on the first invalid event" do
    runner = __MODULE__.Host
    start_supervised!({Runner, name: runner, store: __MODULE__})

    for id <- [:journal, :tail], mode <- [:full, :lazy, :hybrid] do
      assert_raise FunctionClauseError, fn -> Runner.resume(runner, id, rehydration: mode) end
      assert_received {:closed, ^id}
      assert {:error, :not_found} = Runner.run(runner, id, :input)
    end
  end

  # Read-only fixture. A second read fails even if the caller subsequently
  # discards the page. Check which stream entry point actually ran.
  def init_store(_), do: {:ok, :fixture}
  def append(_, _, _), do: flunk("unexpected write")
  def save_snapshot(_, _, _, _), do: flunk("unexpected snapshot publication")
  def load_snapshot(:journal, :fixture), do: {:error, :not_found}
  def load_snapshot(:tail, :fixture), do: {:ok, {7, Runner.encode_snapshot(Workflow.new())}}
  def stream(:journal, :fixture), do: pages(:journal)
  def stream(:tail, :fixture, after_cursor: 7), do: pages(:tail)

  defp pages(id) do
    stream =
      Stream.resource(
        fn -> :first end,
        fn
          :first -> {[:invalid_event], :second}
          :second -> flunk("requested a page after the first invalid event")
        end,
        fn _ -> send(self(), {:closed, id}) end
      )

    {:ok, stream}
  end
end
