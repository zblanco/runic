defprotocol Runic.Component do
  @moduledoc """
  Protocol defining how Runic components compose together and connect within workflows.

  The `Component` protocol supports extension of modeling new component types that can be
  added and connected with other components in Runic workflows. It provides introspection
  capabilities for components (sub-components, inputs, outputs) and connection semantics
  for workflow composition.

  ## Protocol Functions

  | Function | Purpose |
  |----------|---------|
  | `connectable?/2` | Check if a component can be connected to another |
  | `connect/3` | Connect this component to a parent in a workflow |
  | `source/1` | Returns the source AST for building/serializing the component |
  | `hash/1` | Returns the content-addressable hash of the component |
  | `inputs/1` | Returns the nimble_options schema for component inputs |
  | `outputs/1` | Returns the nimble_options schema for component outputs |

  ## Built-in Implementations

  | Component Type | Description |
  |----------------|-------------|
  | `Runic.Workflow.Step` | Single transformation function |
  | `Runic.Workflow.Rule` | Conditional logic with condition and reaction |
  | `Runic.Workflow.Map` | Fan-out transformation over enumerables |
  | `Runic.Workflow.Reduce` | Fan-in aggregation |
  | `Runic.Workflow.Accumulator` | Stateful reducer across invocations |
  | `Runic.Workflow.StateMachine` | Stateful reducer with reactive conditions |
  | `Runic.Workflow` | Workflows themselves are components |
  | `Tuple` | Pipeline syntax `{parent, [children]}` |

  ## Type Compatibility

  The `Component` protocol includes type compatibility checking via an internal
  `TypeCompatibility` helper module. This enables schema-based
  validation when connecting components:

      # Type compatibility checks
      TypeCompatibility.types_compatible?(:any, :integer)  # => true
      TypeCompatibility.types_compatible?(:string, :integer)  # => false

      # Port compatibility for connecting components
      producer_outputs = [out: [type: {:list, :integer}]]
      consumer_inputs = [in: [type: {:list, :any}]]
      TypeCompatibility.ports_compatible?(producer_outputs, consumer_inputs)  # => {:ok, :inferred}

  ## Usage

      require Runic

      step = Runic.step(fn x -> x * 2 end, name: :double)
      rule = Runic.rule(fn x when x > 10 -> :large end, name: :classify)

      # Introspection
      Runic.Component.hash(step)  # => content-addressable hash
      Runic.Component.source(step)  # => AST representation

      # Compatibility checking
      Runic.Component.connectable?(step, rule)  # => true

      # Connection (typically done via Workflow.add/3)
      workflow = Runic.Workflow.new()
        |> Runic.Workflow.add(step)
        |> Runic.Workflow.add(rule, to: :double)

  ## Implementing Custom Component

      defmodule MyApp.CustomComponent do
        defstruct [:hash, :name, :config]
      end

      defimpl Runic.Component, for: MyApp.CustomComponent do
        alias Runic.Workflow

        def connectable?(_component, _other), do: true

        def connect(component, to, workflow) do
          workflow
          |> Workflow.add_step(to, some_internal_step(component))
          |> Workflow.register_component(component)
        end

        def source(component) do
          quote do
            MyApp.CustomComponent.new(name: unquote(component.name))
          end
        end

        def hash(component), do: component.hash

        def inputs(_component), do: [in: [type: :any, doc: "Input value"]]

        def outputs(_component), do: [out: [type: :any, doc: "Output value"]]
      end

  See the [Protocols Guide](protocols.html) for more details and examples.
  """

  # @doc """
  # Get a sub component of a component by name.
  # """
  # def get_component(component, sub_component_name)

  # @doc """
  # Get the sub component from the workflow by name.
  # """
  # def get_component(component, workflow, sub_component_name)

  # @doc """
  # List all connectable sub-components of a component.
  # """
  # def components(component)

  # @doc """
  # List compatible sub-components with the other component.
  # """
  # def connectables(component, other_component)

  @doc """
  Check if a component can be connected to another component.
  """
  def connectable?(component, other_component)

  def connect(component, to, workflow)

  @doc """
  Returns the source AST for building a component.
  """
  def source(component)

  def hash(component)

  @doc """
  Returns port contract for component inputs.
  Each entry is a named port with options like :type, :doc, :cardinality, :required.
  """
  def inputs(component)

  @doc """
  Returns port contract for component outputs.
  Each entry is a named port with options like :type, :doc, :cardinality.
  """
  def outputs(component)

  # def remove(component, workflow)
end

# Helper for computing dataflow paths (flow edges only)
defmodule Runic.Component.FlowPath do
  @moduledoc false

  @doc """
  Returns the shortest path between two nodes following only :flow edges.
  This is used to track all steps in the map-reduce dataflow path.
  """
  def flow_path(graph, from, to) do
    graph
    |> Multigraph.edges(by: :flow)
    |> Enum.reduce(Multigraph.new(type: :directed), fn edge, g ->
      Multigraph.add_edge(g, edge.v1, edge.v2)
    end)
    |> Multigraph.get_shortest_path(from, to) || []
  end
end

# Type compatibility helper functions for Component protocol
defmodule Runic.Component.TypeCompatibility do
  @moduledoc false

  def types_compatible?(producer_type, consumer_type) do
    case {producer_type, consumer_type} do
      # Any type is compatible with anything
      {:any, _} ->
        true

      {_, :any} ->
        true

      # Exact type match
      {same, same} ->
        true

      # Lists are compatible if their element types are compatible
      {{:list, producer_elem}, {:list, consumer_elem}} ->
        types_compatible?(producer_elem, consumer_elem)

      # One_of types - check if there's overlap or compatibility
      {{:one_of, producer_opts}, {:one_of, consumer_opts}} ->
        # If any option in producer matches any option in consumer
        Enum.any?(producer_opts, fn p_opt ->
          Enum.any?(consumer_opts, fn c_opt -> types_compatible?(p_opt, c_opt) end)
        end)

      # One_of producer can match a specific consumer type
      {{:one_of, producer_opts}, consumer_type} ->
        Enum.any?(producer_opts, fn opt -> types_compatible?(opt, consumer_type) end)

      # Specific producer type can match one_of consumer
      {producer_type, {:one_of, consumer_opts}} ->
        Enum.any?(consumer_opts, fn opt -> types_compatible?(producer_type, opt) end)

      # Default to false for unhandled cases
      _ ->
        false
    end
  end

  def ports_compatible?(producer_outputs, consumer_inputs) do
    case {length(producer_outputs), length(consumer_inputs)} do
      # Single port on each side — infer connection regardless of names
      {1, 1} ->
        [{_p_name, p_schema}] = producer_outputs
        [{_c_name, c_schema}] = consumer_inputs
        p_type = Keyword.get(p_schema, :type, :any)
        c_type = Keyword.get(c_schema, :type, :any)

        if types_compatible?(p_type, c_type) do
          {:ok, :inferred}
        else
          {:error, [{:type_mismatch, p_type, c_type}]}
        end

      # Single consumer port — infer from any compatible producer output
      {_, 1} ->
        [{_c_name, c_schema}] = consumer_inputs
        c_type = Keyword.get(c_schema, :type, :any)

        if Enum.any?(producer_outputs, fn {_p_name, p_schema} ->
             types_compatible?(Keyword.get(p_schema, :type, :any), c_type)
           end) do
          {:ok, :inferred}
        else
          producer_types =
            Enum.map(producer_outputs, fn {name, schema} ->
              {name, Keyword.get(schema, :type, :any)}
            end)

          {:error, [{:type_mismatch, producer_types, c_type}]}
        end

      # Multi-port — match by name
      _ ->
        errors =
          consumer_inputs
          |> Enum.filter(fn {_name, schema} ->
            Keyword.get(schema, :required, true)
          end)
          |> Enum.reject(fn {c_name, c_schema} ->
            case Keyword.fetch(producer_outputs, c_name) do
              {:ok, p_schema} ->
                types_compatible?(
                  Keyword.get(p_schema, :type, :any),
                  Keyword.get(c_schema, :type, :any)
                )

              :error ->
                false
            end
          end)
          |> Enum.map(fn {c_name, c_schema} ->
            {:unmatched_port, c_name, Keyword.get(c_schema, :type, :any)}
          end)

        if Enum.empty?(errors), do: {:ok, :matched}, else: {:error, errors}
    end
  end

  def schemas_compatible?(producer_outputs, consumer_inputs) do
    case ports_compatible?(producer_outputs, consumer_inputs) do
      {:ok, _} -> true
      {:error, _} -> false
    end
  end
end

defimpl Runic.Component, for: Runic.Workflow.Map do
  alias Runic.Workflow
  alias Runic.Workflow.Root
  alias Runic.Workflow.Step
  # alias Runic.Workflow.Join

  def connect(
        %Runic.Workflow.Map{
          pipeline: pipeline_workflow
        } = map,
        to,
        %Workflow{} = workflow
      ) do
    if Enum.any?(
         Multigraph.vertices(pipeline_workflow.graph),
         &is_struct(&1, Runic.Workflow.Call)
       ),
       do:
         raise(
           ArgumentError,
           "Call inside Map requires a collection instance contract; connect Call outside Map with public workflow ports"
         )

    fan_out_step =
      pipeline_workflow.graph
      |> Multigraph.out_neighbors(Workflow.root())
      |> List.first()

    wrk =
      workflow
      |> Workflow.add_step(to, fan_out_step)
      |> Workflow.register_component(map)
      |> Workflow.draw_connection(map, fan_out_step, :component_of, properties: %{kind: :fan_out})

    %Workflow{} =
      wrk =
      pipeline_workflow.graph
      |> Multigraph.edges()
      |> Enum.reduce(wrk, fn
        %{v1: %Root{}, v2: _fan_out}, %Workflow{} = wrk ->
          wrk

        %{v1: v1, v2: %Step{} = step, label: :flow}, %Workflow{} = wrk ->
          wrk =
            wrk
            |> Workflow.add_step(v1, step)
            |> Workflow.register_component(step)
            |> Workflow.draw_connection(step, step, :component_of, properties: %{kind: :step})

          # Edge enumeration may visit a parent before its outgoing edges.
          if is_leaf?(pipeline_workflow.graph, step) do
            Workflow.draw_connection(wrk, map, step, :component_of, properties: %{kind: :leaf})
          else
            wrk
          end

        # %{v1: %Runic.Workflow.FanOut{} = fan_out, v2: %Runic.Workflow.Map{} = nested_map} = edge, wrk ->

        #   Workflow.add(wrk, nested_map, to: fan_out.hash)

        %{v1: _v1, v2: %Runic.Workflow.Map{} = nested_map} = edge, %Workflow{} = wrk ->
          wrk = Map.put(wrk, :graph, Multigraph.add_edge(wrk.graph, edge))

          # Get the nested map's fan_out step
          nested_fan_out_step =
            nested_map.pipeline.graph
            |> Multigraph.out_neighbors(Workflow.root())
            |> List.first()

          wrk
          |> Workflow.register_component(nested_map)
          |> Workflow.draw_connection(nested_map, nested_fan_out_step, :component_of,
            properties: %{kind: :fan_out}
          )

        %{v1: _, v2: _} = edge, %Workflow{} = wrk ->
          # for non-components such as joins, just add the edge
          %Workflow{wrk | graph: Multigraph.add_edge(wrk.graph, edge)}
      end)

    %Workflow{
      wrk
      | mapped: %{
          workflow.mapped
          | mapped_paths:
              MapSet.union(workflow.mapped.mapped_paths, map.pipeline.mapped.mapped_paths)
        },
        # The map closure reconstructs its entire pipeline. Its private build
        # events can refer to internal parents absent from the outer graph.
        components: Map.merge(wrk.components, map.pipeline.components)
    }
  end

  defp is_leaf?(g, v), do: g |> Multigraph.out_edges(v, by: :flow) |> Enum.count() == 0

  def get_component(%Runic.Workflow.Map{components: components}, sub_component_name) do
    Map.get(components, sub_component_name)
  end

  def get_component(
        %Runic.Workflow.Map{} = map,
        %Workflow{} = workflow,
        kind
      ) do
    case workflow.graph
         |> Multigraph.out_edges(Map.get(workflow.graph.vertices, map.hash), by: :component_of)
         |> Enum.find(fn edge -> edge.properties[:kind] == kind end) do
      %{v2: component} -> component
      nil -> nil
    end
  end

  def connectables(%Runic.Workflow.Map{} = map, other_component) do
    # Filter components based on compatibility
    map
    |> components()
    |> Enum.filter(fn {_name, component} ->
      connectable?(component, other_component)
    end)
  end

  def components(%Runic.Workflow.Map{components: components}) do
    Keyword.new(components)
  end

  def connectable?(component, other_component) do
    # Use schema-based compatibility checking
    producer_outputs = outputs(component)
    consumer_inputs = Runic.Component.inputs(other_component)

    Runic.Component.TypeCompatibility.schemas_compatible?(producer_outputs, consumer_inputs)
  end

  def source(%Runic.Workflow.Map{closure: %Runic.Closure{} = closure}) do
    closure.source
  end

  def source(%Runic.Workflow.Map{closure: nil}) do
    nil
  end

  def hash(map) do
    map.hash
  end

  def inputs(%Runic.Workflow.Map{inputs: nil}) do
    [
      items: [
        type: :any,
        cardinality: :many,
        doc: "Collection to be processed by the map pipeline"
      ]
    ]
  end

  def inputs(%Runic.Workflow.Map{inputs: user_inputs}) do
    user_inputs
  end

  def outputs(%Runic.Workflow.Map{outputs: nil}) do
    [
      out: [
        type: :any,
        cardinality: :many,
        doc: "Processed items from the map operation"
      ]
    ]
  end

  def outputs(%Runic.Workflow.Map{outputs: user_outputs}) do
    user_outputs
  end

  # def remove(%Runic.Workflow.Map{pipeline: map_wrk} = map, workflow) do
  #   # for vertices in the map workflow, remove them but only if they're not also involved in separate components

  #   map_wrk.graph
  #   |> Multigraph.vertices()
  #   |> Enum.reduce(workflow, fn vertex, wrk ->
  #     case Multigraph.out_edges(wrk.graph, vertex) do

  #     end
  #   end)
  # end
end

defimpl Runic.Component, for: Runic.Workflow.Reduce do
  alias Runic.Workflow
  alias Runic.Component.FlowPath

  def connect(reduce, %Runic.Workflow.Map{} = map, workflow) do
    map_leaf = Workflow.get_component!(workflow, {map.name, :leaf}) |> List.first()

    if is_nil(map_leaf) do
      raise ArgumentError,
            "Cannot connect reduce to map #{map.name} because it has no leaf component. Ensure the map has a leaf component defined."
    end

    map_fan_out = Workflow.get_component!(workflow, {map.name, :fan_out}) |> List.first()

    wrk =
      workflow
      |> Workflow.draw_connection(map_leaf, reduce.fan_in, :flow)
      |> Workflow.register_component(reduce)
      |> Workflow.draw_connection(reduce, reduce.fan_in, :component_of,
        properties: %{kind: :fan_in}
      )
      |> Workflow.draw_connection(map_fan_out, reduce.fan_in, :fan_in)

    # Use flow-only path to ensure all steps in the dataflow are tracked
    path_to_fan_out = FlowPath.flow_path(wrk.graph, map_fan_out, reduce.fan_in)

    wrk
    |> Map.put(
      :mapped,
      Map.put(
        wrk.mapped,
        :mapped_paths,
        Enum.reduce(path_to_fan_out, wrk.mapped.mapped_paths, fn node, mapset ->
          MapSet.put(mapset, node.hash)
        end)
      )
    )
  end

  def connect(%{fan_in: %{map: mapped}} = reduce, %Workflow.Step{} = step, workflow)
      when not is_nil(mapped) do
    map_fanout = Workflow.get_component!(workflow, {mapped, :fan_out}) |> List.first()

    wrk =
      workflow
      |> Workflow.add_step(step, reduce.fan_in)
      |> Workflow.register_component(reduce)
      |> Workflow.draw_connection(map_fanout, reduce.fan_in, :fan_in)
      |> Workflow.draw_connection(reduce, reduce.fan_in, :component_of,
        properties: %{kind: :fan_in}
      )

    # Use flow-only path to ensure all steps in the dataflow are tracked
    path_to_fan_out = FlowPath.flow_path(wrk.graph, map_fanout, reduce.fan_in)

    wrk
    |> Map.put(
      :mapped,
      Map.put(
        wrk.mapped,
        :mapped_paths,
        Enum.reduce(path_to_fan_out, wrk.mapped.mapped_paths, fn node, mapset ->
          MapSet.put(mapset, node.hash)
        end)
      )
    )
  end

  def connect(reduce, to, workflow) when is_list(to) do
    # Include the fan_in hash in the join's joins list so the Join knows to wait for it
    join_hashes = Enum.map(to, & &1.hash) ++ [reduce.fan_in.hash]

    join = Workflow.Join.new(join_hashes)

    workflow
    |> Workflow.add_step(to, join)
    |> Workflow.add_step(reduce.fan_in, join)
    |> Workflow.register_component(reduce)
    |> Workflow.draw_connection(reduce, reduce.fan_in, :component_of,
      properties: %{kind: :fan_in}
    )
  end

  def connect(reduce, to, workflow) do
    workflow
    |> Workflow.add_step(to, reduce.fan_in)
    |> Workflow.register_component(reduce)
    |> Workflow.draw_connection(reduce, reduce.fan_in, :component_of,
      properties: %{kind: :fan_in}
    )
  end

  def get_component(%Runic.Workflow.Reduce{fan_in: fan_in}, _kind) do
    fan_in
  end

  def get_component(%Runic.Workflow.Reduce{fan_in: fan_in}, _workflow, _kind) do
    fan_in
  end

  def components(reduce) do
    [fan_in: reduce.fan_in]
  end

  def connectables(reduce, other_component) do
    # Filter components based on compatibility
    reduce
    |> components()
    |> Enum.filter(fn {_name, component} ->
      connectable?(component, other_component)
    end)
  end

  def connectable?(reduce, other_component) do
    producer_outputs = outputs(reduce)
    consumer_inputs = Runic.Component.inputs(other_component)
    Runic.Component.TypeCompatibility.schemas_compatible?(producer_outputs, consumer_inputs)
  end

  def source(%Runic.Workflow.Reduce{closure: %Runic.Closure{} = closure}) do
    closure.source
  end

  def source(%Runic.Workflow.Reduce{closure: nil}) do
    nil
  end

  def hash(reduce) do
    reduce.hash
  end

  def inputs(%Runic.Workflow.Reduce{inputs: nil}) do
    [
      items: [
        type: :any,
        cardinality: :many,
        doc: "Collection of values to be reduced"
      ]
    ]
  end

  def inputs(%Runic.Workflow.Reduce{inputs: user_inputs}) do
    user_inputs
  end

  def outputs(%Runic.Workflow.Reduce{outputs: nil}) do
    [
      result: [
        type: :any,
        doc: "Reduced value produced by the reduce operation"
      ]
    ]
  end

  def outputs(%Runic.Workflow.Reduce{outputs: user_outputs}) do
    user_outputs
  end
end

defimpl Runic.Component, for: Runic.Workflow.Step do
  alias Runic.Workflow
  alias Runic.Workflow.Reduce

  def components(step) do
    [step: step]
  end

  def connect(step, to, workflow) when is_list(to) do
    join =
      to
      |> Enum.map(fn
        %Reduce{fan_in: fan_in} -> fan_in.hash
        other -> other.hash
      end)
      |> Workflow.Join.new()

    wrk =
      Enum.reduce(to, workflow, fn
        %Reduce{fan_in: fan_in}, wrk -> Workflow.add_step(wrk, fan_in, join)
        other, wrk -> Workflow.add_step(wrk, other, join)
      end)

    wrk
    |> Workflow.add_step(join, step)
    |> Workflow.draw_connection(step, step, :component_of, properties: %{kind: :step})
    |> Workflow.register_component(step)
  end

  def connect(step, %Reduce{fan_in: fan_in}, workflow), do: connect(step, fan_in, workflow)

  def connect(step, %Runic.Workflow.Rule{} = rule, workflow) do
    reaction = Map.get(workflow.graph.vertices, rule.reaction_hash)

    workflow
    |> Workflow.add_step(reaction, step)
    |> Workflow.draw_connection(step, step, :component_of, properties: %{kind: :step})
    |> Workflow.register_component(step)
  end

  def connect(step, to, workflow) do
    workflow
    |> Workflow.add_step(to, step)
    |> Workflow.draw_connection(step, step, :component_of, properties: %{kind: :step})
    |> Workflow.register_component(step)
  end

  def get_component(step, _kind) do
    step
  end

  def connectables(step, other_component) do
    # Filter components based on compatibility
    step
    |> components()
    |> Enum.filter(fn {_name, component} ->
      connectable?(component, other_component)
    end)
  end

  def connectable?(step, other_component) do
    # Use schema-based compatibility checking
    producer_outputs = outputs(step)
    consumer_inputs = Runic.Component.inputs(other_component)

    Runic.Component.TypeCompatibility.schemas_compatible?(producer_outputs, consumer_inputs)
  end

  def source(%Runic.Workflow.Step{closure: %Runic.Closure{} = closure}) do
    closure.source
  end

  def source(%Runic.Workflow.Step{closure: nil}) do
    nil
  end

  def hash(step) do
    step.hash
  end

  def inputs(%Runic.Workflow.Step{inputs: nil}) do
    [
      in: [
        type: :any,
        doc: "Input value to be processed by the step function"
      ]
    ]
  end

  def inputs(%Runic.Workflow.Step{inputs: user_inputs}) do
    user_inputs
  end

  def outputs(%Runic.Workflow.Step{outputs: nil}) do
    [
      out: [
        type: :any,
        doc: "Output value produced by the step function"
      ]
    ]
  end

  def outputs(%Runic.Workflow.Step{outputs: user_outputs}) do
    user_outputs
  end
end

defimpl Runic.Component, for: Runic.Workflow.Rule do
  alias Runic.Workflow
  alias Runic.Workflow.Step
  alias Runic.Workflow.Reduce
  alias Runic.Workflow.Conjunction

  def connect(rule, to, workflow) when to in [nil, %Runic.Workflow.Root{}] do
    wrk = Workflow.merge(workflow, rule.workflow)

    condition = Map.get(rule.workflow.graph.vertices, rule.condition_hash)
    reaction = Map.get(rule.workflow.graph.vertices, rule.reaction_hash)

    wrk
    |> Workflow.register_component(rule)
    |> Workflow.draw_connection(rule, reaction, :component_of, properties: %{kind: :reaction})
    |> Workflow.draw_connection(rule, condition, :component_of, properties: %{kind: :condition})
    |> create_meta_ref_edges_for_node(rule.name, condition)
    |> create_meta_ref_edges_for_node(rule.name, reaction)
    |> resolve_condition_refs(rule)
  end

  def connect(rule, to, workflow) do
    condition = Map.get(rule.workflow.graph.vertices, rule.condition_hash)
    reaction = Map.get(rule.workflow.graph.vertices, rule.reaction_hash)

    workflow
    |> Workflow.add_step(to, condition)
    |> Workflow.add_step(condition, reaction)
    |> Workflow.register_component(rule)
    |> Workflow.draw_connection(rule, reaction, :component_of, properties: %{kind: :reaction})
    |> Workflow.draw_connection(rule, condition, :component_of, properties: %{kind: :condition})
    |> create_meta_ref_edges_for_node(rule.name, condition)
    |> create_meta_ref_edges_for_node(rule.name, reaction)
    |> resolve_condition_refs(rule)
  end

  defp create_meta_ref_edges_for_node(workflow, component_name, %{
         meta_refs: meta_refs,
         hash: node_hash
       })
       when is_list(meta_refs) and meta_refs != [] do
    Enum.reduce(meta_refs, workflow, fn meta_ref, wrk ->
      # context/1 refs are resolved from run_context at runtime, not from workflow components
      if meta_ref.kind == :context do
        wrk
      else
        create_meta_ref_edge(wrk, component_name, node_hash, meta_ref)
      end
    end)
  end

  defp create_meta_ref_edges_for_node(workflow, _component_name, _node), do: workflow

  defp create_meta_ref_edge(wrk, component_name, node_hash, meta_ref) do
    target = meta_ref.target

    target_component =
      case target do
        name when is_atom(name) ->
          Workflow.get_component(wrk, name)

        hash when is_integer(hash) or is_struct(hash, Runic.Identity) ->
          Map.get(wrk.graph.vertices, hash)

        {_parent, _subcomponent} = tuple_ref ->
          case Workflow.get_component(wrk, tuple_ref) do
            [component | _] -> component
            [] -> nil
          end

        _ ->
          nil
      end

    if target_component do
      Workflow.draw_meta_ref_edge(wrk, node_hash, target_component.hash, meta_ref)
    else
      raise Runic.UnresolvedReferenceError,
        component_name: component_name,
        reference_kind: meta_ref.kind,
        target: target
    end
  end

  defp resolve_condition_refs(workflow, %{condition_refs: []}), do: workflow

  defp resolve_condition_refs(workflow, %{condition_refs: refs, name: rule_name})
       when is_list(refs) do
    Enum.reduce(refs, workflow, fn {ref_name, target_hash}, %Workflow{} = wrk ->
      referenced_condition = Workflow.get_component(wrk, ref_name)

      if is_nil(referenced_condition) do
        raise Runic.UnresolvedReferenceError,
          component_name: rule_name,
          reference_kind: :condition,
          target: ref_name,
          hint:
            "Add condition(name: #{inspect(ref_name)}) to the workflow before adding this rule."
      end

      target_node = Map.get(wrk.graph.vertices, target_hash)

      case target_node do
        %Conjunction{} = conj ->
          updated_conj = %Conjunction{
            conj
            | condition_hashes: MapSet.put(conj.condition_hashes, referenced_condition.hash),
              condition_refs: List.delete(conj.condition_refs, ref_name)
          }

          %Workflow{
            wrk
            | graph:
                wrk.graph
                |> Multigraph.replace_vertex(conj, updated_conj)
                |> Multigraph.add_edge(referenced_condition, updated_conj, label: :flow)
          }

        %Step{} ->
          %Workflow{
            wrk
            | graph:
                Multigraph.add_edge(wrk.graph, referenced_condition, target_node, label: :flow)
          }

        _ ->
          wrk
      end
    end)
  end

  def get_component(rule, :reaction) do
    Map.get(rule.workflow.graph.vertices, rule.reaction_hash)
  end

  def get_component(rule, :condition) do
    Map.get(rule.workflow.graph.vertices, rule.condition_hash)
  end

  def components(rule) do
    condition = Map.get(rule.workflow.graph.vertices, rule.condition_hash)
    reaction = Map.get(rule.workflow.graph.vertices, rule.reaction_hash)

    [condition: condition, reaction: reaction]
  end

  def connectables(rule, other_component) do
    # Filter components based on compatibility
    rule
    |> components()
    |> Enum.filter(fn {_name, component} ->
      connectable?(component, other_component)
    end)
  end

  def connectable?(rule, other_component) do
    producer_outputs = outputs(rule)
    consumer_inputs = Runic.Component.inputs(other_component)
    Runic.Component.TypeCompatibility.schemas_compatible?(producer_outputs, consumer_inputs)
  end

  def source(%Runic.Workflow.Rule{closure: %Runic.Closure{} = closure}) do
    closure.source
  end

  def source(%Runic.Workflow.Rule{closure: nil}) do
    nil
  end

  def hash(rule) do
    rule.hash
  end

  def inputs(%Runic.Workflow.Rule{inputs: nil}) do
    [
      in: [
        type: :any,
        doc: "Input value to be evaluated by the rule condition"
      ]
    ]
  end

  def inputs(%Runic.Workflow.Rule{inputs: user_inputs}) do
    user_inputs
  end

  def outputs(%Runic.Workflow.Rule{outputs: nil}) do
    [
      out: [
        type: :any,
        doc: "Output value produced by the rule reaction when condition matches"
      ]
    ]
  end

  def outputs(%Runic.Workflow.Rule{outputs: user_outputs}) do
    user_outputs
  end
end

defimpl Runic.Component, for: Runic.Workflow.Aggregate do
  alias Runic.Workflow
  alias Runic.Workflow.Root

  def connect(aggregate, %Root{}, workflow) do
    connect_aggregate(aggregate, workflow, nil)
  end

  def connect(aggregate, to, workflow) do
    connect_aggregate(aggregate, workflow, to)
  end

  defp connect_aggregate(aggregate, workflow, parent) do
    accumulator = aggregate.accumulator
    command_rules = aggregate.command_rules || []

    # Accumulator connected from parent/root to initialize state
    wrk =
      if parent do
        Workflow.add_step(workflow, parent, accumulator)
      else
        Workflow.add_step(workflow, accumulator)
      end

    wrk =
      wrk
      |> Workflow.register_component(aggregate)
      |> Workflow.register_component(accumulator)
      |> Workflow.draw_connection(aggregate, accumulator, :component_of,
        properties: %{kind: :accumulator}
      )

    Enum.reduce(command_rules, wrk, fn rule, wrk ->
      connect_command_rule(wrk, aggregate, rule, accumulator, parent)
    end)
  end

  defp connect_command_rule(workflow, aggregate, rule, accumulator, parent) do
    condition = Map.get(rule.workflow.graph.vertices, rule.condition_hash)
    reaction = Map.get(rule.workflow.graph.vertices, rule.reaction_hash)

    # Topology: [Parent →] Condition → Reaction → Accumulator
    # Condition also connected from parent/root for command input
    wrk =
      if parent do
        Workflow.add_step(workflow, parent, condition)
      else
        Workflow.add_step(workflow, condition)
      end

    wrk
    |> Workflow.add_step(condition, reaction)
    |> Workflow.add_step(reaction, accumulator)
    |> Workflow.register_component(rule)
    |> Workflow.draw_connection(rule, reaction, :component_of, properties: %{kind: :reaction})
    |> Workflow.draw_connection(rule, condition, :component_of, properties: %{kind: :condition})
    |> Workflow.draw_connection(aggregate, rule, :component_of,
      properties: %{kind: :command_handler}
    )
    |> create_meta_ref_edges_for_accumulator(condition, accumulator)
    |> create_meta_ref_edges_for_accumulator(reaction, accumulator)
  end

  defp create_meta_ref_edges_for_accumulator(
         workflow,
         %{meta_refs: meta_refs, hash: node_hash},
         accumulator
       )
       when is_list(meta_refs) and meta_refs != [] do
    Enum.reduce(meta_refs, workflow, fn meta_ref, wrk ->
      if meta_ref.kind == :context do
        wrk
      else
        Workflow.draw_meta_ref_edge(wrk, node_hash, accumulator.hash, meta_ref)
      end
    end)
  end

  defp create_meta_ref_edges_for_accumulator(workflow, _node, _accumulator), do: workflow

  def connectable?(aggregate, other_component) do
    producer_outputs = outputs(aggregate)
    consumer_inputs = Runic.Component.inputs(other_component)
    Runic.Component.TypeCompatibility.schemas_compatible?(producer_outputs, consumer_inputs)
  end

  def source(aggregate), do: aggregate.source
  def hash(aggregate), do: aggregate.hash

  def inputs(%Runic.Workflow.Aggregate{inputs: nil}) do
    [command: [type: :any, doc: "Commands to be validated and processed by the aggregate"]]
  end

  def inputs(%Runic.Workflow.Aggregate{inputs: user_inputs}), do: user_inputs

  def outputs(%Runic.Workflow.Aggregate{outputs: nil}) do
    [
      state: [type: :any, doc: "Current aggregate state"],
      events: [type: :any, doc: "Domain events produced by command handlers"]
    ]
  end

  def outputs(%Runic.Workflow.Aggregate{outputs: user_outputs}), do: user_outputs
end

defimpl Runic.Component, for: Runic.Workflow.StateMachine do
  alias Runic.Workflow
  alias Runic.Workflow.Root

  def connect(state_machine, %Root{}, workflow) do
    accumulator = state_machine.accumulator
    reactor_rules = state_machine.reactor_rules || []

    wrk =
      workflow
      |> Workflow.add_step(accumulator)
      |> Workflow.register_component(state_machine)
      |> Workflow.register_component(accumulator)
      |> Workflow.draw_connection(state_machine, accumulator, :component_of,
        properties: %{kind: :accumulator}
      )

    Enum.reduce(reactor_rules, wrk, fn rule, wrk ->
      connect_reactor_rule(wrk, state_machine, rule, accumulator)
    end)
  end

  def connect(state_machine, to, workflow) do
    accumulator = state_machine.accumulator
    reactor_rules = state_machine.reactor_rules || []

    wrk =
      workflow
      |> Workflow.add_step(to, accumulator)
      |> Workflow.register_component(state_machine)
      |> Workflow.register_component(accumulator)
      |> Workflow.draw_connection(state_machine, accumulator, :component_of,
        properties: %{kind: :accumulator}
      )

    Enum.reduce(reactor_rules, wrk, fn rule, wrk ->
      connect_reactor_rule(wrk, state_machine, rule, accumulator)
    end)
  end

  defp connect_reactor_rule(workflow, state_machine, rule, accumulator) do
    condition = Map.get(rule.workflow.graph.vertices, rule.condition_hash)
    reaction = Map.get(rule.workflow.graph.vertices, rule.reaction_hash)

    workflow
    |> Workflow.add_step(accumulator, condition)
    |> Workflow.add_step(condition, reaction)
    |> Workflow.register_component(rule)
    |> Workflow.draw_connection(rule, reaction, :component_of, properties: %{kind: :reaction})
    |> Workflow.draw_connection(rule, condition, :component_of, properties: %{kind: :condition})
    |> Workflow.draw_connection(state_machine, rule, :component_of, properties: %{kind: :reactor})
    |> create_meta_ref_edges_for_accumulator(condition, accumulator)
    |> create_meta_ref_edges_for_accumulator(reaction, accumulator)
  end

  defp create_meta_ref_edges_for_accumulator(
         workflow,
         %{meta_refs: meta_refs, hash: node_hash},
         accumulator
       )
       when is_list(meta_refs) and meta_refs != [] do
    Enum.reduce(meta_refs, workflow, fn meta_ref, wrk ->
      if meta_ref.kind == :context do
        wrk
      else
        Workflow.draw_meta_ref_edge(wrk, node_hash, accumulator.hash, meta_ref)
      end
    end)
  end

  defp create_meta_ref_edges_for_accumulator(workflow, _node, _accumulator), do: workflow

  def get_component(state_machine, :reducer), do: state_machine.accumulator
  def get_component(state_machine, :accumulator), do: state_machine.accumulator

  def components(state_machine) do
    reactor_rules = state_machine.reactor_rules || []

    [
      accumulator: state_machine.accumulator,
      reactor_rules: reactor_rules
    ]
  end

  def connectables(state_machine, other_component) do
    state_machine
    |> components()
    |> Enum.filter(fn {_name, component} ->
      connectable?(component, other_component)
    end)
  end

  def connectable?(state_machine, other_component) do
    producer_outputs = outputs(state_machine)
    consumer_inputs = Runic.Component.inputs(other_component)

    Runic.Component.TypeCompatibility.schemas_compatible?(producer_outputs, consumer_inputs)
  end

  def source(state_machine) do
    state_machine.source
  end

  def hash(state_machine) do
    state_machine.hash
  end

  def inputs(%Runic.Workflow.StateMachine{inputs: nil}) do
    [
      in: [
        type: :any,
        doc: "Input events or data to trigger state transitions"
      ]
    ]
  end

  def inputs(%Runic.Workflow.StateMachine{inputs: user_inputs}) do
    user_inputs
  end

  def outputs(%Runic.Workflow.StateMachine{outputs: nil}) do
    [
      state: [
        type: :any,
        doc: "Current state value maintained by the state machine"
      ]
    ]
  end

  def outputs(%Runic.Workflow.StateMachine{outputs: user_outputs}) do
    user_outputs
  end
end

defimpl Runic.Component, for: Runic.Workflow.Saga do
  alias Runic.Workflow
  alias Runic.Workflow.Root

  def connect(saga, %Root{}, workflow) do
    connect_saga(saga, workflow, fn wrk, acc -> Workflow.add_step(wrk, acc) end)
  end

  def connect(saga, to, workflow) do
    connect_saga(saga, workflow, fn wrk, acc -> Workflow.add_step(wrk, to, acc) end)
  end

  defp connect_saga(saga, workflow, add_accumulator_fn) do
    accumulator = saga.accumulator
    forward_rules = saga.forward_rules || []
    compensation_rules = saga.compensation_rules || []

    wrk =
      workflow
      |> add_accumulator_fn.(accumulator)
      |> Workflow.register_component(saga)
      |> Workflow.register_component(accumulator)
      |> Workflow.draw_connection(saga, accumulator, :component_of,
        properties: %{kind: :accumulator}
      )

    wrk =
      Enum.reduce(forward_rules, wrk, fn rule, wrk ->
        connect_saga_rule(wrk, saga, rule, accumulator, :transaction)
      end)

    Enum.reduce(compensation_rules, wrk, fn rule, wrk ->
      connect_saga_rule(wrk, saga, rule, accumulator, :compensation)
    end)
  end

  defp connect_saga_rule(workflow, saga, rule, accumulator, kind) do
    condition = Map.get(rule.workflow.graph.vertices, rule.condition_hash)
    reaction = Map.get(rule.workflow.graph.vertices, rule.reaction_hash)

    workflow
    |> Workflow.add_step(accumulator, condition)
    |> Workflow.add_step(condition, reaction)
    |> Workflow.register_component(rule)
    |> Workflow.draw_connection(rule, reaction, :component_of, properties: %{kind: :reaction})
    |> Workflow.draw_connection(rule, condition, :component_of, properties: %{kind: :condition})
    |> Workflow.draw_connection(saga, rule, :component_of, properties: %{kind: kind})
    |> create_meta_ref_edges_for_accumulator(condition, accumulator)
    |> create_meta_ref_edges_for_accumulator(reaction, accumulator)
  end

  defp create_meta_ref_edges_for_accumulator(
         workflow,
         %{meta_refs: meta_refs, hash: node_hash},
         accumulator
       )
       when is_list(meta_refs) and meta_refs != [] do
    Enum.reduce(meta_refs, workflow, fn meta_ref, wrk ->
      if meta_ref.kind == :context do
        wrk
      else
        Workflow.draw_meta_ref_edge(wrk, node_hash, accumulator.hash, meta_ref)
      end
    end)
  end

  defp create_meta_ref_edges_for_accumulator(workflow, _node, _accumulator), do: workflow

  def connectable?(saga, other_component) do
    producer_outputs = outputs(saga)
    consumer_inputs = Runic.Component.inputs(other_component)
    Runic.Component.TypeCompatibility.schemas_compatible?(producer_outputs, consumer_inputs)
  end

  def source(saga), do: saga.source

  def hash(saga), do: saga.hash

  def inputs(%Runic.Workflow.Saga{inputs: nil}) do
    [in: [type: :any, doc: "Input that triggers the saga execution"]]
  end

  def inputs(%Runic.Workflow.Saga{inputs: user_inputs}), do: user_inputs

  def outputs(%Runic.Workflow.Saga{outputs: nil}) do
    [
      state: [type: :any, doc: "Current saga state (status, results, etc.)"],
      result: [type: :any, doc: "Final saga result (completed or aborted)"]
    ]
  end

  def outputs(%Runic.Workflow.Saga{outputs: user_outputs}), do: user_outputs
end

defimpl Runic.Component, for: Runic.Workflow.FSM do
  alias Runic.Workflow
  alias Runic.Workflow.Root

  def connect(fsm, %Root{}, workflow) do
    connect_fsm(fsm, workflow, fn wrk, acc -> Workflow.add_step(wrk, acc) end)
  end

  def connect(fsm, to, workflow) do
    connect_fsm(fsm, workflow, fn wrk, acc -> Workflow.add_step(wrk, to, acc) end)
  end

  defp connect_fsm(fsm, workflow, add_accumulator_fn) do
    accumulator = fsm.accumulator
    transition_rules = fsm.transition_rules || []
    entry_rules = fsm.entry_rules || []

    wrk =
      workflow
      |> add_accumulator_fn.(accumulator)
      |> Workflow.register_component(fsm)
      |> Workflow.register_component(accumulator)
      |> Workflow.draw_connection(fsm, accumulator, :component_of,
        properties: %{kind: :accumulator}
      )

    # Transition rule conditions receive events from root (not from accumulator),
    # but use meta_ref edges to read the accumulator's state via state_of().
    # Their reactions produce {event, target} tuples that feed into the accumulator.
    wrk =
      Enum.reduce(transition_rules, wrk, fn rule, wrk ->
        connect_transition_rule(wrk, fsm, rule, accumulator)
      end)

    # Entry rules observe the accumulator's state (downstream of accumulator)
    Enum.reduce(entry_rules, wrk, fn rule, wrk ->
      connect_entry_rule(wrk, fsm, rule, accumulator)
    end)
  end

  defp connect_transition_rule(workflow, fsm, rule, accumulator) do
    condition = Map.get(rule.workflow.graph.vertices, rule.condition_hash)
    reaction = Map.get(rule.workflow.graph.vertices, rule.reaction_hash)

    # Conditions receive events from root (same level as accumulator),
    # and reactions feed into the accumulator
    workflow
    |> Workflow.add_step(condition)
    |> Workflow.add_step(condition, reaction)
    |> Workflow.add_step(reaction, accumulator)
    |> Workflow.register_component(rule)
    |> Workflow.draw_connection(rule, reaction, :component_of, properties: %{kind: :reaction})
    |> Workflow.draw_connection(rule, condition, :component_of, properties: %{kind: :condition})
    |> Workflow.draw_connection(fsm, rule, :component_of, properties: %{kind: :transition})
    |> create_meta_ref_edges_for_accumulator(condition, accumulator)
    |> create_meta_ref_edges_for_accumulator(reaction, accumulator)
  end

  defp connect_entry_rule(workflow, fsm, rule, accumulator) do
    condition = Map.get(rule.workflow.graph.vertices, rule.condition_hash)
    reaction = Map.get(rule.workflow.graph.vertices, rule.reaction_hash)

    # Entry rules observe accumulator output (fire when state matches)
    workflow
    |> Workflow.add_step(accumulator, condition)
    |> Workflow.add_step(condition, reaction)
    |> Workflow.register_component(rule)
    |> Workflow.draw_connection(rule, reaction, :component_of, properties: %{kind: :reaction})
    |> Workflow.draw_connection(rule, condition, :component_of, properties: %{kind: :condition})
    |> Workflow.draw_connection(fsm, rule, :component_of, properties: %{kind: :entry_action})
    |> create_meta_ref_edges_for_accumulator(condition, accumulator)
    |> create_meta_ref_edges_for_accumulator(reaction, accumulator)
  end

  defp create_meta_ref_edges_for_accumulator(
         workflow,
         %{meta_refs: meta_refs, hash: node_hash},
         accumulator
       )
       when is_list(meta_refs) and meta_refs != [] do
    Enum.reduce(meta_refs, workflow, fn meta_ref, wrk ->
      if meta_ref.kind == :context do
        wrk
      else
        Workflow.draw_meta_ref_edge(wrk, node_hash, accumulator.hash, meta_ref)
      end
    end)
  end

  defp create_meta_ref_edges_for_accumulator(workflow, _node, _accumulator), do: workflow

  def get_component(fsm, :accumulator), do: fsm.accumulator

  def components(fsm) do
    transition_rules = fsm.transition_rules || []
    entry_rules = fsm.entry_rules || []

    [
      accumulator: fsm.accumulator,
      transition_rules: transition_rules,
      entry_rules: entry_rules
    ]
  end

  def connectables(fsm, other_component) do
    fsm
    |> components()
    |> Enum.filter(fn {_name, component} ->
      connectable?(component, other_component)
    end)
  end

  def connectable?(fsm, other_component) do
    producer_outputs = outputs(fsm)
    consumer_inputs = Runic.Component.inputs(other_component)

    Runic.Component.TypeCompatibility.schemas_compatible?(producer_outputs, consumer_inputs)
  end

  def source(fsm), do: fsm.source

  def hash(fsm), do: fsm.hash

  def inputs(%Runic.Workflow.FSM{inputs: nil}) do
    [event: [type: :any, doc: "Events that trigger FSM state transitions"]]
  end

  def inputs(%Runic.Workflow.FSM{inputs: user_inputs}), do: user_inputs

  def outputs(%Runic.Workflow.FSM{outputs: nil}) do
    [
      state: [type: :any, doc: "Current state atom of the FSM"],
      transition: [type: :any, doc: "Transition output facts"]
    ]
  end

  def outputs(%Runic.Workflow.FSM{outputs: user_outputs}), do: user_outputs
end

defimpl Runic.Component, for: Runic.Workflow.ProcessManager do
  alias Runic.Workflow
  alias Runic.Workflow.Root

  def connect(pm, %Root{}, workflow) do
    connect_pm(pm, workflow, nil)
  end

  def connect(pm, to, workflow) do
    connect_pm(pm, workflow, to)
  end

  defp connect_pm(pm, workflow, parent) do
    accumulator = pm.accumulator
    event_rules = pm.event_rules || []
    completion_rule = pm.completion_rule

    wrk =
      if parent do
        Workflow.add_step(workflow, parent, accumulator)
      else
        Workflow.add_step(workflow, accumulator)
      end

    wrk =
      wrk
      |> Workflow.register_component(pm)
      |> Workflow.register_component(accumulator)
      |> Workflow.draw_connection(pm, accumulator, :component_of,
        properties: %{kind: :accumulator}
      )

    # Wire event handler rules: conditions receive events from root/parent,
    # reactions produce command facts
    wrk =
      Enum.reduce(event_rules, wrk, fn rule, wrk ->
        connect_event_rule(wrk, pm, rule, accumulator, parent)
      end)

    # Wire completion rule if present
    if completion_rule do
      connect_completion_rule(wrk, pm, completion_rule, accumulator)
    else
      wrk
    end
  end

  defp connect_event_rule(workflow, pm, rule, accumulator, parent) do
    condition = Map.get(rule.workflow.graph.vertices, rule.condition_hash)
    reaction = Map.get(rule.workflow.graph.vertices, rule.reaction_hash)

    # Conditions receive events from root/parent (same level as accumulator)
    wrk =
      if parent do
        Workflow.add_step(workflow, parent, condition)
      else
        Workflow.add_step(workflow, condition)
      end

    wrk
    |> Workflow.add_step(condition, reaction)
    |> Workflow.register_component(rule)
    |> Workflow.draw_connection(rule, reaction, :component_of, properties: %{kind: :reaction})
    |> Workflow.draw_connection(rule, condition, :component_of, properties: %{kind: :condition})
    |> Workflow.draw_connection(pm, rule, :component_of, properties: %{kind: :event_handler})
    |> create_meta_ref_edges_for_accumulator(condition, accumulator)
    |> create_meta_ref_edges_for_accumulator(reaction, accumulator)
  end

  defp connect_completion_rule(workflow, pm, rule, accumulator) do
    condition = Map.get(rule.workflow.graph.vertices, rule.condition_hash)
    reaction = Map.get(rule.workflow.graph.vertices, rule.reaction_hash)

    # Completion rule observes accumulator output
    workflow
    |> Workflow.add_step(accumulator, condition)
    |> Workflow.add_step(condition, reaction)
    |> Workflow.register_component(rule)
    |> Workflow.draw_connection(rule, reaction, :component_of, properties: %{kind: :reaction})
    |> Workflow.draw_connection(rule, condition, :component_of, properties: %{kind: :condition})
    |> Workflow.draw_connection(pm, rule, :component_of, properties: %{kind: :completion})
    |> create_meta_ref_edges_for_accumulator(condition, accumulator)
    |> create_meta_ref_edges_for_accumulator(reaction, accumulator)
  end

  defp create_meta_ref_edges_for_accumulator(
         workflow,
         %{meta_refs: meta_refs, hash: node_hash},
         accumulator
       )
       when is_list(meta_refs) and meta_refs != [] do
    Enum.reduce(meta_refs, workflow, fn meta_ref, wrk ->
      if meta_ref.kind == :context do
        wrk
      else
        Workflow.draw_meta_ref_edge(wrk, node_hash, accumulator.hash, meta_ref)
      end
    end)
  end

  defp create_meta_ref_edges_for_accumulator(workflow, _node, _accumulator), do: workflow

  def connectable?(pm, other_component) do
    producer_outputs = outputs(pm)
    consumer_inputs = Runic.Component.inputs(other_component)
    Runic.Component.TypeCompatibility.schemas_compatible?(producer_outputs, consumer_inputs)
  end

  def source(pm), do: pm.source
  def hash(pm), do: pm.hash

  def inputs(%Runic.Workflow.ProcessManager{inputs: nil}) do
    [event: [type: :any, doc: "Domain events that drive the process manager"]]
  end

  def inputs(%Runic.Workflow.ProcessManager{inputs: user_inputs}), do: user_inputs

  def outputs(%Runic.Workflow.ProcessManager{outputs: nil}) do
    [
      state: [type: :any, doc: "Current coordination state"],
      commands: [type: :any, doc: "Commands emitted by event handlers"]
    ]
  end

  def outputs(%Runic.Workflow.ProcessManager{outputs: user_outputs}), do: user_outputs
end

defimpl Runic.Component, for: Runic.Workflow.Accumulator do
  alias Runic.Workflow

  def components(accumulator) do
    [accumulator: accumulator]
  end

  def connect(accumulator, to, workflow) when is_list(to) do
    join =
      to
      |> Enum.map(& &1.hash)
      |> Workflow.Join.new()

    workflow
    |> Workflow.add_step(to, join)
    |> Workflow.add_step(join, accumulator)
    |> Workflow.draw_connection(accumulator, accumulator, :component_of,
      properties: %{kind: :accumulator}
    )
  end

  def connect(accumulator, to, workflow) do
    workflow
    |> Workflow.add_step(to, accumulator)
    |> Workflow.draw_connection(accumulator, accumulator, :component_of,
      properties: %{kind: :accumulator}
    )
    |> Workflow.register_component(accumulator)
    |> create_meta_ref_edges(accumulator)
  end

  defp create_meta_ref_edges(workflow, %{meta_refs: meta_refs, hash: node_hash, name: name})
       when is_list(meta_refs) and meta_refs != [] do
    Enum.reduce(meta_refs, workflow, fn meta_ref, wrk ->
      if meta_ref.kind == :context do
        wrk
      else
        target = meta_ref.target

        target_component =
          case target do
            name when is_atom(name) ->
              Workflow.get_component(wrk, name)

            hash when is_integer(hash) or is_struct(hash, Runic.Identity) ->
              Map.get(wrk.graph.vertices, hash)

            _ ->
              nil
          end

        if target_component do
          Workflow.draw_meta_ref_edge(wrk, node_hash, target_component.hash, meta_ref)
        else
          raise Runic.UnresolvedReferenceError,
            component_name: name,
            reference_kind: meta_ref.kind,
            target: target
        end
      end
    end)
  end

  defp create_meta_ref_edges(workflow, _accumulator), do: workflow

  def get_component(accumulator, _kind) do
    accumulator
  end

  def connectables(accumulator, other_component) do
    # Filter components based on compatibility
    accumulator
    |> components()
    |> Enum.filter(fn {_name, component} ->
      connectable?(component, other_component)
    end)
  end

  def connectable?(accumulator, other_component) do
    # Use schema-based compatibility checking
    producer_outputs = outputs(accumulator)
    consumer_inputs = Runic.Component.inputs(other_component)

    Runic.Component.TypeCompatibility.schemas_compatible?(producer_outputs, consumer_inputs)
  end

  def source(%Runic.Workflow.Accumulator{closure: %Runic.Closure{} = closure}) do
    closure.source
  end

  def source(%Runic.Workflow.Accumulator{closure: nil}) do
    nil
  end

  def hash(accumulator) do
    accumulator.hash
  end

  def inputs(%Runic.Workflow.Accumulator{inputs: nil}) do
    [
      in: [
        type: :any,
        doc: "Input value to be accumulated with the current state"
      ]
    ]
  end

  def inputs(%Runic.Workflow.Accumulator{inputs: user_inputs}) do
    user_inputs
  end

  def outputs(%Runic.Workflow.Accumulator{outputs: nil}) do
    [
      state: [
        type: :any,
        doc: "Accumulated value after applying the reducer function"
      ]
    ]
  end

  def outputs(%Runic.Workflow.Accumulator{outputs: user_outputs}) do
    user_outputs
  end
end

defimpl Runic.Component, for: Runic.Workflow.Condition do
  alias Runic.Workflow

  def connect(condition, to, workflow) when is_list(to) do
    join =
      to
      |> Enum.map(& &1.hash)
      |> Workflow.Join.new()

    wrk =
      Enum.reduce(to, workflow, fn parent, wrk ->
        Workflow.add_step(wrk, parent, join)
      end)

    wrk
    |> Workflow.add_step(join, condition)
    |> Workflow.draw_connection(condition, condition, :component_of,
      properties: %{kind: :condition}
    )
    |> Workflow.register_component(condition)
    |> create_meta_ref_edges(condition)
  end

  def connect(condition, to, workflow) do
    workflow
    |> Workflow.add_step(to, condition)
    |> Workflow.draw_connection(condition, condition, :component_of,
      properties: %{kind: :condition}
    )
    |> Workflow.register_component(condition)
    |> create_meta_ref_edges(condition)
  end

  defp create_meta_ref_edges(workflow, %{meta_refs: meta_refs, hash: node_hash, name: name})
       when is_list(meta_refs) and meta_refs != [] do
    Enum.reduce(meta_refs, workflow, fn meta_ref, wrk ->
      target = meta_ref.target

      target_component =
        case target do
          name when is_atom(name) ->
            Workflow.get_component(wrk, name)

          hash when is_integer(hash) or is_struct(hash, Runic.Identity) ->
            Map.get(wrk.graph.vertices, hash)

          {_parent, _subcomponent} = tuple_ref ->
            case Workflow.get_component(wrk, tuple_ref) do
              [component | _] -> component
              [] -> nil
            end

          _ ->
            nil
        end

      if target_component do
        Workflow.draw_meta_ref_edge(wrk, node_hash, target_component.hash, meta_ref)
      else
        raise Runic.UnresolvedReferenceError,
          component_name: name,
          reference_kind: meta_ref.kind,
          target: target
      end
    end)
  end

  defp create_meta_ref_edges(workflow, _condition), do: workflow

  def connectable?(_condition, _other_component), do: true

  def source(%Runic.Workflow.Condition{closure: %Runic.Closure{} = closure}) do
    closure.source
  end

  def source(%Runic.Workflow.Condition{closure: nil}) do
    nil
  end

  def hash(condition), do: condition.hash

  def inputs(_condition) do
    [
      in: [
        type: :any,
        doc: "Input value to evaluate"
      ]
    ]
  end

  def outputs(_condition) do
    [
      out: [
        type: :any,
        doc: "Passthrough value when satisfied"
      ]
    ]
  end
end

defimpl Runic.Component, for: Runic.Workflow do
  alias Runic.Workflow
  alias Runic.Workflow.Fact

  def connect(%Workflow{} = child_workflow, parent_component, %Workflow{} = workflow) do
    new_graph =
      child_workflow.graph
      |> Multigraph.edges()
      |> Enum.reduce(workflow.graph, fn
        %Multigraph.Edge{v1: %Runic.Workflow.Root{}, v2: _} = edge, g ->
          new_edge = %Multigraph.Edge{edge | v1: parent_component}
          Multigraph.add_edge(g, new_edge)

        # handle reaction memory edges to override with latest history
        %{v1: %Fact{} = fact_v1, v2: v2, label: label} = edge, g
        when label in [:matchable, :runnable, :ran] ->
          out_edge_labels_of_into_mem_for_edge =
            g
            |> Multigraph.out_edges(fact_v1)
            |> Enum.filter(&(&1.v2 == v2))
            |> MapSet.new(& &1.label)

          cond do
            label in [:matchable, :runnable] and
                MapSet.member?(out_edge_labels_of_into_mem_for_edge, :ran) ->
              g

            label == :ran and
                MapSet.member?(out_edge_labels_of_into_mem_for_edge, :runnable) ->
              Multigraph.update_labelled_edge(g, fact_v1, v2, :runnable, label: :ran)

            true ->
              Multigraph.add_edge(g, edge)
          end

        edge, g ->
          Multigraph.add_edge(g, edge)
      end)

    # Merge mapped data: mapped_paths as MapSet union, other keys (tracking data) merged
    merged_mapped =
      Map.merge(workflow.mapped, child_workflow.mapped, fn
        :mapped_paths, v1, v2 -> MapSet.union(v1, v2)
        # For tracking keys like {generation, hash} -> list or map, merge appropriately
        _key, v1, v2 when is_list(v1) and is_list(v2) -> Enum.uniq(v1 ++ v2)
        _key, v1, v2 when is_map(v1) and is_map(v2) -> Map.merge(v1, v2)
        _key, _v1, v2 -> v2
      end)

    %Workflow{
      workflow
      | graph: new_graph,
        mapped: merged_mapped,
        run_context:
          Map.merge(workflow.run_context, child_workflow.run_context, fn
            _key, v1, v2 when is_map(v1) and is_map(v2) -> Map.merge(v1, v2)
            _key, _v1, v2 -> v2
          end),
        before_hooks: Map.merge(workflow.before_hooks, child_workflow.before_hooks),
        after_hooks: Map.merge(workflow.after_hooks, child_workflow.after_hooks),
        components: Map.merge(workflow.components, child_workflow.components),
        inputs: Map.merge(workflow.inputs, child_workflow.inputs),
        build_log: workflow.build_log ++ child_workflow.build_log
    }
  end

  def get_component(%Workflow{} = workflow, sub_component_name) do
    Workflow.get_component(workflow, sub_component_name)
  end

  def get_component(%Workflow{} = workflow, %Workflow{}, sub_component_name) do
    get_component(workflow, sub_component_name)
  end

  def components(%Workflow{components: components}) do
    Enum.map(components, fn {name, _hash} -> {name, name} end)
  end

  def connectables(%Workflow{} = workflow, _other_component) do
    components(workflow)
  end

  def connectable?(%Workflow{output_ports: nil}, _other_component), do: true

  def connectable?(%Workflow{} = wf, other_component) do
    producer_outputs = outputs(wf)
    consumer_inputs = Runic.Component.inputs(other_component)

    case Runic.Component.TypeCompatibility.ports_compatible?(producer_outputs, consumer_inputs) do
      {:ok, _} -> true
      {:error, _} -> false
    end
  end

  def source(%Workflow{} = workflow) do
    quote do
      %Runic.Workflow{
        name: unquote(workflow.name),
        components: unquote(Macro.escape(workflow.components))
      }
    end
  end

  def hash(%Workflow{hash: hash}) when not is_nil(hash), do: hash

  def hash(%Workflow{} = workflow) do
    Runic.Identity.digest(:workflow_artifact, artifact_document(workflow))
  end

  def inputs(%Workflow{input_ports: nil}), do: []
  def inputs(%Workflow{input_ports: ports}), do: ports

  def outputs(%Workflow{output_ports: nil}), do: []
  def outputs(%Workflow{output_ports: ports}), do: ports

  defp artifact_document(workflow) do
    nodes =
      workflow.graph
      |> Multigraph.vertices()
      |> Enum.reject(
        &(is_struct(&1, Runic.Workflow.Fact) or is_struct(&1, Runic.Workflow.FactRef))
      )
      |> Enum.map(fn node ->
        %{
          id: Runic.Workflow.Components.vertex_id_of(node),
          kind: node.__struct__,
          name: Map.get(node, :name),
          definition: node_definition(node)
        }
      end)
      |> Enum.sort_by(&identity_sort_key(&1.id))

    node_ids = MapSet.new(nodes, & &1.id)

    connections =
      workflow.graph
      |> Multigraph.edges()
      |> Enum.filter(fn edge ->
        MapSet.member?(node_ids, Runic.Workflow.Components.vertex_id_of(edge.v1)) and
          MapSet.member?(node_ids, Runic.Workflow.Components.vertex_id_of(edge.v2))
      end)
      |> Enum.map(fn edge ->
        %{
          source: Runic.Workflow.Components.vertex_id_of(edge.v1),
          target: Runic.Workflow.Components.vertex_id_of(edge.v2),
          label: edge.label,
          weight: edge.weight
        }
      end)
      |> Enum.sort_by(fn edge ->
        {identity_sort_key(edge.source), identity_sort_key(edge.target), edge.label, edge.weight}
      end)

    %{
      kind: :workflow_artifact,
      version: 1,
      boundary: %{inputs: workflow.input_ports, outputs: workflow.output_ports},
      nodes: nodes,
      connections: connections
    }
  end

  defp node_definition(node) do
    case Runic.Identity.Projectable.impl_for(node) do
      Runic.Identity.Projectable.Any ->
        Map.take(node, [:hash, :inputs, :outputs, :meta_refs, :mergeable])

      implementation ->
        implementation.identity_document(node)
    end
  end

  defp identity_sort_key(%Runic.Identity{} = identity), do: Runic.Identity.to_binary(identity)
  defp identity_sort_key(other), do: :erlang.term_to_binary(other, [:deterministic])
end

defimpl Runic.Component, for: Tuple do
  def connect({parent, children} = _pipeline, parent_component_in_workflow, workflow)
      when is_list(children) do
    # Connect the parent component to each child component
    wrk = Runic.Workflow.add_step(workflow, parent_component_in_workflow, parent)

    Enum.reduce(children, wrk, fn child, acc ->
      Runic.Component.connect(child, parent, acc)
    end)
  end

  def get_component(_tuple, _sub_component_name), do: nil
  def get_component(_tuple, _workflow, _sub_component_name), do: nil
  def components(_tuple), do: []
  def connectables(_tuple, _other_component), do: []
  def connectable?(_tuple, _other_component), do: false
  def source(tuple), do: Macro.escape(tuple)
  def inputs(_tuple), do: []
  def outputs(_tuple), do: []

  def hash(pipeline) do
    Runic.Identity.digest(:workflow_artifact, pipeline_document(pipeline))
  end

  defp pipeline_document({parent, children}) when is_list(children) do
    %{
      parent: Runic.Component.hash(parent),
      children: Enum.map(children, &pipeline_document/1)
    }
  end

  defp pipeline_document(component), do: %{component: Runic.Component.hash(component)}
end
