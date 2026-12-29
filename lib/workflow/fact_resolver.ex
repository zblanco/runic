defmodule Runic.Workflow.FactResolver do
  @moduledoc """
  Runtime resolver that hydrates `FactRef` structs via a Store adapter.

  Maintains a process-local cache to avoid repeated store round-trips.
  The cache lives in the Worker process memory and is cleared on Worker stop.
  """

  alias Runic.Workflow.{Fact, FactRef}
  alias Runic.{Identity, Workflow}

  defstruct [:store, cache: %{}]

  @type t :: %__MODULE__{
          store: {module(), term()},
          cache: %{optional(term()) => term()}
        }

  @doc "Creates a new FactResolver backed by the given store tuple."
  @spec new({module(), term()}) :: t()
  def new(store), do: %__MODULE__{store: store, cache: %{}}

  @doc """
  Resolves a Fact or FactRef to a full Fact with its value.

  - Full `Fact` structs with a value are returned as-is (passthrough).
  - `FactRef` structs are resolved by checking the cache first, then
    falling back to the store's `load_fact/2`.

  Returns `{:ok, %Fact{}}` or `{:error, reason}`.
  """
  @spec resolve(Fact.t() | FactRef.t(), t()) :: {:ok, Fact.t()} | {:error, term()}
  def resolve(%Fact{value: v} = fact, _resolver) when not is_nil(v), do: {:ok, fact}

  def resolve(%FactRef{hash: h} = ref, %__MODULE__{} = resolver) do
    case Map.get(resolver.cache, h) do
      nil ->
        {mod, st} = resolver.store

        case mod.load_fact(h, st) do
          {:ok, value} -> resolve_value(ref, value)
          {:error, _} = err -> err
        end

      value ->
        resolve_value(ref, value)
    end
  end

  @doc """
  Resolve all references in a single traversal for full recovery.

  Read every occurrence independently. A bounded index into the newly hydrated
  facts can reuse verification of identical plain data within this call. Only
  the finished graph escapes. Missing or invalid rows abort the traversal.
  """
  @spec resolve_all(Workflow.t(), {module(), term()}) ::
          {:ok, Workflow.t()} | {:error, :unresolved_fact}
  def resolve_all(%Workflow{graph: graph} = workflow, store) do
    first = :maps.next(:maps.iterator(graph.vertices))

    with {:ok, vertices} <- resolve_vertices(first, graph.vertices, %{}, store) do
      {:ok, %{workflow | graph: %{graph | vertices: vertices}}}
    end
  end

  # Keep the original traversal separate from the updated vertices. No
  # intermediate list of all vertices or reference hashes is needed.
  defp resolve_vertices(:none, vertices, _, _), do: {:ok, vertices}

  defp resolve_vertices({key, %FactRef{} = ref, rest}, vertices, verified, {mod, state} = store) do
    with true <- function_exported?(mod, :load_fact, 2),
         {:ok, value} <- mod.load_fact(ref.hash, state),
         {:ok, fact, verified} <- verify_row(ref, value, verified) do
      resolve_vertices(:maps.next(rest), Map.put(vertices, key, fact), verified, store)
    else
      _ -> {:error, :unresolved_fact}
    end
  end

  defp resolve_vertices({_, _, rest}, vertices, verified, store) do
    resolve_vertices(:maps.next(rest), vertices, verified, store)
  end

  # One slot per leading digest byte. Collisions only evict a candidate.
  # The prior fact is already in the output graph. Never copy its occurrence
  # metadata or allow an inline fact to populate a slot.
  defp verify_row(
         %FactRef{
           payload_digest:
             %Identity{domain: :payload, digest: <<slot, _::binary-size(31)>>} = digest
         } = ref,
         value,
         verified
       ) do
    case Map.get(verified, slot) do
      %Fact{payload_digest: ^digest, value: ^value} = prior ->
        {:ok, resolved_fact(ref, prior.value), verified}

      _ ->
        verify_miss(ref, value, verified, slot)
    end
  end

  defp verify_row(ref, value, verified), do: verify_miss(ref, value, verified, nil)

  defp verify_miss(ref, value, verified, slot) do
    with {:ok, fact} <- resolve_value(ref, value) do
      if is_integer(slot) and reusable?(value) do
        {:ok, fact, Map.put(verified, slot, fact)}
      else
        {:ok, fact, verified}
      end
    end
  rescue
    Identity.CanonicalError -> {:error, :unresolved_fact}
  end

  # Exact term equality implies identical v1 bytes for this subset. Keep
  # custom projections and signed zero (equal on older OTP) on the verifier.
  defp reusable?(v) when is_atom(v) or is_binary(v) or is_integer(v), do: true
  defp reusable?(v) when is_float(v), do: v != 0.0
  defp reusable?(v) when is_list(v), do: Enum.all?(v, &reusable?/1)

  defp reusable?(v) when is_map(v) and not is_struct(v) do
    :maps.fold(fn k, x, ok -> ok and reusable?(k) and reusable?(x) end, true, v)
  end

  defp reusable?(_), do: false

  @doc "Like `resolve/2` but raises on error."
  @spec resolve!(Fact.t() | FactRef.t(), t()) :: Fact.t()
  def resolve!(fact_or_ref, resolver) do
    {:ok, fact} = resolve(fact_or_ref, resolver)
    fact
  end

  @doc """
  Batch-loads a list of fact hashes into the resolver's cache.

  Hashes already present in the cache are skipped. Returns an updated
  resolver with the newly loaded values in its cache.
  """
  @spec preload(t(), [term()]) :: t()
  def preload(%__MODULE__{} = resolver, fact_hashes) when is_list(fact_hashes) do
    {mod, st} = resolver.store

    loaded =
      Enum.reduce(fact_hashes, resolver.cache, fn hash, cache ->
        if Map.has_key?(cache, hash) do
          cache
        else
          case mod.load_fact(hash, st) do
            {:ok, value} -> Map.put(cache, hash, value)
            {:error, _} -> cache
          end
        end
      end)

    %{resolver | cache: loaded}
  end

  defp resolved_fact(%FactRef{} = ref, value) do
    %Fact{
      id: ref.id,
      content_digest: ref.content_digest,
      payload_digest: ref.payload_digest,
      hash: ref.hash,
      ancestry: ref.ancestry,
      causal_ancestry: ref.causal_ancestry,
      meta: Map.get(ref, :meta, %{}),
      value: value
    }
  end

  defp resolve_value(%FactRef{payload_digest: %Identity{} = digest} = ref, value) do
    payload_document = %{codec: :runic_canonical, schema_version: 1, value: value}

    case Identity.verify(digest, payload_document) do
      :ok -> {:ok, resolved_fact(ref, value)}
      {:error, error} -> {:error, error}
    end
  end

  defp resolve_value(%FactRef{} = ref, value), do: {:ok, resolved_fact(ref, value)}
end
