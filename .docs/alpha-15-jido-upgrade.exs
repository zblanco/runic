# Run from a disposable Jido checkout with MIX_ENV=test mix run <script> write|read <new directory>.
# Use two separate VMs and the same Jido revision. Only read trusted local fixtures.
defmodule ReleaseCheck.Repo do
  use Ecto.Repo, otp_app: :jido, adapter: Ecto.Adapters.SQLite3, log: false
end

defmodule ReleaseCheck.Visit do
  use Jido.Action, name: "release_visit"

  @impl true
  def run(%{branch: branch}, _) do
    File.write!(Application.fetch_env!(:jido, :release_visits), branch <> "\n", [:append])
    {:ok, %{branch: branch}}
  end
end

defmodule ReleaseCheck.Flow do
  use Jido.Flow, name: "release_approval"

  flow do
    step("left", action: ReleaseCheck.Visit, params: %{branch: "left"})
    step("right", action: ReleaseCheck.Visit, params: %{branch: "right"})
    await("review", event: "release.approved", needs: ["left", "right"])
    output(result("review"))
  end
end

alias Jido.Durable
alias ReleaseCheck.Repo
[phase, dir] = System.argv()
expected = %{"write" => "0.1.0-alpha.14", "read" => "0.1.0-alpha.15"}
true = to_string(Application.spec(:runic, :vsn)) == Map.fetch!(expected, phase)
if phase == "write", do: File.mkdir!(dir)
{:ok, _} = Repo.start_link(database: Path.join(dir, "workflow.db"), pool_size: 1)

if phase == "write" do
  Repo.query!(
    "CREATE TABLE jido_persistence_records (key BLOB PRIMARY KEY, value BLOB NOT NULL, write_token BLOB NOT NULL)"
  )
end

for layout <- [:packed, :separate] do
  instance = if layout == :packed, do: ReleasePacked, else: ReleaseSeparate
  path = Path.join(dir, Atom.to_string(layout))
  visits = path <> ".visits"
  Application.put_env(:jido, :release_visits, visits)
  persistence = [store: {Jido.Persistence.Ecto, repo: Repo}, direct_execution_layout: layout]

  {:ok, _} =
    Jido.start_link(name: instance, namespace: Atom.to_string(instance), persistence: persistence)

  case phase do
    "write" ->
      input = Jido.Signal.new!("release.start", %{}, source: "/upgrade")

      {:ok, %{state: :waiting, ref: ref, waits: [%{id: wait}]}} =
        Durable.start(instance, ReleaseCheck.Flow, input)

      File.write!(path, :erlang.term_to_binary({ref, wait}), [:exclusive])

    "read" ->
      {ref, wait} = path |> File.read!() |> :erlang.binary_to_term()
      signal = Jido.Signal.new!("release.approved", %{value: 42}, source: "/upgrade")

      for _ <- 1..2 do
        {:ok, %{state: :completed}} = Durable.signal(instance, ref, wait, signal)
        {:ok, %{value: 42}} = Durable.result(instance, ref)
      end
  end

  ["left", "right"] = visits |> File.read!() |> String.split() |> Enum.sort()
  IO.inspect({phase, layout, :ok})
end
