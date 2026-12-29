defmodule Runic.Workflow.Rule do
  alias Runic.Workflow
  alias Runic.Closure

  defstruct name: nil,
            arity: nil,
            workflow: nil,
            closure: nil,
            legacy_node_ids: nil,
            condition_hash: nil,
            reaction_hash: nil,
            hash: nil,
            inputs: nil,
            outputs: nil,
            condition_refs: []

  @typedoc """
  A rule.

  The `condition_refs` field carries compile-time condition reference markers
  that need to be resolved at connect-time. Each entry is a `{ref_name, target_hash}`
  tuple where `target_hash` is the hash of the node (Conjunction or reaction Step)
  that the resolved condition should wire to.
  """
  @type t() :: %__MODULE__{
          name: String.t(),
          arity: arity(),
          workflow: Workflow.t(),
          hash: Runic.Identity.t() | integer() | binary(),
          legacy_node_ids: map() | nil,
          condition_hash: Runic.Identity.t() | integer() | binary(),
          reaction_hash: Runic.Identity.t() | integer() | binary(),
          closure: Closure.t() | nil,
          condition_refs: [{atom(), term()}]
        }

  def new(opts \\ []) do
    struct!(__MODULE__, opts)
  end

  # The same factory can produce rules with identical syntax but different
  # bindings. Scope internal vertices as well as the public component.
  @doc false
  def scope_nodes(rule) do
    legacy = %{condition: rule.condition_hash, reaction: rule.reaction_hash}

    ids = %{
      condition:
        rule.condition_hash && Workflow.Components.fact_hash({:rule_condition, rule.hash}),
      reaction: Workflow.Components.fact_hash({:rule_reaction, rule.hash})
    }

    put_node_ids(%{rule | legacy_node_ids: legacy}, ids)
  end

  @doc false
  def put_node_ids(%{condition_hash: c, reaction_hash: r} = rule, %{condition: c, reaction: r}),
    do: rule

  def put_node_ids(rule, ids) do
    nodes = rule.workflow.graph.vertices
    reaction = %{Map.fetch!(nodes, rule.reaction_hash) | hash: ids.reaction}
    replacements = %{rule.reaction_hash => reaction}

    replacements =
      if rule.condition_hash do
        condition = %{Map.fetch!(nodes, rule.condition_hash) | hash: ids.condition}
        Map.put(replacements, rule.condition_hash, condition)
      else
        replacements
      end

    graph = Workflow.Private.restore_pipeline_nodes(rule.workflow.graph, replacements)

    %{
      rule
      | workflow: %{rule.workflow | graph: graph},
        condition_hash: ids.condition,
        reaction_hash: ids.reaction
    }
  end

  @spec check(Runic.Workflow.Rule.t(), any) :: boolean
  @doc """
  Checks a rule's left hand side.
  """
  def check(%__MODULE__{} = rule, input) do
    rule
    |> Runic.transmute()
    |> Workflow.plan_eagerly(input)
    |> Workflow.is_runnable?()
  end

  @spec run(Runic.Workflow.Rule.t(), any) :: any
  @doc """
  Evaluates a rule, checking its left hand side, then evaluating the right.
  """
  def run(%__MODULE__{} = rule, input) do
    rule
    |> Runic.transmute()
    |> Workflow.plan_eagerly(input)
    |> Workflow.react()
    |> Workflow.raw_productions()
    |> List.first()
    |> case do
      nil -> {:error, :no_conditions_satisfied}
      result_otherwise -> result_otherwise
    end
  end
end
