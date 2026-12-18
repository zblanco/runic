defmodule Runic.Workflow.FullResolutionTest do
  use ExUnit.Case, async: true

  alias Runic.Workflow
  alias Runic.Workflow.{Fact, FactRef, FactResolver, Facts}

  # Each occurrence comes back as a separately decoded term.
  def load_fact(hash, rows) do
    send(self(), {:read, hash})

    case Map.fetch(rows, hash) do
      {:ok, value} -> {:ok, value |> :erlang.term_to_binary() |> :erlang.binary_to_term()}
      :error -> {:error, :not_found}
    end
  end

  defp graph(vertices) do
    workflow = Workflow.new()
    %{workflow | graph: %{workflow.graph | vertices: vertices}}
  end

  defp fixture(values) do
    facts =
      values
      |> Enum.with_index(1)
      |> Map.new(fn {value, i} ->
        fact = Fact.new(value: value, ancestry: {i, i + 1}, meta: %{index: i})
        {fact.hash, fact}
      end)

    refs = Map.new(facts, fn {id, fact} -> {id, Facts.to_ref(fact)} end)
    rows = Map.new(facts, fn {id, fact} -> {id, fact.value} end)
    {graph(refs), rows, facts}
  end

  defp resolve(graph, rows), do: FactResolver.resolve_all(graph, {__MODULE__, rows})

  test "identical bodies share storage without collapsing distinct occurrence metadata" do
    value = %{history: [%{"cost" => 2.5, "body" => String.duplicate("x", 8000)}]}
    {wf, rows, expected} = fixture([value, value])
    assert {:ok, restored} = resolve(wf, rows)
    assert restored.graph.vertices === expected
    [a, b] = Map.values(restored.graph.vertices)
    refute a.id == b.id
    assert :erts_debug.same(a.value, b.value)
    assert_receive {:read, first}
    assert_receive {:read, second}
    refute first == second
    refute_received {:read, _}

    assert {:error, :unresolved_fact} = resolve(wf, Map.delete(rows, second))
    assert {:error, :unresolved_fact} = resolve(wf, Map.put(rows, second, :wrong))
    assert {:error, :unresolved_fact} = resolve(wf, Map.put(rows, second, self()))
    assert {:ok, _} = resolve(wf, rows)
  end

  test "numeric equality and signed zero cannot conceal a changed nested payload" do
    for {original, corrupt} <- [{1, 1.0}, {1.0, 1}, {0.0, -0.0}, {-0.0, 0.0}] do
      value = [%{"number" => original}]
      {wf, rows, _} = fixture([value, value])
      assert {:ok, _} = resolve(wf, rows)
      assert_receive {:read, _}
      assert_receive {:read, second}

      assert {:error, :unresolved_fact} =
               resolve(wf, Map.put(rows, second, [%{"number" => corrupt}]))

      assert_receive {:read, _}
      assert_receive {:read, ^second}
    end
  end

  test "a digest with the same slot and value but a different suffix must be verified" do
    {wf, rows, _} = fixture([%{v: 42}, %{v: 42}])
    {_, _, rest} = :maps.next(:maps.iterator(wf.graph.vertices))
    {key, ref, _} = :maps.next(rest)
    <<prefix::binary-size(31), last>> = ref.payload_digest.digest
    wrong = %{ref.payload_digest | digest: <<prefix::binary, Bitwise.bxor(last, 1)>>}
    vertices = Map.put(wf.graph.vertices, key, %{ref | payload_digest: wrong})
    assert {:error, :unresolved_fact} = resolve(graph(vertices), rows)
  end

  test "legacy references and inline vertices never supply verification for another row" do
    typed = Fact.new(value: :right, hash: 2) |> Facts.to_ref()
    legacy = Map.delete(%FactRef{hash: 1}, :meta)
    inline = Fact.new(value: :untouched)
    wf = graph(%{1 => legacy, 2 => typed, 3 => inline})
    assert {:error, :unresolved_fact} = resolve(wf, %{1 => :wrong, 2 => :wrong})
    assert {:ok, restored} = resolve(wf, %{1 => nil, 2 => :right})
    assert %Fact{value: nil, meta: %{}} = restored.graph.vertices[1]
    assert restored.graph.vertices[3] === inline
    refute_received {:read, 3}
  end

  test "generated repeated and unique values agree with independent resolution across evictions" do
    values =
      for i <- 1..1200 do
        case rem(i, 5) do
          0 -> %{index: i, body: [Integer.to_string(i)]}
          1 -> %{index: rem(i, 33), body: [nil, 3.75, "same"]}
          2 -> [i, {i, :tuple}]
          3 -> %{identity: Runic.Identity.digest(:payload, rem(i, 7))}
          4 -> nil
        end
      end

    {wf, rows, facts} = fixture(values)
    resolver = FactResolver.new({__MODULE__, rows})

    expected =
      Map.new(wf.graph.vertices, fn {key, ref} -> {key, FactResolver.resolve!(ref, resolver)} end)

    assert {:ok, restored} = resolve(wf, rows)
    assert restored.graph.vertices === expected
    assert expected === facts
  end
end
