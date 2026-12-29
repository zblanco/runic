defmodule Runic.Workflow do
  @moduledoc """
  Runtime evaluation engine for Runic workflows.

  Runic Workflows are used to compose many branching steps, rules and accumulations/reductions
  at runtime for lazy or eager evaluation. You can think of Runic Workflows as a recipe of rules
  that when fed a stream of facts may react.

  ## Quick Start

      require Runic
      alias Runic.Workflow

      workflow = Runic.workflow(
        steps: [
          {Runic.step(fn x -> x + 1 end, name: :add),
           [Runic.step(fn x -> x * 2 end, name: :double)]}
        ]
      )

      workflow
      |> Workflow.react_until_satisfied(5)
      |> Workflow.raw_productions()
      # => [12]

  ## Three-Phase Execution Model

  All workflow evaluation uses a three-phase execution model that enables parallel execution
  and external scheduler integration:

  1. **Prepare** - Extract minimal context from the workflow into `%Runnable{}` structs
  2. **Execute** - Run node work functions in isolation (can be parallelized)
  3. **Apply** - Reduce results back into the workflow

  ### Basic Execution

  For simple use cases, use `react/2` for a single cycle or `react_until_satisfied/3`
  to run to completion:

      # Single cycle
      workflow = Workflow.react(workflow, input)

      # Run to completion (recommended for simple use)
      workflow = Workflow.react_until_satisfied(workflow, input)

  ### Parallel Execution

  Enable parallel execution for I/O-bound or CPU-intensive workflows:

      workflow = Workflow.react_until_satisfied(workflow, input,
        async: true,
        max_concurrency: 8,
        timeout: :infinity
      )

  ### External Scheduler Integration

  For custom schedulers, worker pools, or distributed execution, use the low-level
  three-phase APIs directly:

      # Phase 1: Prepare runnables for dispatch
      workflow = Workflow.plan_eagerly(workflow, input)
      {workflow, runnables} = Workflow.prepare_for_dispatch(workflow)

      # Phase 2: Execute (dispatch to worker pool, external service, etc.)
      executed = Task.async_stream(runnables, fn runnable ->
        Runic.Workflow.Invokable.execute(runnable.node, runnable)
      end, timeout: :infinity)

      # Phase 3: Apply results back to workflow
      workflow = Enum.reduce(executed, workflow, fn {:ok, runnable}, wrk ->
        Workflow.apply_runnable(wrk, runnable)
      end)

      # Continue if more work is available
      if Workflow.is_runnable?(workflow), do: # repeat...

  Key APIs for external scheduling:

  - `prepare_for_dispatch/1` - Returns `{workflow, [%Runnable{}]}` for dispatch
  - `apply_runnable/2` - Applies a completed runnable back to the workflow
  - `Invokable.execute/2` - Executes a runnable in isolation (no workflow access)

  ## Runtime Context

  Runtime context provides a way to inject external, runtime-scoped values (API keys,
  database connections, tenant IDs, feature flags) into workflow components without
  baking them into closures or the workflow graph.

  Components declare their context dependencies using `context/1` expressions in the
  `Runic` DSL:

      step = Runic.step(fn _x -> context(:api_key) end, name: :call_llm)

      rule = Runic.rule name: :gated do
        given(val: v)
        where(v > context(:threshold))
        then(fn %{val: v} -> {:ok, v} end)
      end

  Context is provided at runtime via `put_run_context/2` or the `:run_context` option:

      # Set context directly
      workflow = Workflow.put_run_context(workflow, %{
        call_llm: %{api_key: "sk-..."},
        _global: %{workspace_id: "ws1"}
      })

      # Or pass via options
      Workflow.react_until_satisfied(workflow, input,
        run_context: %{call_llm: %{api_key: "sk-..."}}
      )

  Context values are:

  - **Scoped by component name** with an optional `_global` key for shared values
  - **Not part of the workflow hash** — two workflows with different contexts are structurally identical
  - **Not serialized** in the event log or fact graph
  - **Resolved during the prepare phase** of the three-phase execution model

  Use `required_context_keys/1` and `validate_run_context/2` to introspect and validate
  context requirements before execution.

  ## Workflow Composition

  Workflows can be composed together using `merge/2` or by adding components with `add/3`:

      # Merge two workflows
      combined = Workflow.merge(workflow1, workflow2)

      # Add components dynamically
      workflow = Workflow.new()
        |> Workflow.add(step1)
        |> Workflow.add(step2, to: :step1)
        |> Workflow.add(join_step, to: [:branch_a, :branch_b])

  Any component implementing the `Runic.Transmutable` protocol can be merged into a workflow.

  Use `add/3` with `:to` for ordinary whole-value topology. Use its
  `:connections` option when source ports, target ports, safe projections, or
  structured target assembly are part of the authored contract. Connections
  remain on logical `:connects_to` edges while Runic lowers them into executable
  input-binding flow.

  Use `component_graph/1` to inspect authored relationships and `flow_graph/1`
  to inspect scheduler-visible `:flow` and `:fan_in` topology.

  ## Introspection APIs

  Query workflow structure and state:

      # List all components by type
      Workflow.steps(workflow)       # All Step structs
      Workflow.conditions(workflow)  # All Condition structs

      # Get components by name
      Workflow.get_component(workflow, :my_step)

      # Query execution state
      Workflow.is_runnable?(workflow)     # Any work pending?
      Workflow.next_runnables(workflow)   # List of {node, fact} pairs

      # Traverse workflow structure
      Workflow.next_steps(workflow, parent_step)  # Children of a step

  ## Result Extraction

  Extract results after workflow execution:

      # Structured results using output port contract (recommended)
      Workflow.results(workflow)                       # => %{total: 42.50}

      # Explicit component selection
      Workflow.results(workflow, [:add, :mult])         # => %{add: 6, mult: 10}

      # With options
      Workflow.results(workflow, [:price], facts: true) # => %{price: %Fact{}}
      Workflow.results(workflow, nil, all: true)         # => %{total: [v1, v2]}

      # Raw values (low-level)
      Workflow.raw_productions(workflow)           # All leaf outputs
      Workflow.raw_productions(workflow, :step_name)  # From specific component

      # Full Fact structs with ancestry
      Workflow.productions(workflow)

      # All facts including inputs
      Workflow.facts(workflow)

  ## Serialization

  Serialize workflows for persistence and visualization:

      # Build log for persistence
      log = Workflow.build_log(workflow)
      serialized = :erlang.term_to_binary(log)

      # Rebuild from log
      workflow = Workflow.from_log(:erlang.binary_to_term(serialized))

      # Visualization formats
      Workflow.to_mermaid(workflow)      # Mermaid flowchart
      Workflow.to_dot(workflow)          # Graphviz DOT format
      Workflow.to_cytoscape(workflow)    # Cytoscape.js JSON
      Workflow.to_edgelist(workflow)     # Edge list tuples

  ## When to Use Runic Workflows

  Runic Workflows are intended for use cases where your program is built or modified at runtime.
  They are useful for:

  - Complex data-dependent pipelines
  - Expert systems and rule engines
  - User-defined logical systems (low-code tools, DSLs)
  - Dynamic workflow composition at runtime

  If your model can be expressed in advance with compiled code using the usual control flow
  and concurrency tools available in Elixir/Erlang, Runic Workflows may not be necessary.
  There are performance trade-offs of doing more compilation and evaluation at runtime.

  See the [Cheatsheet](cheatsheet.html) and [Usage Rules](usage-rules.html) guides for more.
  """
  require Logger
  alias Runic.Closure
  alias Runic.Workflow.ReactionOccurred
  alias Runic.Component
  alias Runic.Transmutable
  alias Runic.Workflow.Components
  alias Runic.Workflow.Root
  alias Runic.Workflow.Step
  alias Runic.Workflow.Condition
  alias Runic.Workflow.Fact
  alias Runic.Workflow.FactRef
  alias Runic.Workflow.Rule
  alias Runic.Workflow.Join
  alias Runic.Workflow.Invokable
  alias Runic.Workflow.ComponentAdded
  alias Runic.Workflow.Connection
  alias Runic.Workflow.Definition
  alias Runic.Workflow.InputBinding
  alias Runic.Workflow.CallContract
  alias Runic.Workflow.ComponentRemoved
  alias Runic.Workflow.ReactionOccurred
  alias Runic.Workflow.Runnable
  alias Runic.Workflow.SchedulerPolicy
  alias Runic.Workflow.PolicyDriver
  alias Runic.Workflow.RunnableDispatched
  alias Runic.Workflow.RunnableCompleted
  alias Runic.Workflow.RunnableFailed
  alias Runic.Workflow.ExecutionUncertain
  alias Runic.Workflow.Execution
  alias Runic.Workflow.Private
  alias Runic.Workflow.Events.FactProduced
  alias Runic.Workflow.Events.ActivationConsumed
  alias Runic.Workflow.Events.ActivationSuppressed
  alias Runic.Workflow.Events.RunnableActivated
  alias Runic.Workflow.Events.ConditionSatisfied
  alias Runic.Workflow.Events.MapReduceTracked
  alias Runic.Workflow.Events.StateInitiated
  alias Runic.Workflow.Events.JoinFactReceived
  alias Runic.Workflow.Events.JoinCompleted
  alias Runic.Workflow.Events.JoinEdgeRelabeled
  alias Runic.Workflow.Events.FanOutFactEmitted
  alias Runic.Workflow.Events.FanInCompleted

  @type t() :: %__MODULE__{
          name: String.t(),
          graph: Multigraph.t(),
          call_sites_indexed?: boolean(),
          hash: Runic.Identity.t() | integer() | binary() | nil,
          # name -> component hash
          components: map(),
          # node_hash -> list(hook_functions)
          before_hooks: map(),
          after_hooks: map(),
          # hash of parent fact for fan_out -> path_to_fan_in e.g. [fan_out, step1, step2, fan_in]
          mapped: map(),
          # input_fact_hash -> MapSet.new([produced_facts])
          inputs: map(),
          # port contract for workflow boundary inputs (keyword list or nil)
          input_ports: keyword() | nil,
          # port contract for workflow boundary outputs (keyword list or nil)
          output_ports: keyword() | nil,
          # list of {matcher, policy_map} tuples for scheduler policies
          scheduler_policies: list(),
          # accumulated runnable lifecycle events for durable execution
          runnable_events: list(),
          # when true, apply_runnable/2 buffers events into uncommitted_events
          emit_events: boolean(),
          # runtime-scoped external values (secrets, tenant IDs, etc.) keyed by component name
          run_context: map()
        }

  @type runnable() :: {fun(), term()}

  defstruct name: nil,
            hash: nil,
            graph: nil,
            call_sites_indexed?: true,
            components: %{},
            before_hooks: %{},
            after_hooks: %{},
            mapped: %{},
            build_log: [],
            inputs: %{},
            input_ports: nil,
            output_ports: nil,
            scheduler_policies: [],
            runnable_events: [],
            emit_events: false,
            uncommitted_events: [],
            run_context: %{}

  @doc """
  Creates an empty workflow with no components.

  ## Example

      iex> alias Runic.Workflow
      iex> workflow = Workflow.new()
      iex> workflow.__struct__
      Runic.Workflow
  """
  def new(), do: new([])

  @doc """
  Constructs a new Runic Workflow with the given name or parameters.

  A workflow that declares `:input_ports`, `:output_ports`, or both is treated
  as an authored boundary when added to another workflow. Boundary output ports
  use `from: component_name` to identify the internal production exposed to
  downstream named connections.

  ## Examples

      iex> alias Runic.Workflow
      iex> workflow = Workflow.new(:my_workflow)
      iex> workflow.name
      :my_workflow
  """
  def new(name) when is_binary(name) or is_atom(name) do
    new(name: name)
  end

  def new(params) when is_list(params) or is_map(params) do
    struct!(__MODULE__, params)
    |> Map.put(:graph, new_graph())
    |> Map.put(:components, %{})
    |> Map.put(:before_hooks, %{})
    |> Map.put(:after_hooks, %{})
    |> Map.put(:build_log, [])
    |> Map.put(:inputs, %{})
    |> Map.put(:mapped, %{mapped_paths: MapSet.new()})
    |> Map.put_new(:scheduler_policies, [])
    |> Map.put_new(:runnable_events, [])
  end

  defp new_graph do
    Multigraph.new(
      vertex_identifier: &Components.vertex_id_of/1,
      multigraph: true
    )
    |> Multigraph.add_vertex(root(), :root)
  end

  @doc false
  def root(), do: Private.root()

  @doc """
  Replaces the workflow's scheduler policies list entirely.
  """
  @spec set_scheduler_policies(t(), list()) :: t()
  def set_scheduler_policies(%__MODULE__{} = workflow, policies) when is_list(policies) do
    %{workflow | scheduler_policies: policies}
  end

  @doc """
  Prepends a `{matcher, policy}` rule to the workflow's scheduler policies (higher priority).
  """
  @spec add_scheduler_policy(t(), term(), map()) :: t()
  def add_scheduler_policy(%__MODULE__{} = workflow, matcher, policy) when is_map(policy) do
    %{workflow | scheduler_policies: [{matcher, policy} | workflow.scheduler_policies]}
  end

  @doc """
  Appends a `{matcher, policy}` rule to the workflow's scheduler policies (lower priority).
  """
  @spec append_scheduler_policy(t(), term(), map()) :: t()
  def append_scheduler_policy(%__MODULE__{} = workflow, matcher, policy) when is_map(policy) do
    %{workflow | scheduler_policies: workflow.scheduler_policies ++ [{matcher, policy}]}
  end

  @doc """
  Merges the given context map into the workflow's run context.

  Run context provides external, runtime-scoped values (secrets, tenant IDs,
  database connections) to components during execution. Values are keyed by
  component name for scoped access, with an optional `:_global` key for
  values available to all components.

  Run context is NOT part of the workflow's content hash, NOT serialized
  in the event log, and NOT visible in the fact graph.

  ## Example

      workflow = Workflow.put_run_context(workflow, %{
        call_llm: %{api_key: "sk-..."},
        _global: %{workspace_id: "ws1"}
      })
  """
  @spec put_run_context(t(), map()) :: t()
  def put_run_context(%__MODULE__{} = workflow, context) when is_map(context) do
    %{workflow | run_context: Map.merge(workflow.run_context, context)}
  end

  @doc """
  Returns the full run context map.

  ## Example

      Workflow.get_run_context(workflow)
      # => %{call_llm: %{api_key: "sk-..."}, _global: %{workspace_id: "ws1"}}
  """
  @spec get_run_context(t()) :: map()
  def get_run_context(%__MODULE__{run_context: ctx}), do: ctx

  @doc """
  Returns the resolved run context for a specific component.

  Merges `_global` context (if any) with the component-specific context.
  Component-specific keys take precedence over global keys.

  ## Example

      Workflow.get_run_context(workflow, :call_llm)
      # => %{workspace_id: "ws1", api_key: "sk-..."}
  """
  @spec get_run_context(t(), atom() | String.t()) :: map()
  def get_run_context(%__MODULE__{run_context: ctx}, component_name) do
    global = Map.get(ctx, :_global, %{})
    component = Map.get(ctx, component_name, %{})
    Map.merge(global, component)
  end

  @doc """
  Returns a map of component names to their context key requirements.

  Only includes components that use `context/1` or `context/2` meta expressions.
  Components without context requirements are omitted.

  Keys are annotated with whether they have defaults:

  ## Example

      Workflow.required_context_keys(workflow)
      # => %{call_llm: [api_key: :required, model: {:optional, "gpt-4"}]}
  """
  @spec required_context_keys(t()) :: %{atom() => keyword()}
  def required_context_keys(%__MODULE__{graph: graph} = workflow) do
    for {_hash, vertex} <- graph.vertices,
        is_map_key(vertex, :meta_refs),
        refs = vertex.meta_refs,
        refs != [],
        context_refs =
          Enum.filter(
            refs,
            &(&1.kind == :context and
                not Runic.Workflow.Batch.provides_context?(workflow, vertex, &1.target))
          ),
        context_refs != [],
        name = resolve_component_name(workflow, vertex),
        not is_nil(name),
        reduce: %{} do
      acc ->
        entries =
          Enum.map(context_refs, fn ref ->
            case Map.get(ref, :default) do
              nil -> {ref.context_key, :required}
              default -> {ref.context_key, {:optional, default}}
            end
          end)

        existing = Map.get(acc, name, [])
        merged = Enum.uniq_by(existing ++ entries, &elem(&1, 0))
        Map.put(acc, name, merged)
    end
  end

  defp resolve_component_name(_workflow, %{name: name}) when not is_nil(name), do: name

  defp resolve_component_name(%__MODULE__{graph: graph}, vertex) do
    (Multigraph.in_edges(graph, vertex, by: :flow) ++
       Multigraph.in_edges(graph, vertex, by: :component_of))
    |> Enum.find_value(fn edge ->
      case edge.v1 do
        %Rule{name: name} -> name
        _ -> nil
      end
    end)
  end

  @doc """
  Validates that the given run_context satisfies all `context/1` references
  in the workflow.

  Returns `:ok` if all required keys are present, or `{:error, missing}` with
  a map of component names to their missing context keys. Keys with defaults
  (from `context/2`) are not reported as missing.

  ## Example

      Workflow.validate_run_context(workflow, %{call_llm: %{api_key: "sk-..."}})
      # => :ok

      Workflow.validate_run_context(workflow, %{})
      # => {:error, %{call_llm: [:api_key], db_query: [:repo, :tenant_id]}}
  """
  @spec validate_run_context(t(), map()) :: :ok | {:error, %{atom() => [atom()]}}
  def validate_run_context(%__MODULE__{} = workflow, context) when is_map(context) do
    required = required_context_keys(workflow)
    global = Map.get(context, :_global, %{})

    missing =
      for {component_name, entries} <- required,
          component_ctx = Map.get(context, component_name, %{}),
          available = Map.merge(global, component_ctx),
          # Only check keys marked as :required (no default)
          required_keys =
            for({k, :required} <- entries, !Map.has_key?(available, k), do: k),
          required_keys != [],
          into: %{} do
        {component_name, required_keys}
      end

    if map_size(missing) == 0, do: :ok, else: {:error, missing}
  end

  @doc """
  Executes a list of runnables with the given scheduler policies.

  Resolves each runnable's policy and executes through the PolicyDriver.
  For use by external schedulers calling `prepare_for_dispatch/1` directly.
  """
  @spec execute_with_policies([Runnable.t()], list()) :: [Runnable.t()]
  def execute_with_policies(runnables, policies) when is_list(runnables) do
    Enum.map(runnables, fn runnable ->
      policy = SchedulerPolicy.resolve(runnable, policies)
      PolicyDriver.execute(runnable, policy)
    end)
  end

  @doc """
  Appends runnable lifecycle events to the workflow's event accumulator.

  Used by schedulers to record `%RunnableDispatched{}`, `%RunnableCompleted{}`,
  and `%RunnableFailed{}` events produced by `PolicyDriver.execute/3` with
  `emit_events: true`.
  """
  @spec append_runnable_events(t(), list()) :: t()
  def append_runnable_events(%__MODULE__{} = workflow, events) when is_list(events) do
    %{workflow | runnable_events: workflow.runnable_events ++ events}
  end

  @doc """
  Identifies dispatched-but-not-completed runnables from the workflow's runnable events.

  Returns a list of `%RunnableDispatched{}` events that have no corresponding
  `%RunnableCompleted{}` or `%RunnableFailed{}` event. Useful for crash recovery
  to find in-flight work that needs to be re-dispatched.
  """
  @spec pending_runnables(t()) :: [RunnableDispatched.t()]
  def pending_runnables(%__MODULE__{runnable_events: events}) do
    {dispatched, resolved} =
      Enum.reduce(events, {%{}, MapSet.new()}, fn
        %RunnableDispatched{} = event, {d, r} ->
          key = {event.runnable_id, event.attempt}
          {Map.put(d, key, event), r}

        %RunnableCompleted{} = event, {d, r} ->
          {d, MapSet.put(r, event.runnable_id)}

        %RunnableFailed{} = event, {d, r} ->
          {d, MapSet.put(r, event.runnable_id)}

        _other, acc ->
          acc
      end)

    dispatched
    |> Enum.reject(fn {{runnable_id, _attempt}, _event} ->
      MapSet.member?(resolved, runnable_id)
    end)
    |> Enum.map(fn {_key, event} -> event end)
  end

  @doc """
  Adds a component to the workflow, connecting it to the parent step or root if no parent is specified.

  ## Examples

      iex> require Runic
      iex> alias Runic.Workflow
      iex> step = Runic.step(fn x -> x + 1 end, name: :add_one)
      iex> workflow = Workflow.new() |> Workflow.add(step)
      iex> Workflow.get_component(workflow, :add_one) |> Map.get(:name)
      :add_one

      iex> require Runic
      iex> alias Runic.Workflow
      iex> s1 = Runic.step(fn x -> x + 1 end, name: :first)
      iex> s2 = Runic.step(fn x -> x * 2 end, name: :second)
      iex> workflow = Workflow.new() |> Workflow.add(s1) |> Workflow.add(s2, to: :first)
      iex> workflow |> Workflow.react_until_satisfied(5) |> Workflow.raw_productions() |> Enum.sort()
      [6, 12]

  When `:to` is a list of parent names, a Join is created so the dependent step
  waits for all parents to produce facts before running:

      require Runic
      alias Runic.Workflow

      a_step = Runic.step(fn x -> x + 1 end, name: :a)
      b_step = Runic.step(fn x -> x * 2 end, name: :b)
      sum_step = Runic.step(fn a, b -> a + b end, name: :sum)

      workflow =
        Workflow.new()
        |> Workflow.add(a_step)
        |> Workflow.add(b_step)
        |> Workflow.add(sum_step, to: [:a, :b])

      result =
        workflow
        |> Workflow.react_until_satisfied(5)
        |> Workflow.raw_reactions()

      6 in result  # :a produced 5 + 1
      10 in result # :b produced 5 * 2
      16 in result # :sum produced 6 + 10

  ## Port Validation

  By default, `add/3` validates that the producer's output ports are type-compatible
  with the consumer's input ports. Control this with the `:validate` option:

  - `:error` (default) — raises `Runic.IncompatiblePortError` on type mismatch
  - `:warn` — logs a warning but allows the connection
  - `:off` — skips validation entirely (useful for prototyping)

      # Bypass validation during prototyping
      Workflow.add(workflow, step, to: :parent, validate: :off)

  Untyped components (all ports default to `type: :any`) always pass validation,
  preserving Runic's gradual typing philosophy.

  ## Named Port Connections

  Use `:connections` when multiple producers supply distinct target inputs or
  when a safe value path must be selected:

      Workflow.add(workflow, score,
        connections: [
          [from: {:order_source, :order}, to: :order],
          [from: {:customer_source, :customer}, to: :customer]
        ]
      )

  Each connection accepts:

  - `:from` — required `{source_component, source_port}`; alternatively pass a
    source component and a separate `:source_port`
  - `:to` — required target input port on the component being added
  - `:selector` — optional safe path read from the selected source value
  - `:target_path` — optional safe path assembled within the target port
  - `:id` — optional stable atom, string, or non-negative integer

  `:input_mode` is `:all` by default: all source producers must supply their
  values. With `:any`, each source producer binds all required target inputs
  separately. This mode is saved for replay and does not depend on value shape.
  Positional Rules receive a list in declared input order. Other multi-port
  non-Step components receive a map keyed by declared input names.
  Custom output schemas can select internal producers with `from: name_or_identity`.

  `:connections` and `:to` are mutually exclusive. Connections are validated as
  one target assignment, retained on logical `:connects_to` edges, and lowered
  through an internal `InputBinding` plus the existing `Join` when necessary.
  Generated binding nodes are linked with `:compiled_for`; they are not
  registered as authored components.

  A single declared source output port names the complete produced value. With
  multiple declared outputs, the runtime value must expose the port by map or
  keyword key, or by tuple/list position. `:selector` and `:target_path` accept
  only atom, string, and non-negative integer path segments.

  Multi-arity Steps receive bound values in declared input-port order, not
  connection declaration order. Required ports must all be bound and multiple
  assignments within one target port must use non-overlapping target paths.
  Direct whole-port bindings are type-checked; selectors and target paths change
  value shape, so their resulting values are left to runtime validation.

  See `Runic.Workflow.Connection`, the
  [Cheatsheet](cheatsheet.html#named-port-connections), and the
  [Usage Rules](usage-rules.html#prefer-connections-for-data-binding).

  ## Nested Workflow Boundaries

  A workflow that declares `input_ports`, `output_ports`, or both is treated as
  an authored nested component. Its boundary ports and child build log are
  stored as one versioned definition in the parent build log rather than
  flattening the child's construction events into the parent.

  An output port with `from: component_name` is compiled to that internal
  component's output node. It can be used as a downstream named connection and
  is the only internal production attributed to the child boundary. Output
  ports without `:from` remain valid for contract-only use but are not guessed
  when compiling downstream named connections.

      child =
        Workflow.new(
          name: :double,
          input_ports: [in: [type: :integer]],
          output_ports: [out: [type: :integer, from: :inner]]
        )
        |> Workflow.add(
          Runic.step(fn value -> value * 2 end,
            name: :inner,
            inputs: [in: [type: :integer]],
            outputs: [out: [type: :integer]]
          )
        )

      parent =
        Workflow.new(name: :parent)
        |> Workflow.add(source)
        |> Workflow.add(child,
          connections: [[from: {:source, :out}, to: :in]]
        )

  The parent build log stores one versioned definition for the child. Runtime
  facts, run context, hooks, and runnable state are excluded. Workflows without
  declared boundary ports retain inline composition behavior.

  See the [Cheatsheet](cheatsheet.html#nested-workflow-components) and
  [Usage Rules](usage-rules.html#prefer-explicit-boundaries-for-reusable-workflows).
  """
  def add(%__MODULE__{} = workflow, component, opts \\ []) do
    result =
      case Keyword.fetch(opts, :connections) do
        {:ok, connections} ->
          add_with_connections(workflow, component, connections, opts)

        :error ->
          if Keyword.has_key?(opts, :input_mode),
            do: raise(ArgumentError, ":input_mode requires :connections")

          add_to_parent(workflow, component, opts)
      end

    result
    |> Runic.Workflow.Batch.merge_definitions(component)
    |> Runic.Workflow.Batch.validate!()
  end

  defp add_to_parent(%__MODULE__{} = workflow, component, opts) do
    component = if workflow_boundary?(component), do: ensure_component(component), else: component

    case opts[:to] do
      nil ->
        # If no parent is specified, we assume the component is a root step
        parent_step = root()
        do_add_component(workflow, component, parent_step, opts)

      {component_name, _component_kind} = name
      when is_atom(component_name) or is_binary(component_name) ->
        parent_step = get_component!(workflow, name) |> List.first()

        do_add_component(workflow, component, parent_step, opts)

      component_name when is_atom(component_name) or is_binary(component_name) ->
        parent_step = get_component!(workflow, component_name)
        do_add_component(workflow, component, parent_step, opts)

      %Runic.Identity{} = hash ->
        parent_step = get_by_hash(workflow, hash)
        do_add_component(workflow, component, parent_step, opts)

      hash when is_integer(hash) ->
        parent_step = get_by_hash(workflow, hash)
        do_add_component(workflow, component, parent_step, opts)

      %{} = parent_step ->
        do_add_component(workflow, component, parent_step, opts)

      parent_steps when is_list(parent_steps) ->
        parent_steps = Enum.map(parent_steps, &get_component!(workflow, &1))

        do_add_component(workflow, component, parent_steps, opts)
    end
  end

  defp add_with_connections(workflow, component, connection_specs, opts) do
    if Keyword.has_key?(opts, :to) do
      raise ArgumentError, ":connections and :to are mutually exclusive"
    end

    component = ensure_component(component)
    connections = Connection.normalize_all!(connection_specs, component)
    resolved = Enum.map(connections, &resolve_connection!(workflow, &1))

    input_mode = Keyword.get(opts, :input_mode, :all)

    groups =
      case input_mode do
        :all ->
          [resolved]

        :any ->
          Enum.group_by(resolved, &Components.vertex_id_of(&1.source_node))
          |> Enum.sort_by(&elem(&1, 0))
          |> Enum.map(&elem(&1, 1))

        other ->
          raise ArgumentError, "input_mode must be :all or :any, got: #{inspect(other)}"
      end

    Enum.each(groups, &validate_connection_group!(component, &1, opts))
    validate_bound_call_contract!(component)

    workflow =
      Enum.reduce(groups, workflow, &lower_connection_group(&2, component, &1))
      |> draw_logical_connections(component, resolved)

    if Keyword.get(opts, :log, true) do
      events =
        Enum.map(build_events(component, nil, connections), &%{&1 | input_mode: input_mode})

      append_build_log(workflow, events)
    else
      workflow
    end
  end

  defp lower_connection_group(workflow, component, resolved) do
    connections = Enum.map(resolved, & &1.connection)

    source_nodes =
      resolved
      |> Enum.map(& &1.source_node)
      |> Enum.uniq_by(&Components.vertex_id_of/1)

    source_order = Enum.map(source_nodes, &Components.vertex_id_of/1)

    bindings =
      Enum.map(resolved, fn resolved_connection ->
        connection = resolved_connection.connection

        %{
          id: connection.id,
          source_hash: Components.vertex_id_of(resolved_connection.source_node),
          source_port: connection.source_port,
          source_port_index: resolved_connection.source_port_index,
          source_port_count: length(resolved_connection.source_outputs),
          target_port: connection.target_port,
          selector: connection.selector,
          target_path: connection.target_path
        }
      end)

    input_binding =
      InputBinding.new(
        target_component_hash: Component.hash(component),
        source_order: source_order,
        bindings: bindings,
        input_ports: Component.inputs(component),
        input_shape: bound_input_shape(component)
      )

    {workflow, binding_parent} = connect_binding_sources(workflow, source_nodes)

    workflow =
      workflow
      |> add_step(binding_parent, input_binding)
      |> then(&connect_component(&1, component, input_binding))
      |> draw_connection(component, input_binding, :compiled_for,
        properties: %{
          kind: :input_binding,
          connection_ids: Enum.map(connections, & &1.id)
        }
      )

    workflow
  end

  defp bound_input_shape(%Step{}), do: :positional

  defp bound_input_shape(%Rule{arity: arity}) when is_integer(arity) and arity > 1,
    do: :positional

  defp bound_input_shape(component) do
    if length(Component.inputs(component)) == 1, do: :positional, else: :named
  end

  @doc false
  def attach_child_occurrence(workflow, occurrence, parent, prepared) do
    workflow =
      Runic.Workflow.ChildInvocation.Occurrence.connect_prepared(
        occurrence,
        parent,
        workflow,
        prepared
      )

    events = build_events(occurrence, parent, nil)
    {append_build_log(workflow, events), events}
  end

  defp ensure_component(%__MODULE__{hash: nil} = workflow) do
    %{workflow | hash: Component.hash(workflow)}
  end

  defp ensure_component(%{__struct__: _} = component) do
    if Components.component?(component), do: component, else: transmute_component!(component)
  end

  defp ensure_component(component), do: transmute_component!(component)

  defp resolve_connection!(workflow, %Connection{} = connection) do
    source_component = resolve_component_ref!(workflow, connection.source)
    source_outputs = Component.outputs(source_component)

    source_port_index =
      Enum.find_index(source_outputs, fn {port_name, _schema} ->
        port_name == connection.source_port
      end)

    if is_nil(source_port_index) do
      raise ArgumentError,
            "component #{inspect(component_name(source_component))} has no output port #{inspect(connection.source_port)}"
    end

    source_node = output_node!(workflow, source_component, connection.source_port)

    endpoint_ports =
      workflow.graph
      |> Multigraph.out_edges(source_component, by: :component_of)
      |> Enum.filter(&(&1.properties[:kind] == :output and &1.v2.hash == source_node.hash))
      |> Enum.flat_map(&Map.get(&1.properties, :ports, []))

    endpoint_outputs =
      if endpoint_ports == [],
        do: source_outputs,
        else: Enum.filter(source_outputs, &(elem(&1, 0) in endpoint_ports))

    endpoint_index = Enum.find_index(endpoint_outputs, &(elem(&1, 0) == connection.source_port))

    if is_nil(endpoint_index),
      do:
        raise(
          ArgumentError,
          "output port #{inspect(connection.source_port)} has no matching producer port"
        )

    %{
      connection: connection,
      source_component: source_component,
      source_node: source_node,
      source_outputs: endpoint_outputs,
      source_port_index: endpoint_index
    }
  end

  defp resolve_component_ref!(workflow, %Runic.Identity{} = identity) do
    case get_by_hash(workflow, identity) do
      nil -> raise KeyError, message: "No component found with identity #{inspect(identity)}"
      component -> component
    end
  end

  defp resolve_component_ref!(_workflow, %{__struct__: _} = component), do: component

  defp resolve_component_ref!(workflow, hash) when is_integer(hash) do
    case get_by_hash(workflow, hash) do
      nil -> raise KeyError, message: "No component found with hash #{inspect(hash)}"
      component -> component
    end
  end

  defp resolve_component_ref!(workflow, {name, kind}) do
    workflow
    |> get_component!({name, kind})
    |> List.first()
  end

  defp resolve_component_ref!(workflow, name), do: get_component!(workflow, name)

  defp output_node!(workflow, component, source_port) do
    edges =
      workflow.graph
      |> Multigraph.out_edges(component, by: :component_of)
      |> Enum.filter(fn edge ->
        edge.properties[:kind] == :output and
          source_port in Map.get(edge.properties, :ports, [])
      end)

    edges = Enum.uniq_by(edges, &Components.vertex_id_of(&1.v2))

    case edges do
      [%{v2: node}] ->
        node

      [] when is_struct(component, __MODULE__) ->
        raise ArgumentError,
              "nested workflow #{inspect(component.name)} has no compiled output node for port #{inspect(source_port)}"

      [] ->
        if Enum.any?(
             Multigraph.out_edges(workflow.graph, component, by: :component_of),
             &(&1.properties[:kind] == :output)
           ),
           do:
             raise(
               ArgumentError,
               "output port #{inspect(source_port)} of #{inspect(component_name(component))} has no declared producer"
             )

        output_node!(workflow, component)

      _ ->
        raise ArgumentError,
              "component #{inspect(component_name(component))} has multiple output nodes for port #{inspect(source_port)}"
    end
  end

  defp output_node!(workflow, %Rule{} = rule) do
    Map.fetch!(workflow.graph.vertices, rule.reaction_hash)
  end

  defp output_node!(workflow, %Runic.Workflow.Map{name: name}) do
    case get_component!(workflow, {name, :leaf}) do
      [leaf] ->
        leaf

      leaves ->
        raise ArgumentError,
              "map #{inspect(name)} has #{length(leaves)} leaf nodes; its output port cannot be lowered unambiguously"
    end
  end

  defp output_node!(_workflow, %Runic.Workflow.Batch{fan_in: fan_in}), do: fan_in

  defp output_node!(_workflow, %Runic.Workflow.Reduce{fan_in: fan_in}), do: fan_in

  defp output_node!(workflow, component) do
    outputs =
      workflow.graph
      |> Multigraph.out_edges(component, by: :component_of)
      |> Enum.filter(&(&1.properties[:kind] == :output))
      |> Enum.uniq_by(&Components.vertex_id_of(&1.v2))

    case outputs do
      [%{v2: node}] ->
        node

      [] ->
        if Components.invokable?(component),
          do: component,
          else: output_node_from_ownership!(workflow, component)

      _ ->
        raise ArgumentError,
              "component #{inspect(component_name(component))} has multiple public output producers; re-export through an explicit forwarding component"
    end
  end

  defp output_node_from_ownership!(workflow, component) do
    preferred_kinds = [:output, :reaction, :leaf, :fan_in, :accumulator, :step]

    edges =
      workflow.graph
      |> Multigraph.out_edges(component, by: :component_of)
      |> Enum.sort_by(fn edge ->
        Enum.find_index(preferred_kinds, &(&1 == edge.properties[:kind])) ||
          length(preferred_kinds)
      end)

    case edges do
      [%{v2: node}] ->
        node

      [] ->
        raise ArgumentError,
              "cannot determine output node for #{inspect(component_name(component))}"

      [%{v2: node} = first | rest] ->
        kind = first.properties[:kind]

        if Enum.any?(rest, &(&1.properties[:kind] == kind)) do
          raise ArgumentError,
                "component #{inspect(component_name(component))} has multiple #{inspect(kind)} output nodes"
        else
          node
        end
    end
  end

  defp connect_binding_sources(workflow, [source_node]), do: {workflow, source_node}

  defp connect_binding_sources(workflow, source_nodes) do
    join = source_nodes |> Enum.map(&Components.vertex_id_of/1) |> Join.new()
    {add_step(workflow, source_nodes, join), join}
  end

  defp draw_logical_connections(workflow, component, resolved) do
    resolved
    |> Enum.group_by(&Component.hash(&1.source_component))
    |> Enum.reduce(workflow, fn {_source_hash, source_connections}, wrk ->
      source_component = source_connections |> List.first() |> Map.fetch!(:source_component)
      connections = Enum.map(source_connections, & &1.connection)

      draw_connection(wrk, source_component, component, :connects_to,
        properties: %{kind: :port_binding, connections: connections}
      )
    end)
  end

  defp validate_connection_group!(component, resolved, opts) do
    inputs = Component.inputs(component)

    Enum.each(resolved, fn %{connection: connection, source_component: producer} ->
      target_schema = Keyword.get(inputs, connection.target_port)

      if is_nil(target_schema) do
        raise ArgumentError,
              "component #{inspect(component_name(component))} has no input port #{inspect(connection.target_port)}"
      end

      source_schema = Keyword.fetch!(Component.outputs(producer), connection.source_port)

      validate_connection_types!(
        producer,
        component,
        source_schema,
        target_schema,
        connection,
        opts
      )
    end)

    assigned_ports = resolved |> Enum.map(& &1.connection.target_port) |> MapSet.new()

    missing_ports =
      inputs
      |> Enum.filter(fn {_port, schema} -> Keyword.get(schema, :required, true) end)
      |> Enum.map(&elem(&1, 0))
      |> Enum.reject(&MapSet.member?(assigned_ports, &1))

    if missing_ports != [] do
      raise ArgumentError,
            "component #{inspect(component_name(component))} has unassigned required input ports: #{inspect(missing_ports)}"
    end

    validate_target_paths!(resolved)
  end

  defp validate_target_paths!(resolved) do
    resolved
    |> Enum.group_by(& &1.connection.target_port, & &1.connection.target_path)
    |> Enum.each(fn {port, paths} ->
      # In list order a path precedes all its descendants. If it overlaps
      # any other assignment, it must overlap its immediate successor.
      paths |> Enum.sort() |> check_adjacent_paths!(port)
    end)
  end

  defp check_adjacent_paths!([left, right | _] = paths, port) do
    if List.starts_with?(right, left) do
      raise ArgumentError,
            "target port #{inspect(port)} has overlapping assignments at #{inspect(left)} and #{inspect(right)}"
    end

    check_adjacent_paths!(tl(paths), port)
  end

  defp check_adjacent_paths!(_paths, _port), do: :ok

  defp validate_connection_types!(
         producer,
         consumer,
         source_schema,
         target_schema,
         connection,
         opts
       ) do
    validation = Keyword.get(opts, :validate, :error)
    producer_type = Keyword.get(source_schema, :type, :any)
    consumer_type = Keyword.get(target_schema, :type, :any)

    routed? = connection.selector != [] or connection.target_path != []

    compatible? =
      routed? or Component.TypeCompatibility.types_compatible?(producer_type, consumer_type)

    case {validation, compatible?} do
      {:off, _} ->
        :ok

      {_, true} ->
        :ok

      {:warn, false} ->
        Logger.warning(
          "Port incompatibility connecting #{inspect(component_name(consumer))}.#{connection.target_port} to #{inspect(component_name(producer))}.#{connection.source_port}: #{inspect({producer_type, consumer_type})}"
        )

      {:error, false} ->
        raise Runic.IncompatiblePortError,
          producer: producer,
          consumer: consumer,
          reasons: [{:type_mismatch, producer_type, consumer_type}]
    end
  end

  defp validate_bound_call_contract!(%Step{} = step) do
    input_count = length(Component.inputs(step))
    contract = CallContract.for_step(step)

    case contract.style do
      :zero_arity when input_count != 0 ->
        raise ArgumentError,
              "port-bound zero-arity step #{inspect(step.name)} cannot declare input ports"

      :single_input when input_count != 1 ->
        raise ArgumentError,
              "port-bound step #{inspect(step.name)} declares #{input_count} inputs but its work function accepts one input"

      :positional when input_count != contract.authored_arity ->
        raise ArgumentError,
              "port-bound step #{inspect(step.name)} declares #{input_count} inputs but its work function accepts #{contract.authored_arity} positional inputs"

      :input_and_context when input_count != 1 or contract.compiled_arity != 2 ->
        raise ArgumentError,
              "context-bound step #{inspect(step.name)} must declare one input and compile to an arity-2 work function"

      _ ->
        :ok
    end
  end

  defp validate_bound_call_contract!(%Rule{arity: arity} = rule)
       when is_integer(arity) and arity > 1 do
    if length(Component.inputs(rule)) != arity do
      raise ArgumentError,
            "port-bound rule #{inspect(rule.name)} must declare #{arity} positional input ports"
    end
  end

  defp validate_bound_call_contract!(_component), do: :ok

  defp do_add_component(workflow, component, parents, opts) when is_list(parents) do
    if Keyword.get(opts, :join_parents, false) do
      validate_ports(component, parents, opts)
      routed = whole_connection_parent!(workflow, component, parents)
      join = Join.new(Enum.map(routed, &Components.vertex_id_of/1))
      workflow = add_step(workflow, routed, join)

      workflow =
        do_add_component_unjoined(workflow, component, join, Keyword.put(opts, :log, false))

      if Keyword.get(opts, :log, true) do
        events = Enum.map(build_events(component, parents, nil), &%{&1 | join_parents: true})
        append_build_log(workflow, events)
      else
        workflow
      end
    else
      do_add_component_unjoined(workflow, component, parents, opts)
    end
  end

  defp do_add_component(workflow, component, parent, opts),
    do: do_add_component_unjoined(workflow, component, parent, opts)

  defp do_add_component_unjoined(%__MODULE__{} = workflow, component, parent, opts) do
    should_log = Keyword.get(opts, :log, true)

    case {component, parent} do
      {%{__struct__: _struct}, %Root{}} ->
        if Components.component?(component) do
          workflow = connect_component(workflow, component, parent)

          if should_log do
            append_build_log(workflow, component, parent)
          else
            workflow
          end
        else
          component
          |> transmute_component!()
          |> then(&do_add_component(workflow, &1, parent, opts))
        end

      {%{__struct__: _struct} = component, _parent} ->
        if Components.component?(component) do
          validate_ports(component, parent, opts)

          workflow =
            workflow
            |> connect_component(component, whole_connection_parent!(workflow, component, parent))
            |> maybe_draw_connects_to(component, parent)

          if should_log do
            append_build_log(workflow, component, parent)
          else
            workflow
          end
        else
          component
          |> transmute_component!()
          |> then(&do_add_component(workflow, &1, parent, opts))
        end

      _otherwise ->
        component
        |> transmute_component!()
        |> then(&do_add_component(workflow, &1, parent, opts))
    end
  end

  defp whole_connection_parent!(_workflow, component, parent)
       when is_struct(component, Runic.Workflow.ChildInvocation.Occurrence), do: parent

  defp whole_connection_parent!(workflow, component, parents) when is_list(parents),
    do: Enum.map(parents, &whole_connection_parent!(workflow, component, &1))

  # A state machine is a definition vertex. Its accumulator is the producer
  # of the public state value, including when it feeds a grouped Join.
  defp whole_connection_parent!(_workflow, _component, %Runic.Workflow.StateMachine{} = machine),
    do: machine.accumulator

  defp whole_connection_parent!(workflow, _component, parent) do
    exports =
      Multigraph.out_edges(workflow.graph, parent, by: :component_of)
      |> Enum.filter(&(&1.properties[:kind] == :output))
      |> Enum.uniq_by(&Components.vertex_id_of(&1.v2))

    case exports do
      [%{v2: node}] ->
        node

      [] when is_struct(parent, __MODULE__) ->
        raise ArgumentError,
              "nested workflow #{inspect(parent.name)} has no public output producer; declare output :from and use :connections"

      [] ->
        parent

      _ ->
        raise ArgumentError,
              "component #{inspect(component_name(parent))} has multiple public producers; use :connections to select a port"
    end
  end

  defp transmute_component!(component) do
    transmuted = Transmutable.to_component(component)

    if transmuted == component do
      raise ArgumentError,
            "cannot add #{inspect(component)} as a Runic workflow component because it does not implement the Runic.Component protocol and cannot be transmuted into a different component"
    end

    transmuted
  end

  defp connect_component(workflow, component, %Runic.Workflow.Batch{fan_in: fan_in}) do
    connect_component(workflow, component, fan_in)
  end

  defp connect_component(
         %__MODULE__{} = workflow,
         %__MODULE__{input_ports: input_ports, output_ports: output_ports} = child,
         parent
       )
       when not is_nil(input_ports) or not is_nil(output_ports) do
    parent_build_log = workflow.build_log

    %__MODULE__{} = workflow = Component.connect(child, parent, workflow)

    workflow = %{
      workflow
      | build_log: parent_build_log,
        graph: Multigraph.add_vertex(workflow.graph, child)
    }

    workflow
    |> register_component(child)
    |> register_workflow_outputs(child)
  end

  defp connect_component(%__MODULE__{} = workflow, component, parent) do
    workflow
    |> then(&Component.connect(component, parent, &1))
    |> register_declared_outputs(component)
  end

  defp register_workflow_outputs(workflow, child), do: register_declared_outputs(workflow, child)

  defp register_declared_outputs(workflow, child) do
    output_ports = Component.outputs(child)

    outputs =
      for {port, opts} <- output_ports || [],
          is_list(opts),
          {:ok, source_name} <- [Keyword.fetch(opts, :from)] do
        source_component = resolve_component_ref!(workflow, source_name)
        output_node = output_node!(workflow, source_component)
        {output_node, port, source_name}
      end

    outputs
    |> Enum.group_by(fn {output_node, _port, _source_name} ->
      Components.vertex_id_of(output_node)
    end)
    |> Enum.reduce(workflow, fn {_output_hash, grouped_outputs}, acc ->
      [{output_node, _port, _source_name} | _] = grouped_outputs

      draw_connection(acc, child, output_node, :component_of,
        properties: %{
          kind: :output,
          ports: Enum.map(grouped_outputs, &elem(&1, 1)),
          sources: Enum.map(grouped_outputs, &elem(&1, 2))
        }
      )
    end)
    |> validate_exported_ports!(child)
  end

  defp validate_exported_ports!(workflow, %__MODULE__{}), do: workflow

  defp validate_exported_ports!(workflow, component) do
    edges =
      Multigraph.out_edges(workflow.graph, component, by: :component_of)
      |> Enum.filter(&(&1.properties[:kind] == :output))

    if edges != [] do
      ports = Enum.flat_map(edges, &Map.get(&1.properties, :ports, []))

      for {port, _} <- Component.outputs(component), port not in ports do
        raise ArgumentError,
              "output port #{inspect(port)} of #{inspect(component_name(component))} has no declared producer; declare :from for every exported port"
      end
    end

    workflow
  end

  defp validate_ports(consumer, parents, opts) when is_list(parents) do
    Enum.each(parents, fn parent -> validate_ports(consumer, parent, opts) end)
  end

  defp validate_ports(consumer, producer, opts) do
    validation = Keyword.get(opts, :validate, :error)

    if validation == :off or Component.impl_for(producer) == nil do
      :ok
    else
      producer_outputs = Component.outputs(producer)
      consumer_inputs = Component.inputs(consumer)

      case Component.TypeCompatibility.ports_compatible?(producer_outputs, consumer_inputs) do
        {:ok, _} ->
          :ok

        {:error, reasons} ->
          case validation do
            :warn ->
              Logger.warning(
                "Port incompatibility connecting #{inspect(component_name(consumer))} to #{inspect(component_name(producer))}: #{inspect(reasons)}"
              )

            :error ->
              raise Runic.IncompatiblePortError,
                producer: producer,
                consumer: consumer,
                reasons: reasons
          end
      end
    end
  end

  defp component_name(%{name: name}) when not is_nil(name), do: name
  defp component_name(%{hash: hash}), do: hash
  defp component_name(other), do: inspect(other)

  defp maybe_draw_connects_to(workflow, component, _parent)
       when is_struct(component, Runic.Workflow.ChildInvocation.Occurrence), do: workflow

  defp maybe_draw_connects_to(workflow, component, parents) when is_list(parents) do
    Enum.reduce(parents, workflow, fn parent, wrk ->
      maybe_draw_connects_to(wrk, component, parent)
    end)
  end

  defp maybe_draw_connects_to(workflow, _component, %Root{}), do: workflow

  defp maybe_draw_connects_to(workflow, component, parent) do
    parent_component = find_owning_component(workflow, parent)

    if parent_component do
      Private.draw_connection(workflow, parent_component, component, :connects_to)
    else
      workflow
    end
  end

  defp find_owning_component(%__MODULE__{components: components, graph: g}, node) do
    node_hash = if is_map(node) and Map.has_key?(node, :hash), do: node.hash, else: nil

    case Enum.find(components, fn {_name, hash} -> hash == node_hash end) do
      {_name, hash} ->
        Map.get(g.vertices, hash)

      nil ->
        # The node might be a sub-component; find the component that owns it via :component_of
        case Multigraph.in_edges(g, node, by: :component_of) do
          [%{v1: owner} | _] -> owner
          _ -> nil
        end
    end
  end

  @doc """
  Adds a component to the workflow and returns the updated workflow along with
  the `%ComponentAdded{}` events produced.

  This is useful for event-sourced workflow construction where you need to
  capture the events for later replay via `apply_events/2`.

  ## Example

      require Runic
      alias Runic.Workflow

      step = Runic.step(fn x -> x + 1 end, name: :add_one)
      {workflow, events} = Workflow.add_with_events(Workflow.new(), step)

      # Events can rebuild the same workflow
      rebuilt = Workflow.apply_events(Workflow.new(), events)
  """
  def add_with_events(%__MODULE__{} = workflow, component, opts \\ []) do
    component = if workflow_boundary?(component), do: ensure_component(component), else: component
    to = opts[:to]

    connections =
      case Keyword.fetch(opts, :connections) do
        {:ok, connection_specs} -> Connection.normalize_all!(connection_specs, component)
        :error -> nil
      end

    events =
      Enum.map(build_events(component, to, connections), fn event ->
        %{
          event
          | input_mode: Keyword.get(opts, :input_mode, :all),
            join_parents: Keyword.get(opts, :join_parents, false)
        }
      end)

    workflow =
      workflow
      |> add(component, Keyword.put(opts, :log, false))
      |> append_build_log(events)

    {workflow, events}
  end

  defp build_events(component, parent, connections) do
    closure = Map.get(component, :closure)
    workflow_definition = workflow_definition(component)

    [
      %ComponentAdded{
        closure: closure,
        name: component.name,
        to: durable_parent_ref(parent),
        connections: connections,
        input_ports: declared_ports(component, :inputs),
        output_ports: declared_ports(component, :outputs),
        workflow_definition: workflow_definition,
        hash: Map.get(component, :hash),
        node_ids: producer_ids(component),
        # Backward compatibility: also set source/bindings for old deserialization
        source: if(workflow_definition, do: nil, else: Component.source(component)),
        bindings: if(closure, do: closure.bindings, else: Map.get(component, :bindings, %{}))
      }
    ]
  end

  defp workflow_definition(%__MODULE__{} = workflow) do
    if workflow_boundary?(workflow), do: Definition.from_workflow(workflow)
  end

  defp workflow_definition(_component), do: nil

  defp declared_ports(component, field) when is_map(component) do
    if Map.has_key?(component, field), do: Map.get(component, field)
  end

  defp workflow_boundary?(%__MODULE__{input_ports: input_ports, output_ports: output_ports}),
    do: not is_nil(input_ports) or not is_nil(output_ports)

  defp workflow_boundary?(_component), do: false

  defp durable_parent_ref(parents) when is_list(parents),
    do: Enum.map(parents, &durable_parent_ref/1)

  defp durable_parent_ref(%Root{}), do: nil
  defp durable_parent_ref(%{name: name}), do: name
  defp durable_parent_ref(parent), do: parent

  defp append_build_log(%__MODULE__{build_log: bl} = workflow, events) when is_list(events) do
    %__MODULE__{
      workflow
      | build_log: Enum.reverse(events) ++ bl
    }
  end

  defp append_build_log(%__MODULE__{} = workflow, component, parent),
    do: do_append_build_log(workflow, component, durable_parent_ref(parent))

  defp do_append_build_log(%__MODULE__{build_log: bl} = workflow, component, parent) do
    [event] = build_events(component, parent, nil)

    %__MODULE__{
      workflow
      | build_log: [event | bl]
    }
  end

  @doc """
  Returns a list of `%ComponentAdded{}` events for serialization and recovery.

  Use with `from_log/1` to persist and rebuild workflows.

  ## Example

      require Runic
      alias Runic.Workflow

      step = Runic.step(fn x -> x * 2 end, name: :double)
      workflow = Workflow.new() |> Workflow.add(step)

      # Get the build log for serialization
      log = Workflow.build_log(workflow)
      serialized = :erlang.term_to_binary(log)

      # Later, rebuild from log
      restored_log = :erlang.binary_to_term(serialized)
      restored = Workflow.from_log(restored_log)

  ## Returns

  A list of `%ComponentAdded{}` events in order of addition, each containing
  the closure needed to rebuild the component.
  """
  def build_log(wrk) do
    # BFS reduce the graph following only flow edges and accumulate into a list of ComponentAdded events
    # Or accumulate connections of added components in graph by keeping the source with a `component_of` edge to invokables.
    Enum.reverse(wrk.build_log)
  end

  @doc """
  Applies a single `%ComponentAdded{}` event to the workflow, adding the
  component described by the event.

  Part of the event sourcing system — use with events captured from
  `add_with_events/2` or `build_log/1` to reconstruct a workflow incrementally.
  """
  def apply_event(%__MODULE__{} = wrk, %ComponentAdded{} = event) do
    component = component_from_added(event)

    add_component_event(wrk, component, event)
  end

  def apply_event(%__MODULE__{} = wf, %FactProduced{} = e) do
    fact =
      Fact.new(
        hash: e.hash,
        content_digest: e.content_digest,
        payload_digest: e.payload_digest,
        value: e.value,
        ancestry: e.ancestry,
        causal_ancestry: e.causal_ancestry,
        meta: e.meta
      )

    wf = log_fact(wf, fact)

    case e.ancestry do
      {producer_hash, _parent_fact_hash} ->
        producer = Map.get(wf.graph.vertices, producer_hash)

        if producer do
          wf
          |> draw_connection(producer, fact, e.producer_label, weight: e.weight || 0)
          |> maybe_track_latest_state_fact(e)
        else
          wf
        end

      nil ->
        wf
    end
  end

  def apply_event(%__MODULE__{} = wf, %ActivationConsumed{} = e) do
    node = Map.get(wf.graph.vertices, e.node_hash)
    fact = Map.get(wf.graph.vertices, e.fact_hash)

    if node && fact do
      mark_runnable_as_ran(wf, node, fact)
    else
      wf
    end
  end

  def apply_event(%__MODULE__{} = wf, %ActivationSuppressed{} = e) do
    node = Map.get(wf.graph.vertices, e.node_hash)
    fact = Map.get(wf.graph.vertices, e.fact_hash)

    if node && fact do
      case Multigraph.update_labelled_edge(wf.graph, fact, node, e.from_label,
             label: :upstream_failed
           ) do
        %Multigraph{} = updated -> %{wf | graph: updated}
        {:error, :no_such_edge} -> wf
      end
    else
      wf
    end
  end

  def apply_event(%__MODULE__{} = wf, %ConditionSatisfied{} = e) do
    fact = Map.get(wf.graph.vertices, e.fact_hash)
    cond_node = Map.get(wf.graph.vertices, e.condition_hash)

    if fact && cond_node do
      draw_connection(wf, fact, cond_node, :satisfied, weight: e.weight || 0)
    else
      wf
    end
  end

  def apply_event(%__MODULE__{} = wf, %RunnableActivated{} = e) do
    fact = Map.get(wf.graph.vertices, e.fact_hash)
    node = Map.get(wf.graph.vertices, e.node_hash)

    if fact && node do
      draw_connection(wf, fact, node, e.activation_kind)
    else
      wf
    end
  end

  def apply_event(%__MODULE__{} = wf, %MapReduceTracked{} = e) do
    seen_key = {e.source_fact_hash, e.step_hash}
    seen = Map.get(wf.mapped, seen_key, %{})
    seen = Map.put(seen, e.fan_out_fact_hash, e.result_fact_hash)

    mapped =
      wf.mapped
      |> Map.put(seen_key, seen)
      |> Map.put({:fan_out_for_batch, e.source_fact_hash}, e.fan_out_hash)

    %{wf | mapped: mapped}
  end

  def apply_event(%__MODULE__{} = wf, %StateInitiated{} = e) do
    init_fact = Fact.new(hash: e.init_fact_hash, value: e.init_value, ancestry: e.init_ancestry)
    acc = Map.get(wf.graph.vertices, e.accumulator_hash)

    if acc do
      wf
      |> log_fact(init_fact)
      |> draw_connection(acc, init_fact, :state_initiated, weight: e.weight || 0)
    else
      wf
    end
  end

  def apply_event(%__MODULE__{} = wf, %JoinFactReceived{} = e) do
    fact = Map.get(wf.graph.vertices, e.fact_hash)
    join = Map.get(wf.graph.vertices, e.join_hash)

    if fact && join do
      draw_connection(wf, fact, join, :joined, weight: e.weight || 0)
    else
      wf
    end
  end

  def apply_event(%__MODULE__{} = wf, %JoinCompleted{} = e) do
    join = Map.get(wf.graph.vertices, e.join_hash)

    result_fact =
      Fact.new(hash: e.result_fact_hash, value: e.result_value, ancestry: e.result_ancestry)

    if join do
      wf
      |> log_fact(result_fact)
      |> draw_connection(join, result_fact, :produced,
        weight: e.weight || 0,
        properties: %{join_contribution_fact_hashes: Map.get(e, :contribution_fact_hashes)}
      )
    else
      wf
    end
  end

  def apply_event(%__MODULE__{} = wf, %JoinEdgeRelabeled{} = e) do
    fact = Map.get(wf.graph.vertices, e.fact_hash)
    join = Map.get(wf.graph.vertices, e.join_hash)

    if fact && join do
      case Multigraph.update_labelled_edge(wf.graph, fact, join, e.from_label, label: e.to_label) do
        %Multigraph{} = updated -> %{wf | graph: updated}
        _ -> wf
      end
    else
      wf
    end
  end

  def apply_event(%__MODULE__{} = wf, %FanOutFactEmitted{} = e) do
    fact =
      Fact.new(
        hash: e.emitted_fact_hash,
        content_digest: e.emitted_content_digest,
        payload_digest: e.emitted_payload_digest,
        value: e.emitted_value,
        meta: Map.get(e, :emitted_meta, %{}),
        ancestry: e.emitted_ancestry,
        causal_ancestry: e.emitted_causal_ancestry
      )

    fan_out = Map.get(wf.graph.vertices, e.fan_out_hash)

    wf = log_fact(wf, fact)

    wf =
      if fan_out do
        draw_connection(wf, fan_out, fact, :fan_out, weight: e.weight || 0)
      else
        wf
      end

    # Update mapped tracking for downstream FanIn coordination
    key = {e.source_fact_hash, e.fan_out_hash}
    expected = Map.get(wf.mapped, key, [])
    %{wf | mapped: Map.put(wf.mapped, key, [e.emitted_fact_hash | expected])}
  end

  def apply_event(%__MODULE__{} = wf, %FanInCompleted{} = e) do
    fan_in = Map.get(wf.graph.vertices, e.fan_in_hash)

    result_fact =
      Fact.new(hash: e.result_fact_hash, value: e.result_value, ancestry: e.result_ancestry)

    if fan_in do
      wf
      |> log_fact(result_fact)
      |> draw_connection(fan_in, result_fact, :reduced, weight: e.weight || 0)
      |> fan_in_mark_completed(e)
      |> fan_in_cleanup_mapped(e)
    else
      wf
    end
  end

  # Fallback: protocol dispatch for custom events from external Invokable implementations
  def apply_event(%__MODULE__{} = wf, event) when is_struct(event) do
    Runic.Workflow.EventApplicator.apply(event, wf)
  end

  # Lean replay: creates FactRef instead of Fact when value was stripped.
  # Falls back to full Fact for legacy events that still carry values (migration).
  defp apply_event_lean(%__MODULE__{} = wf, %FactProduced{value: nil} = e) do
    ref = %FactRef{
      id: if(is_struct(e.hash, Runic.Identity), do: e.hash),
      content_digest: e.content_digest,
      payload_digest: e.payload_digest,
      hash: e.hash,
      ancestry: e.ancestry,
      causal_ancestry: e.causal_ancestry,
      meta: e.meta
    }

    wf = log_fact(wf, ref)

    case e.ancestry do
      {producer_hash, _parent_fact_hash} ->
        producer = Map.get(wf.graph.vertices, producer_hash)

        if producer do
          wf
          |> draw_connection(producer, ref, e.producer_label, weight: e.weight || 0)
          |> maybe_track_latest_state_fact(e)
        else
          wf
        end

      nil ->
        wf
    end
  end

  defp apply_event_lean(%__MODULE__{} = wf, %FactProduced{} = e) do
    apply_event(wf, e)
  end

  defp maybe_track_latest_state_fact(%__MODULE__{} = wf, %FactProduced{
         producer_label: :state_produced,
         ancestry: {producer_hash, _parent_fact_hash},
         hash: fact_hash
       }) do
    %{wf | mapped: Map.put(wf.mapped, {:latest_state_fact, producer_hash}, fact_hash)}
  end

  defp maybe_track_latest_state_fact(%__MODULE__{} = wf, _event), do: wf

  defp fan_in_mark_completed(%__MODULE__{} = wf, %FanInCompleted{} = e) do
    completed_key = {:fan_in_completed, e.source_fact_hash, e.fan_in_hash}
    %{wf | mapped: Map.put(wf.mapped, completed_key, true)}
  end

  defp fan_in_cleanup_mapped(%__MODULE__{} = wf, %FanInCompleted{} = e) do
    mapped =
      wf.mapped
      |> Map.delete(e.expected_key)
      |> Map.delete(e.seen_key)
      |> Map.delete({:fan_out_for_batch, e.source_fact_hash})

    %{wf | mapped: mapped}
  end

  @doc """
  Applies a list of `%ComponentAdded{}` events to the workflow.

  Batch version of `apply_event/2`. Events are applied in order via `Enum.reduce/3`.

  ## Example

      require Runic
      alias Runic.Workflow

      step1 = Runic.step(fn x -> x + 1 end, name: :add_one)
      step2 = Runic.step(fn x -> x * 2 end, name: :double)

      {workflow, events1} = Workflow.add_with_events(Workflow.new(), step1)
      {_workflow, events2} = Workflow.add_with_events(workflow, step2, to: :add_one)

      rebuilt = Workflow.apply_events(Workflow.new(), events1 ++ events2)
  """
  def apply_events(%__MODULE__{} = wrk, events) when is_list(events) do
    fold_events(events, wrk, &apply_event/2)
  end

  # Only adjacent legacy additions need lookahead. Carry a single pending
  # component across journal pages and apply runtime events immediately.
  defp fold_events(events, initial, apply_one) do
    {workflow, pending} =
      Enum.reduce(events, {initial, nil}, fn
        %ComponentAdded{} = event, {workflow, nil} ->
          {workflow, event}

        %ComponentAdded{} = event, {workflow, previous} ->
          if legacy_group_member?(previous, event) do
            parents = Enum.uniq(List.wrap(previous.to) ++ List.wrap(event.to))
            {workflow, %{previous | to: parents}}
          else
            {apply_one.(workflow, previous), event}
          end

        event, {workflow, pending} ->
          workflow = if pending, do: apply_one.(workflow, pending), else: workflow
          {apply_one.(workflow, event), nil}
      end)

    if pending, do: apply_one.(workflow, pending), else: workflow
  end

  defp legacy_group_member?(%ComponentAdded{} = previous, %ComponentAdded{} = event) do
    not is_nil(previous.to) and not is_nil(event.to) and
      is_nil(Map.get(previous, :connections)) and is_nil(Map.get(event, :connections)) and
      Map.get(previous, :join_parents) != true and Map.get(event, :join_parents) != true and
      component_event_identity(previous) == component_event_identity(event) and
      event.to not in List.wrap(previous.to)
  end

  defp component_event_identity(%ComponentAdded{hash: hash}) when not is_nil(hash),
    do: {:hash, hash}

  defp component_event_identity(%ComponentAdded{name: name}), do: {:name, name}

  defp add_component_event(workflow, component, %ComponentAdded{} = event) do
    # Old keyword factories could share a condition or reaction across
    # different bindings. An existing path cannot safely represent both.
    if match?(%Rule{legacy_node_ids: ids} when is_map(ids), component) and
         not Map.has_key?(workflow.graph.vertices, component.hash) do
      for id <- [component.condition_hash, component.reaction_hash],
          Map.has_key?(workflow.graph.vertices, id) do
        raise Runic.Workflow.ReplayError,
          event: ComponentAdded,
          node_hash: id,
          reason: :ambiguous_replay_node
      end
    end

    case Map.get(event, :connections) do
      connections when is_list(connections) and connections != [] ->
        add(workflow, component,
          connections: connections,
          input_mode: Map.get(event, :input_mode) || :all
        )

      _ ->
        add(workflow, component, to: event.to, join_parents: Map.get(event, :join_parents, false))
    end
  end

  defp component_from_added(
         %ComponentAdded{source: source, bindings: bindings, closure: closure} = event
       ) do
    workflow_definition = Map.get(event, :workflow_definition)

    component =
      cond do
        match?(%Definition{}, workflow_definition) ->
          Definition.rebuild(workflow_definition)

        # New format: use closure if available
        not is_nil(closure) ->
          {comp, _} = Closure.eval(closure)
          # The recorded closure is the authored definition; evaluation may
          # reconstruct it with different binding metadata or macro context.
          Map.replace(comp, :closure, closure)

        # Old format: source + bindings with __caller_context__
        not is_nil(source) ->
          component_from_source_and_bindings(source, bindings)

        # Fallback: shouldn't happen
        true ->
          raise "ComponentAdded event has no reconstructable component definition"
      end

    component =
      component
      |> Map.put(:name, event.name)
      |> restore_declared_ports(event)
      |> restore_producer_ids(Map.get(event, :node_ids))

    # Restore original hash if stored — ensures hash stability across rebuilds
    if event.hash do
      Map.put(component, :hash, event.hash)
    else
      component
    end
  end

  # Runtime events refer to the internal producer, not the public component.
  # Do not infer an ordering for branched pipelines from graph enumeration.
  defp producer_ids(%Runic.Workflow.Reduce{fan_in: node}), do: %{fan_in: node.hash}

  defp producer_ids(%Runic.Workflow.Map{pipeline: %{graph: graph}}) do
    case single_mapper(graph) do
      {fan, step} -> %{fan_out: fan.hash, step: step.hash, name: step.name}
      nil -> nil
    end
  end

  defp producer_ids(%Rule{condition_hash: condition, reaction_hash: reaction})
       when not is_nil(reaction),
       do: %{condition: condition, reaction: reaction}

  defp producer_ids(_), do: nil

  defp single_mapper(graph) do
    with 3 <- map_size(graph.vertices),
         [%Runic.Workflow.FanOut{} = fan] <- Multigraph.out_neighbors(graph, root()),
         [%Step{} = step] <- Multigraph.out_neighbors(graph, fan) do
      {fan, step}
    else
      _ -> nil
    end
  end

  # Existing execution events address the original AST-based node identities.
  defp restore_producer_ids(%Rule{legacy_node_ids: ids} = rule, nil) when is_map(ids),
    do: Rule.put_node_ids(rule, ids)

  defp restore_producer_ids(%Rule{} = rule, %{condition: _, reaction: _} = ids),
    do: Rule.put_node_ids(rule, ids)

  defp restore_producer_ids(component, nil), do: component

  defp restore_producer_ids(%Runic.Workflow.Reduce{} = reduce, %{fan_in: hash}) do
    %{reduce | fan_in: %{reduce.fan_in | hash: hash}}
  end

  defp restore_producer_ids(%Runic.Workflow.Map{pipeline: pipeline} = map, ids) do
    {fan, step} = single_mapper(pipeline.graph)

    graph =
      Private.restore_pipeline_nodes(pipeline.graph, %{
        fan.hash => %{fan | hash: ids.fan_out},
        step.hash => %{step | hash: ids.step, name: ids.name}
      })

    %{map | pipeline: %{pipeline | graph: graph}}
  end

  defp restore_declared_ports(component, event) do
    component
    |> restore_declared_port(:inputs, Map.get(event, :input_ports))
    |> restore_declared_port(:outputs, Map.get(event, :output_ports))
  end

  defp restore_declared_port(component, _field, nil), do: component

  defp restore_declared_port(component, field, ports) do
    if Map.has_key?(component, field), do: Map.put(component, field, ports), else: component
  end

  # Backward compatibility: evaluate source with old __caller_context__ approach
  defp component_from_source_and_bindings(source, bindings) do
    caller_context = bindings[:__caller_context__]

    # Build evaluation environment
    {env, clean_bindings} =
      case caller_context do
        nil ->
          {build_eval_env(), bindings}

        %Macro.Env{context_modules: cms} = caller_context ->
          env =
            Enum.reduce(cms, caller_context, fn module, ctx ->
              case Macro.Env.define_import(ctx, [], module) do
                {:ok, new_ctx} ->
                  new_ctx

                {:error, msg} ->
                  Logger.error(msg)
              end
            end)
            |> Macro.Env.prune_compile_info()
            |> Code.env_for_eval()

          {env, Map.delete(bindings, :__caller_context__)}
      end

    # Convert bindings map to keyword list for evaluation
    binding_list = Map.to_list(clean_bindings)

    # Evaluate the source with bindings
    {component, _binding} = Code.eval_quoted(source, binding_list, env)

    component
  end

  @doc """
  Rebuilds a workflow from a list of `%ComponentAdded{}` and/or `%ReactionOccurred{}` events.

  Multi-parent additions are stored as one `%ComponentAdded{to: parents}` event.
  For compatibility with older logs, consecutive `ComponentAdded` events with
  the same component hash (or name when no hash is present) are treated as one
  grouped addition. Non-consecutive events remain independent construction
  decisions.

  ## Examples

      require Runic
      alias Runic.Workflow

      step = Runic.step(fn x -> x * 2 end, name: :double)
      workflow = Workflow.new() |> Workflow.add(step)
      log = Workflow.build_log(workflow)

      restored = Workflow.from_log(log)
      restored |> Workflow.react_until_satisfied(5) |> Workflow.raw_productions()
      # => [10]
  """
  def from_log(events) do
    fold_events(events, new(), &apply_log_event/2)
  end

  defp apply_log_event(wrk, %ComponentAdded{} = event) do
    component = component_from_added(event)

    add_component_event(wrk, component, event)
  end

  defp apply_log_event(wrk, %ReactionOccurred{reaction: :generation}) do
    # Skip legacy generation edges - generation counters removed
    wrk
  end

  defp apply_log_event(%__MODULE__{} = wrk, %ReactionOccurred{} = ro) do
    # Rebuild getter_fn for :meta_ref edges during restoration
    properties = restore_meta_ref_properties(ro.reaction, ro.properties)

    reaction_edge =
      Multigraph.Edge.new(
        ro.from,
        ro.to,
        label: ro.reaction,
        weight: ro.weight,
        properties: properties
      )

    %__MODULE__{
      wrk
      | graph: Multigraph.add_edge(wrk.graph, reaction_edge)
    }
  end

  defp apply_log_event(wrk, %RunnableDispatched{} = event) do
    %{wrk | runnable_events: wrk.runnable_events ++ [event]}
  end

  defp apply_log_event(wrk, %RunnableCompleted{} = event) do
    %{wrk | runnable_events: wrk.runnable_events ++ [event]}
  end

  defp apply_log_event(wrk, %RunnableFailed{} = event) do
    %{wrk | runnable_events: wrk.runnable_events ++ [event]}
  end

  defp apply_log_event(wrk, %ExecutionUncertain{} = event) do
    %{wrk | runnable_events: wrk.runnable_events ++ [event]}
  end

  defp apply_log_event(wrk, %ComponentRemoved{name: name}) do
    remove_component(wrk, name)
  end

  @doc """
  Rebuilds a workflow from a mixed stream of build and runtime events.

  Applies construction, lifecycle, and runtime events in their recorded order.
  Construction must precede the activations that use it. Replay consumes
  the enumerable once, keeping at most one pending construction group.
  The resulting workflow still retains its graph and history.

  When a `base_workflow` is provided, applies the complete event tail to that
  graph. This preserves structure and accepted progress from the snapshot.

  Raises `Runic.Workflow.ReplayError` if an activation or production refers to
  an unknown node. Older definitions may lack the original producer identities.

  This is the primary recovery path for event-sourced stores using
  `append/3` and `stream/2`.

  ## Examples

      # Full rebuild from event stream
      {:ok, event_stream} = store.stream(workflow_id, store_state)
      workflow = Workflow.from_events(event_stream)

      # Replay on an existing workflow structure
      workflow = Workflow.from_events(runtime_events, base_workflow)
  """
  @spec from_events(Enumerable.t(), t() | nil) :: t()
  def from_events(events, base_workflow \\ nil) do
    do_from_events(events, base_workflow, [])
  end

  @doc """
  Like `from_events/2` but accepts options for replay control.

  ## Options

    * `:fact_mode` — `:full` (default) creates `Fact` vertices from `FactProduced`
      events. `:ref` creates lightweight `FactRef` vertices instead, enabling
      lean replay that avoids loading cold fact values into memory.

  ## Example

      # Lean replay: creates FactRef vertices, resolve hot ones later
      workflow = Workflow.from_events(events, nil, fact_mode: :ref)
  """
  @spec from_events(Enumerable.t(), t() | nil, keyword()) :: t()
  def from_events(events, base_workflow, opts) when is_list(opts) do
    do_from_events(events, base_workflow, opts)
  end

  defp do_from_events(events, base_workflow, opts) do
    fact_mode = Keyword.get(opts, :fact_mode, :full)

    fold_events(events, base_workflow || new(), fn workflow, event ->
      validate_replay_node!(workflow, event)

      case event do
        %{__struct__: module}
        when module in [
               ComponentAdded,
               ComponentRemoved,
               ReactionOccurred,
               RunnableDispatched,
               RunnableCompleted,
               RunnableFailed,
               ExecutionUncertain
             ] ->
          apply_log_event(workflow, event)

        %FactProduced{} when fact_mode == :ref ->
          apply_event_lean(workflow, event)

        _ ->
          apply_event(workflow, event)
      end
    end)
  end

  # A dropped edge can make unfinished work look complete. Check while
  # folding, before a later component removal could hide a valid producer.
  defp validate_replay_node!(wf, %{__struct__: module, node_hash: hash})
       when module in [RunnableActivated, ActivationConsumed, ActivationSuppressed],
       do: require_replay_node!(wf, module, hash)

  defp validate_replay_node!(wf, %ConditionSatisfied{condition_hash: hash}),
    do: require_replay_node!(wf, ConditionSatisfied, hash)

  defp validate_replay_node!(_, %FactProduced{producer_label: :input}), do: :ok

  defp validate_replay_node!(wf, %FactProduced{ancestry: {hash, _}}),
    do: require_replay_node!(wf, FactProduced, hash)

  defp validate_replay_node!(wf, %FanInCompleted{fan_in_hash: hash}),
    do: require_replay_node!(wf, FanInCompleted, hash)

  defp validate_replay_node!(wf, %FanOutFactEmitted{fan_out_hash: hash}),
    do: require_replay_node!(wf, FanOutFactEmitted, hash)

  defp validate_replay_node!(_, _), do: :ok

  defp require_replay_node!(wf, event, hash) do
    unless Map.has_key?(wf.graph.vertices, hash),
      do: raise(Runic.Workflow.ReplayError, event: event, node_hash: hash)
  end

  # Rebuild getter_fn for :meta_ref edges during from_log restoration
  # The getter_fn was stripped during serialization and must be rebuilt
  defp restore_meta_ref_properties(:meta_ref, properties) when is_map(properties) do
    getter_fn = build_getter_fn(properties)
    Map.put(properties, :getter_fn, getter_fn)
  end

  defp restore_meta_ref_properties(_label, properties), do: properties

  defp build_eval_env() do
    require Runic, warn: false
    import Runic, warn: false
    alias Runic.Workflow, warn: false
    __ENV__
  end

  @doc """
  Returns a complete event snapshot for the workflow.

  The returned list contains `%ComponentAdded{}` events followed by
  `%ReactionOccurred{}` events, providing a full serializable snapshot of
  the workflow structure and execution state. Use with `from_events/2` to
  persist and restore both the workflow definition and its runtime state.

  ## Example

      require Runic
      alias Runic.Workflow

      workflow = Runic.workflow(steps: [Runic.step(fn x -> x + 1 end, name: :add)])
      ran = Workflow.react_until_satisfied(workflow, 5)

      events = Workflow.event_log(ran)
      restored = Workflow.from_events(events)
  """
  @spec event_log(t()) :: list()
  def event_log(wrk) do
    build_log(wrk) ++ reactions_occurred(wrk) ++ wrk.runnable_events
  end

  @doc """
  Returns the complete event log combining `build_log/1` and reaction events.

  Deprecated in favor of `event_log/1` for full snapshots, or
  `build_log/1 + workflow.uncommitted_events` for incremental event-sourced
  persistence.
  """
  @deprecated "Use build_log/1 + workflow.uncommitted_events with from_events/2 instead"
  def log(wrk) do
    event_log(wrk)
  end

  defp reactions_occurred(%__MODULE__{graph: g}) do
    reaction_edge_kinds =
      Map.keys(g.edge_index)
      |> Enum.reject(&(&1 == :flow))

    for %Multigraph.Edge{} = edge <-
          Multigraph.edges(g, by: reaction_edge_kinds) do
      # Strip getter_fn from :meta_ref edges - it cannot be serialized
      # and will be rebuilt during from_log restoration
      properties = strip_getter_fn_for_serialization(edge.label, edge.properties)

      %ReactionOccurred{
        from: edge.v1,
        to: edge.v2,
        reaction: edge.label,
        weight: edge.weight,
        properties: properties
      }
    end
  end

  # Strip getter_fn from :meta_ref edge properties for serialization
  # The getter_fn is rebuilt during from_log restoration using build_getter_fn/1
  defp strip_getter_fn_for_serialization(:meta_ref, properties) when is_map(properties) do
    Map.delete(properties, :getter_fn)
  end

  defp strip_getter_fn_for_serialization(_label, properties), do: properties

  # def replay(%__MODULE__{}, log) when is_list(log) do
  #   Enum.reduce(log, new(), fn
  #     %Fact{ancestry: nil} = input_fact, wrk ->
  #       parent_step = root()
  #       Invokable.replay(parent_step, wrk, input_fact)

  #     %Fact{} = fact, wrk ->
  #       {parent_step_hash, _} = fact.ancestry
  #       parent_step = get_by_hash(wrk, parent_step_hash)
  #       Invokable.replay(parent_step, wrk, fact)
  #   end)
  # end

  @doc false
  def register_component(workflow, component), do: Private.register_component(workflow, component)

  @doc """
  Returns a map of all registered components in the workflow by the registered component name.

  ## Examples

      iex> require Runic
      iex> alias Runic.Workflow
      iex> workflow = Runic.workflow(steps: [
      ...>   Runic.step(fn x -> x + 1 end, name: :add),
      ...>   Runic.step(fn x -> x * 2 end, name: :mult)
      ...> ])
      iex> components = Workflow.components(workflow)
      iex> is_map(components)
      true
      iex> Map.keys(components) |> Enum.sort()
      [:add, :mult]
  """
  def components(%__MODULE__{} = workflow) do
    Map.new(workflow.components, fn {name, hash} ->
      {name, Map.get(workflow.graph.vertices, hash)}
    end)
  end

  @doc """
  Returns a graph containing only the registered components as vertices
  and `:connects_to` edges showing how components are connected to each other.

  This provides a high-level projected view of the workflow suitable for
  visualization in no-code builders or canvas UIs, without exposing the
  internal invokable nodes (Steps, Conditions, Joins, etc.).

  ## Example

      require Runic
      alias Runic.Workflow

      step1 = Runic.step(fn x -> x + 1 end, name: :add)
      step2 = Runic.step(fn x -> x * 2 end, name: :double)

      workflow = Workflow.new()
        |> Workflow.add(step1)
        |> Workflow.add(step2, to: :add)

      component_graph = Workflow.connected_components(workflow)
      # => Multigraph with :add and :double vertices, edge :add -> :double
  """
  def connected_components(%__MODULE__{graph: g, components: components}) do
    component_vertices =
      Map.new(components, fn {_name, hash} ->
        {hash, Map.get(g.vertices, hash)}
      end)

    component_edges = Multigraph.edges(g, by: :connects_to)

    projected_graph =
      Multigraph.new(
        type: :directed,
        multigraph: true,
        vertex_identifier: &Components.vertex_id_of/1
      )

    Enum.reduce(component_edges, projected_graph, fn %Multigraph.Edge{} = edge, cg ->
      v1 = Map.get(component_vertices, edge.v1.hash, edge.v1)
      v2 = Map.get(component_vertices, edge.v2.hash, edge.v2)
      Multigraph.add_edge(cg, %Multigraph.Edge{edge | v1: v1, v2: v2})
    end)
    |> then(fn cg ->
      # Ensure all registered components appear as vertices, even if unconnected
      Enum.reduce(component_vertices, cg, fn {_hash, vertex}, acc ->
        if vertex, do: Multigraph.add_vertex(acc, vertex), else: acc
      end)
    end)
  end

  @doc """
  Returns the authored component graph.

  This is the preferred name for `connected_components/1`. Logical
  `:connects_to` edge properties, including named port connections, are
  preserved in the projection.
  """
  @spec component_graph(t()) :: Multigraph.t()
  def component_graph(%__MODULE__{} = workflow), do: connected_components(workflow)

  @doc """
  Returns the compiled executable graph containing `:flow` and `:fan_in` edges.

  Authored `:connects_to` declarations and runtime fact history are excluded.
  Generated `InputBinding` and `Join` nodes remain visible because they are
  scheduler-visible invokables.
  """
  @spec flow_graph(t()) :: Multigraph.t()
  def flow_graph(%__MODULE__{graph: graph}) do
    projected_graph =
      Multigraph.new(
        type: :directed,
        multigraph: true,
        vertex_identifier: &Components.vertex_id_of/1
      )

    graph
    |> Multigraph.edges(by: [:flow, :fan_in])
    |> Enum.reduce(projected_graph, fn edge, projected ->
      Multigraph.add_edge(projected, edge)
    end)
  end

  @doc """
  Returns a keyword list of sub-components of the given component by kind.

  ## Examples

      iex> require Runic
      iex> alias Runic.Workflow
      iex> rule = Runic.rule(fn x when x > 0 -> :positive end, name: :pos_check)
      iex> workflow = Workflow.new() |> Workflow.add(rule)
      iex> subs = Workflow.sub_components(workflow, :pos_check)
      iex> Keyword.keys(subs) |> Enum.sort()
      [:condition, :reaction]
  """
  def sub_components(%__MODULE__{} = workflow, component_name) do
    component = get_component(workflow, component_name)

    workflow.graph
    |> Multigraph.out_edges(component, by: :component_of)
    |> Enum.map(fn edge -> {edge.properties.kind, edge.v2} end)
  end

  @doc """
  Returns a list of components in the workflow graph that are compatible for
  connection with the given component.

  Compatibility is determined by matching arity and requiring the vertex to
  implement the `Component` protocol. Accepts a component name or struct.
  """
  # extend with I/O contract checks
  def connectables(%__MODULE__{} = wrk, name)
      when is_binary(name) or is_atom(name) or is_tuple(name) do
    component = get_component(wrk, name)

    connectables(wrk, component)
  end

  def connectables(%__MODULE__{graph: g} = _wrk, %{} = component) do
    arity = Components.arity_of(component)

    g
    |> Multigraph.vertices()
    |> Enum.filter(fn %{__struct__: _module} = v ->
      v_arity = Components.arity_of(v)

      Components.component?(v) and
        v_arity == arity
    end)
  end

  @doc """
  Checks whether a component can be connected at a given point in the workflow.

  When called with `to: component_name`, validates that the target component
  exists, arities match, and the components are connectable per the `Component`
  protocol. Returns `:ok` on success or `{:error, reason}` on failure.

  The 2-arity version (no `:to` option) always returns `:ok`, since any
  component can be added to the workflow root.
  """
  def connectable?(wrk, component, to: component_name) do
    with {:ok, added_to} <- fetch_component(wrk, component_name),
         :ok <- arity_match(component, added_to),
         {:ok, _} <-
           Component.TypeCompatibility.ports_compatible?(
             Component.outputs(added_to),
             Component.inputs(component)
           ) do
      :ok
    else
      {:error, reasons} when is_list(reasons) -> {:error, {:incompatible_ports, reasons}}
      otherwise -> otherwise
    end
  end

  def connectable?(wrk, component, []) do
    connectable?(wrk, component)
  end

  def connectable?(_wrk, _component) do
    :ok
  end

  defp arity_match(component, add_to_component) do
    if Components.arity_of(component) == Components.arity_of(add_to_component) do
      :ok
    else
      {:error, :arity_mismatch}
    end
  end

  @doc false
  def add_before_hooks(workflow, hooks), do: Private.add_before_hooks(workflow, hooks)
  @doc false
  def add_after_hooks(workflow, hooks), do: Private.add_after_hooks(workflow, hooks)

  defp resolve_component_to_node(%__MODULE__{} = workflow, {component_name, sub_component_kind}) do
    get_component(workflow, {component_name, sub_component_kind}) |> List.first()
  end

  defp resolve_component_to_node(%__MODULE__{} = workflow, component_name)
       when is_atom(component_name) or is_binary(component_name) do
    get_component!(workflow, component_name)
  end

  defp resolve_component_to_node(%__MODULE__{} = workflow, hash) when is_integer(hash) do
    get_by_hash(workflow, hash)
  end

  defp resolve_component_to_node(%__MODULE__{} = workflow, %Runic.Identity{} = identity) do
    get_by_hash(workflow, identity)
  end

  @doc """
  Attaches a hook function to be run before a given component step.

  The hook is a 3-arity function receiving `(step, workflow, input_fact)` and
  must return the (possibly modified) workflow.

  ## Example

      workflow
      |> Workflow.attach_before_hook(:my_step, fn step, workflow, input_fact ->
        IO.inspect(input_fact, label: "Input fact")
        workflow
      end)
  """
  def attach_before_hook(%__MODULE__{} = workflow, component_name, hook)
      when is_function(hook, 3) do
    node = resolve_component_to_node(workflow, component_name)
    node_hash = node.hash
    hooks_for_component = Map.get(workflow.before_hooks, node_hash, [])

    %__MODULE__{
      workflow
      | before_hooks:
          Map.put(
            workflow.before_hooks,
            node_hash,
            Enum.reverse([hook | hooks_for_component])
          )
    }
  end

  @doc """
  Attaches a hook function to be run after a given component step.

  ## Examples

  ```
  workflow
  |> Workflow.attach_after_hook("my_component", fn step, workflow, output_fact ->
    IO.inspect(output_fact, label: "Output fact")
    IO.inspect(step, label: "Step")
    workflow
  end)
  ```
  """
  def attach_after_hook(%__MODULE__{} = workflow, component_name, hook)
      when is_function(hook, 3) do
    node = resolve_component_to_node(workflow, component_name)
    node_hash = node.hash
    hooks_for_component = Map.get(workflow.after_hooks, node_hash, [])

    %__MODULE__{
      workflow
      | after_hooks:
          Map.put(
            workflow.after_hooks,
            node_hash,
            Enum.reverse([hook | hooks_for_component])
          )
    }
  end

  @doc false
  def run_before_hooks(workflow, step, input_fact),
    do: Private.run_before_hooks(workflow, step, input_fact)

  @doc false
  def run_after_hooks(workflow, step, output_fact),
    do: Private.run_after_hooks(workflow, step, output_fact)

  @doc """
  Applies a list of hook apply functions to the workflow.

  This is used during the apply phase to execute deferred workflow
  modifications returned by hooks during the execute phase.

  ## Example

      workflow
      |> Workflow.apply_hook_fns(before_apply_fns)
      |> do_main_apply_logic()
      |> Workflow.apply_hook_fns(after_apply_fns)
  """
  @spec apply_hook_fns(t(), [function()]) :: t()
  def apply_hook_fns(%__MODULE__{} = workflow, apply_fns) when is_list(apply_fns) do
    Enum.reduce(apply_fns, workflow, fn apply_fn, wrk -> apply_fn.(wrk) end)
  end

  def apply_hook_fns(%__MODULE__{} = workflow, nil), do: workflow

  @doc """
  Removes a component and its owned invokable nodes from the workflow.

  Invokable nodes that are shared with other components (due to content-addressable
  hashing) are preserved. Downstream nodes of the removed component are rewired
  to the removed component's upstream parents so the rest of the workflow stays
  connected.

  Also removes any `:connects_to` edges involving the component and appends
  a `%ComponentRemoved{}` event to the build log.

  ## Example

      require Runic
      alias Runic.Workflow

      step1 = Runic.step(fn x -> x + 1 end, name: :add)
      step2 = Runic.step(fn x -> x * 2 end, name: :double)
      step3 = Runic.step(fn x -> x - 1 end, name: :subtract)

      workflow = Workflow.new()
        |> Workflow.add(step1)
        |> Workflow.add(step2, to: :add)
        |> Workflow.add(step3, to: :double)

      workflow = Workflow.remove_component(workflow, :double)
      # :add now flows directly to :subtract
  """
  def remove_component(%__MODULE__{} = workflow, component_name) do
    component = get_component(workflow, component_name)

    if is_nil(component) do
      workflow
    else
      Runic.Workflow.Batch.assert_removable!(workflow, component)

      case component do
        %Runic.Workflow.Batch{} -> Runic.Workflow.Batch.remove(workflow, component)
        _ -> do_remove_component(workflow, component, component_name)
      end
    end
  end

  defp do_remove_component(%__MODULE__{} = workflow, component, component_name) do
    # 1. Find all invokable nodes owned by this component via :component_of edges
    owned_edges = Multigraph.out_edges(workflow.graph, component, by: :component_of)
    owned_nodes = Enum.map(owned_edges, & &1.v2)

    # Include the component itself if it's also an invokable node (e.g. Step, Condition, Accumulator)
    all_owned =
      if component in owned_nodes do
        owned_nodes
      else
        [component | owned_nodes]
      end
      |> Enum.uniq_by(& &1.hash)

    # 2. Determine which nodes are safe to remove (not owned by another component)
    {safe_to_remove, _shared} =
      Enum.split_with(all_owned, fn node ->
        owners =
          Multigraph.in_edges(workflow.graph, node, by: :component_of)
          |> Enum.map(& &1.v1)
          |> Enum.reject(&(&1 == component))

        owners == []
      end)

    safe_hashes = MapSet.new(safe_to_remove, & &1.hash)

    # 3. Find upstream parents and downstream children for rewiring
    #    Upstream: :flow in-edges into any safe-to-remove node from nodes NOT being removed
    #    Downstream: :flow out-edges from any safe-to-remove node to nodes NOT being removed
    upstream_parents =
      safe_to_remove
      |> Enum.flat_map(fn node ->
        Multigraph.in_edges(workflow.graph, node, by: :flow)
        |> Enum.reject(fn edge ->
          case edge.v1 do
            %Root{} -> false
            node -> MapSet.member?(safe_hashes, node.hash)
          end
        end)
        |> Enum.map(& &1.v1)
      end)
      |> Enum.uniq_by(fn
        %Root{} -> :root
        node -> node.hash
      end)

    downstream_children =
      safe_to_remove
      |> Enum.flat_map(fn node ->
        Multigraph.out_edges(workflow.graph, node, by: :flow)
        |> Enum.reject(fn edge -> MapSet.member?(safe_hashes, edge.v2.hash) end)
        |> Enum.map(& &1.v2)
      end)
      |> Enum.uniq_by(& &1.hash)

    # 4. Rewire: connect each upstream parent to each downstream child
    #    Add both :flow edges (for runtime) and :connects_to edges (for component graph)
    graph = rewire_removed(workflow, upstream_parents, downstream_children).graph

    # 5. Delete the safe-to-remove vertices (also removes all their edges)
    graph = Multigraph.delete_vertices(graph, safe_to_remove)

    # 6. Remove from components registry (including any sub-component entries like {name, :kind})
    components =
      Enum.reject(workflow.components, fn
        {^component_name, _hash} -> true
        {{^component_name, _kind}, _hash} -> true
        _ -> false
      end)
      |> Map.new()

    # 7. Clean up hooks
    component_hash = Component.hash(component)

    before_hooks = Map.delete(workflow.before_hooks, component_hash)
    after_hooks = Map.delete(workflow.after_hooks, component_hash)

    # 8. Append ComponentRemoved event to build log
    event = %ComponentRemoved{name: component_name, hash: component_hash}

    %__MODULE__{
      workflow
      | graph: graph,
        components: components,
        before_hooks: before_hooks,
        after_hooks: after_hooks,
        build_log: workflow.build_log ++ [event]
    }
  end

  @doc false
  def rewire_removed(workflow, parents, children) do
    graph =
      Enum.reduce(parents, workflow.graph, fn parent, g ->
        Enum.reduce(children, g, fn child, g ->
          g = Multigraph.add_edge(g, parent, child, label: :flow, weight: 0)

          # Find the owning components for the parent/child to add :connects_to edges
          temp_wrk = %{workflow | graph: g}
          parent_component = find_owning_component(temp_wrk, parent)
          child_component = find_owning_component(temp_wrk, child)

          if parent_component && child_component && parent_component != child_component do
            Multigraph.add_edge(g, parent_component, child_component, label: :connects_to)
          else
            g
          end
        end)
      end)

    %{workflow | graph: graph}
  end

  defp get_by_hash(%__MODULE__{graph: g}, hash) when is_integer(hash) do
    Map.get(g.vertices, hash)
  end

  defp get_by_hash(%__MODULE__{graph: g}, %Runic.Identity{} = identity) do
    Map.get(g.vertices, identity)
  end

  defp get_by_hash(_, _hash) do
    nil
  end

  @doc """
  Adds a step to the root of the workflow that is always evaluated with a new fact.
  """
  def add_step(workflow, child_step), do: Private.add_step(workflow, child_step)

  @doc """
  Adds a dependent step to some other step in a workflow by name.

  The dependent step is fed signed facts produced by the parent step during a reaction.

  Adding dependent steps is the most low-level way of building a dataflow execution graph as it assumes no conditional, branching logic.

  If you're just building a pipeline, dependent steps can be sufficient, however you might want Rules for conditional branching logic.
  """
  def add_step(workflow, parent_step, child_step),
    do: Private.add_step(workflow, parent_step, child_step)

  @doc """
  Adds a list of rules to the workflow root.

  Each rule is added via `add/2`. Passing `nil` is a no-op.

  ## Example

      require Runic
      alias Runic.Workflow

      rules = [
        Runic.rule(fn x when x > 0 -> :positive end, name: :pos),
        Runic.rule(fn x when x < 0 -> :negative end, name: :neg)
      ]

      workflow = Workflow.new() |> Workflow.add_rules(rules)
  """
  def add_rules(workflow, nil), do: workflow

  def add_rules(workflow, rules) do
    Enum.reduce(rules, workflow, fn %Rule{} = rule, wrk ->
      add(wrk, rule)
    end)
  end

  @doc """
  Adds a batch of steps to the workflow, supporting pipelines and joins.

  Accepts a list where each element is one of:

    - `%Step{}` — added directly to the workflow root
    - `{%Step{}, dependent_steps}` — a pipeline: the parent step is added to root,
      then dependent steps are connected downstream
    - `{[%Step{}, ...], dependent_steps}` — multiple parent steps joined: all parents
      are added to root, a `Join` node is created, and dependents follow the join

  Passing `nil` is a no-op.

  ## Example

      require Runic
      alias Runic.Workflow

      workflow = Workflow.new() |> Workflow.add_steps([
        {Runic.step(fn x -> x + 1 end, name: :add),
         [Runic.step(fn x -> x * 2 end, name: :double)]}
      ])
  """
  def add_steps(workflow, steps) when is_list(steps) do
    # root level pass
    Enum.reduce(steps, workflow, fn
      %Step{} = step, wrk ->
        add(wrk, step)

      {[_step | _] = parent_steps, dependent_steps}, wrk ->
        wrk =
          Enum.reduce(parent_steps, wrk, fn step, wrk ->
            # add_step(wrk, step)
            add(wrk, step)
          end)

        add_dependent_steps(wrk, {parent_steps, dependent_steps})

      {step, _dependent_steps} = pipeline, wrk ->
        wrk = add(wrk, step)
        add_dependent_steps(wrk, pipeline)
    end)
  end

  def add_steps(workflow, nil), do: workflow

  @doc false
  def add_dependent_steps(workflow, parent_and_deps),
    do: Private.add_dependent_steps(workflow, parent_and_deps)

  def maybe_put_component(workflow, step), do: Private.maybe_put_component(workflow, step)

  def get_named_vertex(%__MODULE__{graph: g, mapped: mapped}, name) do
    hash = Map.get(mapped, name)
    g.vertices |> Map.get(hash)
  end

  @doc """
  Retrieves a component from the workflow by name.

  Returns the component struct or `nil` if not found.

  ## Examples

      iex> require Runic
      iex> alias Runic.Workflow
      iex> workflow = Runic.workflow(steps: [Runic.step(fn x -> x * 2 end, name: :double)])
      iex> step = Workflow.get_component(workflow, :double)
      iex> step.name
      :double

  ## Subcomponent Access

  For composite components like rules, access subcomponents with a tuple:

      # Get the condition of a rule
      Workflow.get_component(workflow, {:my_rule, :condition})

      # Get the reaction of a rule
      Workflow.get_component(workflow, {:my_rule, :reaction})
  """
  def get_component(
        %__MODULE__{} = wrk,
        {component_name, subcomponent_kind_or_name}
      ) do
    cmp = get_component(wrk, component_name)

    subcomponent_kind_or_name =
      if is_struct(cmp, Runic.Workflow.StateMachine) and subcomponent_kind_or_name == :reducer,
        do: :accumulator,
        else: subcomponent_kind_or_name

    for edge <-
          Multigraph.out_edges(wrk.graph, cmp,
            by: :component_of,
            where: fn edge ->
              edge.properties[:kind] == subcomponent_kind_or_name or
                Map.get(edge.v2, :name) == subcomponent_kind_or_name
            end
          ) do
      edge.v2
    end
  end

  def get_component(%__MODULE__{} = wrk, %{name: name}) do
    get_component(wrk, name)
  end

  def get_component(%__MODULE__{} = workflow, names) when is_list(names) do
    Enum.map(names, &get_component(workflow, &1))
  end

  def get_component(
        %__MODULE__{components: components, graph: g},
        component_name
      ) do
    component_hash = Map.get(components, component_name)
    Map.get(g.vertices, component_hash)
  end

  @doc """
  Retrieves a component from the workflow by name, raising if not found.

  Same as `get_component/2` but raises `KeyError` if no component matches.

  ## Example

      step = Workflow.get_component!(workflow, :my_step)
  """
  def get_component!(wrk, name) do
    get_component(wrk, name) || raise(KeyError, "No component found with name #{name}")
  end

  @doc """
  Retrieves a component from the workflow by name, returning an ok/error tuple.

  Returns `{:ok, component}` if found, or `{:error, :no_component_by_name}` if
  no component is registered with the given name.

  ## Example

      iex> require Runic
      iex> alias Runic.Workflow
      iex> workflow = Workflow.new() |> Workflow.add(Runic.step(fn x -> x end, name: :identity))
      iex> {:ok, step} = Workflow.fetch_component(workflow, :identity)
      iex> step.name
      :identity
      iex> Workflow.fetch_component(workflow, :nonexistent)
      {:error, :no_component_by_name}
  """
  def fetch_component(%__MODULE__{} = wrk, %{name: name}) do
    fetch_component(wrk, name)
  end

  def fetch_component(%__MODULE__{components: components} = wrk, name) do
    case Map.fetch(components, name) do
      :error ->
        {:error, :no_component_by_name}

      {:ok, cmp_hash} ->
        component = Map.get(wrk.graph.vertices, cmp_hash)
        {:ok, component}
    end
  end

  @doc """
  Returns the child steps connected via dataflow edges from a parent step.

  Useful for traversing the workflow graph structure.

  ## Example

      require Runic
      alias Runic.Workflow

      workflow = Runic.workflow(steps: [
        {Runic.step(fn x -> x + 1 end, name: :add),
         [Runic.step(fn x -> x * 2 end, name: :double)]}
      ])

      add_step = Workflow.get_component(workflow, :add)
      [double_step] = Workflow.next_steps(workflow, add_step)
      double_step.name  # => :double
  """
  def next_steps(%__MODULE__{graph: g}, parent_step) do
    next_steps(g, parent_step)
  end

  def next_steps(%Multigraph{} = g, parent_steps) when is_list(parent_steps) do
    Enum.flat_map(parent_steps, fn parent_step ->
      next_steps(g, parent_step)
    end)
  end

  def next_steps(%Multigraph{} = g, parent_step) do
    for e <- Multigraph.out_edges(g, parent_step, by: :flow), do: e.v2
  end

  @doc false
  def add_rule(workflow, rule), do: Private.add_rule(workflow, rule)

  @doc """
  Merges the second workflow into the first, maintaining the name of the first.

  All root-level components from `workflow2` are connected to the root of `workflow`,
  making them siblings to the existing root components.

  ## Examples

      iex> require Runic
      iex> alias Runic.Workflow
      iex> w1 = Runic.workflow(steps: [Runic.step(fn x -> x + 1 end, name: :add)])
      iex> w2 = Runic.workflow(steps: [Runic.step(fn x -> x * 2 end, name: :mult)])
      iex> merged = Workflow.merge(w1, w2)
      iex> merged |> Workflow.react_until_satisfied(5) |> Workflow.raw_productions() |> Enum.sort()
      [6, 10]

  ## Merging Other Types

  Any value implementing the `Runic.Transmutable` protocol can be merged:

      workflow = Workflow.merge(workflow, rule)
      workflow = Workflow.merge(workflow, step)

  ## Use Cases

  - Combining modular workflow fragments at runtime
  - Building workflows dynamically from configuration
  - Composing reusable workflow templates
  """
  def merge(%__MODULE__{} = workflow, %__MODULE__{} = workflow2) do
    Component.connect(workflow2, %Root{}, workflow)
    |> Runic.Workflow.Batch.merge_definitions(workflow2)
    |> Runic.Workflow.Batch.validate!()
  end

  # def merge(
  #       %__MODULE__{graph: g1, components: c1, mapped: m1} = workflow,
  #       %__MODULE__{graph: g2, components: c2, mapped: m2} = _workflow2
  #     ) do
  #   merged_graph =
  #     Multigraph.Reducers.Bfs.reduce(g2, g1, fn
  #       %Root{} = root, g ->
  #         out_edges = Enum.uniq(Multigraph.out_edges(g, root) ++ Multigraph.out_edges(g2, root))

  #         g =
  #           Enum.reduce(out_edges, Multigraph.add_vertex(g, root), fn edge, g ->
  #             Multigraph.add_edge(g, edge)
  #           end)

  #         {:next, g}

  #       generation, g when is_integer(generation) ->
  #         out_edges = Enum.uniq(Multigraph.out_edges(g, generation) ++ Multigraph.out_edges(g2, generation))

  #         g =
  #           g
  #           |> Multigraph.add_vertex(generation)
  #           |> Multigraph.add_edges(out_edges)

  #         {:next, g}

  #       v, g ->
  #         g = Multigraph.add_vertex(g, v, v.hash)

  #         out_edges = Enum.uniq(Multigraph.out_edges(g, v) ++ Multigraph.out_edges(g2, v))

  #         g =
  #           Enum.reduce(out_edges, g, fn
  #             %{v1: %Fact{} = _fact_v1, v2: _v2, label: :generation} = memory2_edge, mem ->
  #               Multigraph.add_edge(mem, memory2_edge)

  #             %{v1: %Fact{} = fact_v1, v2: v2, label: label} = memory2_edge, mem
  #             when label in [:matchable, :runnable, :ran] ->
  #               out_edge_labels_of_into_mem_for_edge =
  #                 mem
  #                 |> Multigraph.out_edges(fact_v1)
  #                 |> Enum.filter(&(&1.v2 == v2))
  #                 |> MapSet.new(& &1.label)

  #               cond do
  #                 label in [:matchable, :runnable] and
  #                     MapSet.member?(out_edge_labels_of_into_mem_for_edge, :ran) ->
  #                   mem

  #                 label == :ran and
  #                     MapSet.member?(out_edge_labels_of_into_mem_for_edge, :runnable) ->
  #                   Multigraph.update_labelled_edge(mem, fact_v1, v2, :runnable, label: :ran)

  #                 true ->
  #                   Multigraph.add_edge(mem, memory2_edge)
  #               end

  #             %{v1: _v1, v2: _v2} = memory2_edge, mem ->
  #               Multigraph.add_edge(mem, memory2_edge)
  #           end)

  #         {:next, g}
  #     end)

  #   %__MODULE__{
  #     workflow
  #     | graph: merged_graph,
  #       components: Map.merge(c1, c2),
  #       mapped:
  #         Enum.reduce(m1, m2, fn
  #           {:mapped_paths, mapset}, acc ->
  #             Map.put(acc, :mapped_paths, MapSet.union(acc.mapped_paths, mapset))

  #           {k, v}, acc ->
  #             Map.put(
  #               acc,
  #               k,
  #               [v | acc[k] || []]
  #               |> List.flatten()
  #               |> Enum.reject(&is_nil/1)
  #               |> Enum.reverse()
  #               |> Enum.uniq()
  #             )
  #         end)
  #   }
  # end

  def merge(%__MODULE__{} = workflow, flowable) do
    merge(workflow, Transmutable.transmute(flowable))
  end

  def merge(flowable_1, flowable_2) do
    merge(Transmutable.transmute(flowable_1), Transmutable.transmute(flowable_2))
  end

  @doc """
  Lists all `%Step{}` structs in the workflow.

  Useful for introspecting workflow structure.

  ## Example

      iex> require Runic
      iex> alias Runic.Workflow
      iex> workflow = Runic.workflow(steps: [
      ...>   Runic.step(fn x -> x + 1 end, name: :add),
      ...>   Runic.step(fn x -> x * 2 end, name: :mult)
      ...> ])
      iex> steps = Workflow.steps(workflow)
      iex> length(steps)
      2
      iex> Enum.map(steps, & &1.name) |> Enum.sort()
      [:add, :mult]
  """
  def steps(%__MODULE__{graph: g}) do
    Enum.filter(Multigraph.vertices(g), &match?(%Step{}, &1))
  end

  @doc """
  Lists all `%Condition{}` structs in the workflow.

  Conditions are the "left-hand side" predicates of rules.

  ## Example

      require Runic
      alias Runic.Workflow

      workflow = Runic.workflow(rules: [
        Runic.rule(fn x when x > 0 -> :positive end)
      ])

      [condition] = Workflow.conditions(workflow)
  """
  def conditions(%__MODULE__{graph: g}) do
    Enum.filter(Multigraph.vertices(g), &match?(%Condition{}, &1))
  end

  @doc false
  def satisfied_condition_hashes(workflow, fact),
    do: Private.satisfied_condition_hashes(workflow, fact)

  @spec raw_reactions(Runic.Workflow.t()) :: list(any())
  @doc """
  Returns raw (output value) side effects of the workflow - i.e. facts resulting from the execution of a Runic.Step

  ## Examples

      iex> require Runic
      iex> alias Runic.Workflow
      iex> workflow = Runic.workflow(steps: [Runic.step(fn x -> x * 2 end)])
      iex> workflow |> Workflow.react(5) |> Workflow.raw_reactions() |> Enum.sort()
      [5, 10]
  """
  def raw_reactions(%__MODULE__{} = wrk) do
    wrk
    |> reactions()
    |> Enum.map(& &1.value)
  end

  @spec reactions(Runic.Workflow.t()) :: list(Runic.Workflow.Fact.t())
  @doc """
  Returns raw (output value) side effects of the workflow - i.e. facts resulting from the execution of a Runic.Step

  ## Examples

      iex> require Runic
      iex> alias Runic.Workflow
      iex> workflow = Runic.workflow(steps: [Runic.step(fn x -> x * 2 end)])
      iex> facts = workflow |> Workflow.react(5) |> Workflow.reactions()
      iex> Enum.map(facts, & &1.value) |> Enum.sort()
      [5, 10]
  """
  def reactions(%__MODULE__{graph: graph}) do
    for %Multigraph.Edge{} = edge <-
          Multigraph.edges(
            graph,
            by: [:produced, :ran],
            where: fn edge -> match?(%Fact{}, edge.v1) or match?(%Fact{}, edge.v2) end
          ),
        uniq: true do
      if(match?(%Fact{}, edge.v1), do: edge.v1, else: edge.v2)
    end
  end

  @doc """
  Returns all `%Fact{}` structs produced by the workflow.

  Unlike `raw_productions/1`, this returns the full Fact structs including
  ancestry information for causal tracing. Does not include input facts.

  ## Example

      iex> require Runic
      iex> alias Runic.Workflow
      iex> workflow = Runic.workflow(steps: [Runic.step(fn x -> x * 2 end)])
      iex> [fact] = workflow |> Workflow.react(5) |> Workflow.productions()
      iex> fact.value
      10
  """
  def productions(%__MODULE__{graph: graph}) do
    for %Multigraph.Edge{} = edge <-
          Multigraph.edges(graph, by: [:produced, :state_produced, :state_initiated, :reduced]) do
      edge.v2
    end
  end

  @doc """
  Returns all productions of a component or sub component by name.

  Many components are made up of sub components so this may return multiple facts for each part.

  ## Examples

      iex> require Runic
      iex> alias Runic.Workflow
      iex> workflow = Runic.workflow(steps: [Runic.step(fn x -> x * 2 end, name: :double)])
      iex> [fact] = workflow |> Workflow.react(5) |> Workflow.productions(:double)
      iex> fact.value
      10
  """
  def productions(%__MODULE__{} = wrk, component_name)
      when is_atom(component_name) or is_binary(component_name) do
    cmp = get_component(wrk, component_name)

    productions(wrk, cmp)
  end

  def productions(%__MODULE__{} = wrk, component) do
    edges = Multigraph.out_edges(wrk.graph, component, by: :component_of)
    outputs = Enum.filter(edges, &(&1.properties[:kind] == :output))
    edges = if outputs == [], do: edges, else: outputs

    edges
    |> Enum.uniq_by(&Components.vertex_id_of(&1.v2))
    |> Enum.flat_map(fn %{v2: invokable} ->
      for edge <-
            Multigraph.out_edges(wrk.graph, invokable,
              by: [:produced, :state_produced, :state_initiated, :reduced]
            ) do
        edge.v2
      end
    end)
  end

  @doc """
  Returns all facts produced in the workflow so far by component name and sub component.

  Returns a map where each key is the name of the component and the value is a list of facts produced by that component.

  ## Examples

      iex> require Runic
      iex> alias Runic.Workflow
      iex> workflow = Runic.workflow(steps: [
      ...>   Runic.step(fn x -> x + 1 end, name: :add),
      ...>   Runic.step(fn x -> x * 2 end, name: :mult)
      ...> ])
      iex> pbc = workflow |> Workflow.react(5) |> Workflow.productions_by_component()
      iex> is_map(pbc)
      true
      iex> Map.keys(pbc) |> Enum.sort()
      [:add, :mult]
  """
  def productions_by_component(%__MODULE__{components: components} = wrk) do
    Map.new(components, fn {name, component} ->
      productions = productions(wrk, component)

      {name, productions}
    end)
  end

  @doc """
  Returns the raw values from all produced facts.

  This is the most common way to extract results from a workflow.
  Returns unwrapped values without the `%Fact{}` struct metadata.

  ## Example

      iex> require Runic
      iex> alias Runic.Workflow
      iex> workflow = Runic.workflow(steps: [Runic.step(fn x -> x * 2 end)])
      iex> workflow |> Workflow.react(5) |> Workflow.raw_productions()
      [10]

  ## By Component Name

      iex> require Runic
      iex> alias Runic.Workflow
      iex> workflow = Runic.workflow(
      ...>   steps: [Runic.step(fn x -> x * 2 end, name: :double)]
      ...> )
      iex> workflow |> Workflow.react(5) |> Workflow.raw_productions(:double)
      [10]
  """
  def raw_productions(%__MODULE__{graph: graph}) do
    for %Multigraph.Edge{v2: %Fact{value: value}} <-
          Multigraph.edges(graph, by: [:produced, :state_produced, :state_initiated, :reduced]) do
      value
    end
  end

  @doc """
  Returns a map of component name to raw production values for all components.

  Like `raw_productions/1` but grouped by component name.

  ## Example

      require Runic
      alias Runic.Workflow

      workflow = Runic.workflow(
        steps: [
          {Runic.step(fn x -> x + 1 end, name: "step 1"),
           [Runic.step(fn x -> x + 2 end, name: "step 2")]}
        ]
      )

      %{"step 1" => [2], "step 2" => [4]} =
        workflow
        |> Workflow.react_until_satisfied(1)
        |> Workflow.raw_productions_by_component()
  """
  def raw_productions_by_component(%__MODULE__{components: components} = wrk) do
    Map.new(components, fn {name, component} ->
      productions = raw_productions(wrk, component)

      {name, productions}
    end)
  end

  def raw_productions(%__MODULE__{} = wrk, component_name)
      when is_atom(component_name) or is_binary(component_name) do
    cmp = get_component(wrk, component_name)

    raw_productions(wrk, cmp)
  end

  def raw_productions(%__MODULE__{} = wrk, component) do
    for %Fact{value: value} <- productions(wrk, component), do: value
  end

  @doc """
  Extracts structured results from a workflow.

  When `component_names` is a list, extracts the last produced value for each
  named component, independent of output port declarations.

  When `component_names` is `nil` (default) and the workflow declares
  `output_ports`, returns a map keyed by port name with values extracted
  according to each port's `:from` binding and `:cardinality`.

  When `component_names` is `nil` and no `output_ports` are declared, falls
  back to `raw_productions_by_component/1`.

  ## Options

    - `:facts` — when `true`, returns `%Fact{}` structs instead of raw values.
      Default `false`.
    - `:all` — when `true`, returns all produced values as a list instead of
      just the last one, regardless of port cardinality. Default `false`.

  ## Examples

      # With output ports
      workflow = Runic.workflow(
        name: :pipeline,
        steps: [{Runic.step(&parse/1, name: :parse),
                 [Runic.step(&price/1, name: :price)]}],
        output_ports: [total: [type: :float, from: :price]]
      )

      %{total: 42.50} =
        workflow
        |> Workflow.react_until_satisfied(order)
        |> Workflow.results()

      # Explicit component selection
      %{add: 6, mult: 10} =
        workflow
        |> Workflow.react_until_satisfied(5)
        |> Workflow.results([:add, :mult])

      # With options
      %{price: [%Fact{}, %Fact{}]} =
        Workflow.results(workflow, [:price], facts: true, all: true)

      # Use output ports with options
      %{total: [42.50, 43.00]} =
        Workflow.results(workflow, nil, all: true)
  """
  @spec results(t(), [atom() | binary()] | nil, keyword()) :: map()
  def results(workflow, component_names \\ nil, opts \\ [])

  # Explicit component selection
  def results(%__MODULE__{} = workflow, component_names, opts)
      when is_list(component_names) do
    return_facts = Keyword.get(opts, :facts, false)
    return_all = Keyword.get(opts, :all, false)

    Map.new(component_names, fn name ->
      values = extract_productions(workflow, name, return_facts)
      {name, select_value(values, :one, return_all)}
    end)
  end

  # Port-driven extraction
  def results(%__MODULE__{output_ports: ports} = workflow, nil, opts)
      when is_list(ports) do
    return_facts = Keyword.get(opts, :facts, false)
    return_all = Keyword.get(opts, :all, false)

    Map.new(ports, fn {port_name, port_opts} ->
      component_name = Keyword.get(port_opts, :from, port_name)

      cardinality =
        Keyword.get_lazy(port_opts, :cardinality, fn ->
          exported_cardinality(workflow, component_name, :sets.new(version: 2))
        end)

      values = extract_productions(workflow, component_name, return_facts)
      {port_name, select_value(values, cardinality, return_all)}
    end)
  end

  # Fallback: no ports, no explicit names
  def results(%__MODULE__{} = workflow, nil, opts) do
    if Keyword.get(opts, :facts, false) do
      productions_by_component(workflow)
    else
      raw_productions_by_component(workflow)
    end
  end

  defp exported_cardinality(workflow, reference, seen) do
    case soft_component_ref(workflow, reference) do
      %Runic.Workflow.Call{} ->
        :many

      %__MODULE__{} = component ->
        id = Components.vertex_id_of(component)

        if :sets.is_element(id, seen) do
          :one
        else
          compiled_ports =
            workflow.graph
            |> Multigraph.out_edges(component, by: :component_of)
            |> Enum.filter(&(&1.properties[:kind] == :output))
            |> Enum.flat_map(&Map.get(&1.properties, :ports, []))

          exports =
            Component.outputs(component)
            |> Enum.filter(fn {port, schema} ->
              is_list(schema) and (port in compiled_ports or Keyword.has_key?(schema, :from))
            end)

          groups =
            Enum.group_by(exports, fn {port, schema} ->
              case Enum.find(
                     Multigraph.out_edges(workflow.graph, component, by: :component_of),
                     &(&1.properties[:kind] == :output and
                         port in Map.get(&1.properties, :ports, []))
                   ) do
                %{v2: producer} -> {:producer, Components.vertex_id_of(producer)}
                _ -> {:reference, Keyword.get(schema, :from)}
              end
            end)

          case Map.values(groups) do
            [aliases] ->
              overrides =
                Enum.flat_map(aliases, fn {_, schema} ->
                  case Keyword.fetch(schema, :cardinality) do
                    {:ok, value} -> [value]
                    :error -> []
                  end
                end)
                |> Enum.uniq()

              case overrides do
                [value] ->
                  value

                [] ->
                  inherited =
                    Enum.map(aliases, fn {_, schema} ->
                      case Keyword.fetch(schema, :from) do
                        {:ok, source} ->
                          exported_cardinality(workflow, source, :sets.add_element(id, seen))

                        :error ->
                          :one
                      end
                    end)
                    |> Enum.uniq()

                  if length(inherited) == 1, do: hd(inherited), else: :one

                _ ->
                  :one
              end

            _ ->
              :one
          end
        end

      _ ->
        :one
    end
  end

  defp soft_component_ref(workflow, %Runic.Identity{} = hash), do: get_by_hash(workflow, hash)
  defp soft_component_ref(workflow, hash) when is_integer(hash), do: get_by_hash(workflow, hash)
  defp soft_component_ref(workflow, reference), do: get_component(workflow, reference)

  defp extract_productions(workflow, component_name, return_facts) do
    case get_component(workflow, component_name) do
      nil ->
        []

      component ->
        if return_facts do
          productions(workflow, component)
        else
          raw_productions(workflow, component)
        end
    end
  end

  defp select_value(values, _cardinality, true = _return_all), do: values
  defp select_value(values, :many, false = _return_all), do: values
  defp select_value([], :one, false = _return_all), do: nil
  defp select_value(values, :one, false = _return_all), do: List.last(values)

  @spec facts(Runic.Workflow.t()) :: list(Runic.Workflow.Fact.t())
  @doc """
  Returns all facts in the workflow, including inputs and productions.

  Unlike `productions/1`, this includes input facts which have `ancestry: nil`.
  Useful for tracing the full causal chain of workflow execution.

  ## Example

      iex> require Runic
      iex> alias Runic.Workflow
      iex> workflow = Runic.workflow(steps: [Runic.step(fn x -> x * 2 end)])
      iex> facts = workflow |> Workflow.react(5) |> Workflow.facts()
      iex> length(facts)
      2
      iex> Enum.map(facts, & &1.value) |> Enum.sort()
      [5, 10]

  ## Ancestry

  - Input facts have `ancestry: nil`
  - Produced facts have `ancestry: {producer_hash, parent_fact_hash}`
  """
  def facts(%__MODULE__{graph: graph}) do
    for v <- Multigraph.vertices(graph), match?(%Fact{}, v), do: v
  end

  @doc false
  def matches(workflow), do: Private.matches(workflow)

  @doc """
  Executes one input in an observable, call-scoped admission boundary.

  Returns the updated reusable workflow and a `%Runic.Workflow.Execution{}`.
  The execution ID and input Fact occurrence ID distinguish repeated equal
  inputs. Pass an existing `:execution_id` to use the same correlation identity.

  `input` is a portable payload value. To use the value from an existing Fact,
  pass `fact.value`; this API creates its own input occurrence and does not
  accept a Fact envelope as the occurrence.

  Outcomes keep actual acceptance or uncertainty order. Stable consumer order
  is available through `Runic.Workflow.Execution.ordered_outcomes/2`.

  This immediate API has no Store acknowledgement, so its persistence status is
  `:not_managed`. It does not add a permanent halt to the workflow. A stopped
  execution can leave ready work in the returned workflow for a later call.

  ## Options

  Accepts the options of `react_until_satisfied/3`, plus:

    * `:execution_id` - an optional `%Runic.Identity{domain: :execution}`
    * `:runnable_order` - defaults to `:stable` for this observation API

  ## Example

      iex> require Runic
      iex> alias Runic.Workflow
      iex> workflow = Runic.workflow(steps: [Runic.step(&(&1 * 2), name: :double)])
      iex> {_workflow, execution} = Workflow.execute(workflow, 3)
      iex> execution.quiescent?
      true
      iex> Runic.Workflow.Execution.outputs(execution)
      [6]
  """
  @spec execute(t(), term(), keyword()) :: {t(), Execution.t()}
  def execute(%__MODULE__{} = workflow, input, opts \\ []) when is_list(opts) do
    run_opts =
      opts
      |> Keyword.delete(:execution_id)
      |> Keyword.put_new(:runnable_order, :stable)
      |> maybe_convert_deadline()

    {execution, input_fact} = Execution.start_buffered(workflow, input, opts)
    emit_events = workflow.emit_events
    uncommitted_events = workflow.uncommitted_events

    observed_workflow = maybe_apply_run_context(%{workflow | emit_events: true}, run_opts)
    policies = resolve_effective_policies(observed_workflow, run_opts)
    driver_opts = Keyword.put(build_driver_opts(run_opts), :emit_events, true)

    {observed_workflow, planning_failure, execution} =
      observed_workflow
      |> plan(input_fact)
      |> activate_matches_with_result(
        &execute_with_policy(&1, policies, driver_opts),
        execution,
        Keyword.get(run_opts, :runnable_order)
      )

    {observed_workflow, stopped?, execution} =
      if planning_failure do
        {observed_workflow, true, execution}
      else
        do_react_until_satisfied(
          observed_workflow,
          is_runnable?(observed_workflow),
          run_opts,
          execution
        )
      end

    admission = if stopped?, do: :stopped, else: :open

    execution =
      Execution.observe(
        execution,
        observed_workflow,
        [],
        admission,
        %{status: :not_managed, event_cursor: nil, pending_events: 0}
      )

    returned_workflow =
      if emit_events do
        observed_workflow
      else
        %{
          observed_workflow
          | emit_events: false,
            runnable_events: workflow.runnable_events,
            uncommitted_events: uncommitted_events
        }
      end

    {returned_workflow, execution}
  end

  @doc """
  Executes a single reaction cycle using the three-phase model.

  This function advances the workflow by one "generation". It executes ready
  steps/rules until a final failure stops admission. Use `react_until_satisfied/3`
  to evaluate successive generations within the same admission scope.

  Each call starts a new scope. A failed Runnable stops new work in that call.
  `:skip` and a successful retry/fallback allow admission to continue. Async
  execution retains results from tasks already admitted. Ready work remains in
  the returned graph and can run in a later call. There is no permanent graph halt.

  Async results are applied in completion order. Use serial evaluation or a
  scheduler with an explicit application order when state or effect order matters.

  If an async task exits or reaches the outer `:timeout` without a result, its
  outcome is uncertain. The call logs that loss, stops admission, and retains
  the activation. A later call can repeat external effects. Use a policy
  `:timeout_ms` for node-level timeout, retry, and fallback handling. This API
  returns a graph, not a structured execution outcome.

  With event emission enabled, accepted attempts append dispatched, completed,
  or failed lifecycle events to `runnable_events`. Executor loss records an
  `ExecutionUncertain` observation with its prepared activation identities and
  observed reason. Replay retains that observation without consuming the work
  or claiming that an Action failed or an external effect did not occur.

  Ready-work retention is subject to the existing structural downstream
  suppression in `apply_runnable/2`. It does not isolate failure between inputs
  or guarantee exact replay of a partly ready Join after failure.

  ## Basic Usage

      iex> require Runic
      iex> alias Runic.Workflow
      iex> workflow = Runic.workflow(steps: [Runic.step(fn x -> x * 2 end)])
      iex> workflow = Workflow.react(workflow, 5)
      iex> Workflow.raw_productions(workflow)
      [10]

  ## Options

  - `:async` - When `true`, executes runnables in parallel in a caller-owned task scope.
    Useful for I/O-bound workflows. Default: `false` (serial execution)
  - `:max_concurrency` - Maximum parallel tasks when `async: true`. Default: `System.schedulers_online()`
  - `:timeout` - Timeout for each task when `async: true`. Default: `:infinity`
  - `:runnable_order` - `:stable` orders ready work by causal depth and activation
    identity. A one-argument function supplies a consumer sort key for each
    Runnable, including eager matches in `execute/3`. Key exceptions propagate
    before work in the selected ready set starts. Omit the option to keep
    the existing unspecified enumeration order.

  ## Parallel Execution

      workflow = Workflow.react(workflow, 5, async: true, max_concurrency: 4)
  """
  @spec react(t(), keyword()) :: t()
  def react(workflow, opts \\ [])

  def react(%__MODULE__{} = workflow, opts) when is_list(opts) do
    {workflow, _stopped?, _execution} = react_cycle(workflow, opts, nil)
    workflow
  end

  def react(%__MODULE__{} = wrk, %Fact{ancestry: nil} = fact) do
    react(wrk, fact, [])
  end

  def react(%__MODULE__{} = wrk, raw_fact) when not is_list(raw_fact) do
    react(wrk, Fact.new(value: raw_fact), [])
  end

  defp react_cycle(workflow, opts, execution) do
    if is_runnable?(workflow) do
      {workflow, runnables} = prepare_for_dispatch(workflow)
      runnables = order_runnables(runnables, Keyword.get(opts, :runnable_order))

      if Keyword.get(opts, :async, false) do
        execute_runnables_async(workflow, runnables, opts, execution)
      else
        execute_runnables_serial(workflow, runnables, opts, execution)
      end
    else
      {workflow, false, execution}
    end
  end

  @doc """
  Executes a single reaction cycle with the given input value.

  Plans through the match phase and executes one cycle of runnables.
  Commonly used with a raw value to start workflow processing.

  ## Options

  - `:async` - When `true`, executes runnables in parallel. Default: `false`
  - `:max_concurrency` - Maximum parallel tasks when `async: true`
  - `:timeout` - Timeout for each task when `async: true`
  - `:run_context` - A map of external values for `context/1` expressions.
    See `put_run_context/2` and `react_until_satisfied/3`.
  """
  @spec react(t(), Fact.t() | term(), keyword()) :: t()
  def react(%__MODULE__{} = wrk, %Fact{ancestry: nil} = fact, opts) do
    wrk
    |> maybe_apply_run_context(opts)
    |> invoke(root(), fact)
    |> react(opts)
  end

  def react(%__MODULE__{} = wrk, raw_fact, opts) do
    react(wrk, Fact.new(value: raw_fact), opts)
  end

  defp execute_runnables_serial(workflow, runnables, opts, execution) do
    policies = resolve_effective_policies(workflow, opts)
    driver_opts = Keyword.put(build_driver_opts(opts), :emit_events, workflow.emit_events)

    Enum.reduce_while(runnables, {workflow, false, execution}, fn runnable, {wrk, false, scope} ->
      {executed, events} = execute_with_policy(runnable, policies, driver_opts)
      wrk = wrk |> append_runnable_events(events) |> apply_runnable(executed)
      result = {wrk, executed.status == :failed, Execution.record(scope, wrk, executed)}
      if executed.status == :failed, do: {:halt, result}, else: {:cont, result}
    end)
  end

  defp order_runnables(runnables, nil), do: runnables
  defp order_runnables(runnables, :stable), do: Enum.sort_by(runnables, &Runnable.order_key/1)
  defp order_runnables(runnables, key) when is_function(key, 1), do: Enum.sort_by(runnables, key)

  defp execute_runnables_async(workflow, runnables, opts, execution) do
    max_concurrency = Keyword.get(opts, :max_concurrency, System.schedulers_online())
    timeout = Keyword.get(opts, :timeout, :infinity)
    policies = resolve_effective_policies(workflow, opts)
    driver_opts = Keyword.put(build_driver_opts(opts), :emit_events, workflow.emit_events)

    unless is_integer(max_concurrency) and max_concurrency > 0 do
      raise ArgumentError, "max_concurrency must be a positive integer"
    end

    unless timeout == :infinity or (is_integer(timeout) and timeout >= 0) do
      raise ArgumentError, "timeout must be a non-negative integer or :infinity"
    end

    Runic.TaskScope.with_scope(fn scope ->
      config = %{
        scope: scope,
        max_concurrency: max_concurrency,
        timeout: timeout,
        execution: execution,
        execute: &execute_with_policy(&1, policies, driver_opts)
      }

      async_cycle(workflow, runnables, %{}, false, config)
    end)
  end

  defp execute_with_policy(runnable, [], opts) do
    if Keyword.get(opts, :emit_events, false) or not is_nil(Keyword.get(opts, :deadline_at)) do
      case PolicyDriver.execute(runnable, %SchedulerPolicy{}, opts) do
        {%Runnable{}, _events} = result -> result
        %Runnable{} = executed -> {executed, []}
      end
    else
      {Invokable.execute(runnable.node, runnable), []}
    end
  end

  defp execute_with_policy(runnable, policies, opts) do
    case PolicyDriver.execute(runnable, SchedulerPolicy.resolve(runnable, policies), opts) do
      {%Runnable{}, _events} = result -> result
      %Runnable{} = executed -> {executed, []}
    end
  end

  defp async_cycle(workflow, pending, active, stopped?, config) do
    # Consume available results before using a free slot. A stopped scope drains
    # admitted tasks, but leaves all other activations ready for the next call.
    case receive_async_result(active, 0) do
      nil ->
        cond do
          not stopped? and pending != [] and map_size(active) < config.max_concurrency ->
            [runnable | rest] = pending
            execute = config.execute

            {handle, pid} =
              Runic.TaskScope.dispatch(config.scope, fn -> execute.(runnable) end)

            deadline =
              if config.timeout == :infinity,
                do: :infinity,
                else: System.monotonic_time(:millisecond) + config.timeout

            async_cycle(
              workflow,
              rest,
              Map.put(active, handle, {pid, deadline, runnable}),
              stopped?,
              config
            )

          map_size(active) == 0 ->
            {workflow, stopped?, config.execution}

          true ->
            deadline = active |> Map.values() |> Enum.map(&elem(&1, 1)) |> Enum.min()

            wait =
              if deadline == :infinity,
                do: :infinity,
                else: max(deadline - System.monotonic_time(:millisecond), 0)

            case receive_async_result(active, wait) do
              nil ->
                {ref, {_pid, _, _runnable}} =
                  Enum.find(active, fn {_, {_, at, _}} -> at == deadline end)

                :ok = Runic.TaskScope.cancel(config.scope, ref)

                # Scope replies precede cancellation acknowledgement. Preserve a
                # result that completed at the deadline instead of discarding it.
                case receive_async_result(%{ref => Map.fetch!(active, ref)}, 0) do
                  nil ->
                    apply_async_result(
                      {:down, ref, {:timeout, config.timeout}},
                      workflow,
                      pending,
                      active,
                      stopped?,
                      config
                    )

                  result ->
                    apply_async_result(result, workflow, pending, active, stopped?, config)
                end

              result ->
                apply_async_result(result, workflow, pending, active, stopped?, config)
            end
        end

      result ->
        apply_async_result(result, workflow, pending, active, stopped?, config)
    end
  end

  defp receive_async_result(active, timeout) do
    receive do
      {ref, executed} when is_map_key(active, ref) -> {:result, ref, executed}
      {:DOWN, ref, :process, _pid, reason} when is_map_key(active, ref) -> {:down, ref, reason}
    after
      timeout -> nil
    end
  end

  defp apply_async_result(
         {:result, ref, {%Runnable{} = executed, events}},
         workflow,
         pending,
         active,
         stopped?,
         config
       )
       when is_list(events) do
    apply_async_result(
      {:result, ref, executed},
      append_runnable_events(workflow, events),
      pending,
      active,
      stopped?,
      config
    )
  end

  defp apply_async_result(
         {:result, ref, %Runnable{} = executed},
         workflow,
         pending,
         active,
         stopped?,
         config
       ) do
    workflow = apply_runnable(workflow, executed)
    config = %{config | execution: Execution.record(config.execution, workflow, executed)}

    async_cycle(
      workflow,
      pending,
      Map.delete(active, ref),
      stopped? or executed.status == :failed,
      config
    )
  end

  defp apply_async_result({:result, ref, _invalid}, workflow, pending, active, stopped?, config) do
    apply_async_result({:down, ref, :invalid_result}, workflow, pending, active, stopped?, config)
  end

  defp apply_async_result({:down, ref, reason}, workflow, pending, active, _stopped?, config) do
    Logger.warning("Async execution outcome is uncertain: #{inspect(reason)}")
    {_pid, _deadline, runnable} = Map.fetch!(active, ref)
    workflow = record_execution_loss(workflow, runnable, reason)

    execution =
      Execution.record_uncertain(config.execution, workflow, {:runnable, runnable}, reason)

    config = %{config | execution: execution}
    async_cycle(workflow, pending, Map.delete(active, ref), true, config)
  end

  defp record_execution_loss(%__MODULE__{emit_events: true} = workflow, runnable, reason) do
    append_runnable_events(workflow, [ExecutionUncertain.new({:runnable, runnable}, reason)])
  end

  defp record_execution_loss(workflow, _runnable, _reason), do: workflow

  defp build_driver_opts(opts) do
    case Keyword.get(opts, :deadline_at) do
      nil -> []
      deadline_at -> [deadline_at: deadline_at]
    end
  end

  defp maybe_apply_run_context(workflow, opts) do
    case Keyword.get(opts, :run_context) do
      nil -> workflow
      ctx when is_map(ctx) -> put_run_context(workflow, ctx)
    end
  end

  defp resolve_effective_policies(workflow, opts) do
    runtime = Keyword.get(opts, :scheduler_policies)
    mode = Keyword.get(opts, :scheduler_policies_mode, :merge)
    base = workflow.scheduler_policies

    case {runtime, mode} do
      {nil, _} -> base
      {_, :replace} -> runtime
      {_, :merge} -> SchedulerPolicy.merge_policies(runtime, base)
    end
  end

  @doc """
  Executes the workflow until no more runnables remain or a failure stops admission.

  Evaluates successive reaction cycles within one call-scoped admission boundary.
  A failure ends this call after active tasks drain. A later call starts a new
  scope and can execute the ready work retained in the graph. See `react/2` for
  async uncertainty and timeout behavior.

  ## Basic Usage

      iex> require Runic
      iex> alias Runic.Workflow
      iex> workflow = Runic.workflow(
      ...>   steps: [
      ...>     {Runic.step(fn x -> x + 1 end, name: :add_one),
      ...>      [Runic.step(fn x -> x * 2 end, name: :double)]}
      ...>   ]
      ...> )
      iex> results = workflow |> Workflow.react_until_satisfied(5) |> Workflow.raw_productions()
      iex> Enum.sort(results)
      [6, 12]

  ## Options

  - `:async` - When `true`, executes runnables in parallel. Default: `false`
  - `:max_concurrency` - Maximum parallel tasks when `async: true`
  - `:timeout` - Timeout for each task when `async: true`
  - `:deadline_ms` - Wall-clock deadline for the entire workflow execution in milliseconds.
    The policy driver will fail runnables with `{:deadline_exceeded, remaining_ms}` if the
    deadline is reached. Converted to an absolute `deadline_at` monotonic time internally.
  - `:checkpoint` - A 1-arity function called after each react cycle with the updated workflow.
    Useful for persisting intermediate state in long-running durable workflows.
  - `:run_context` - A map of external values keyed by component name, made available
    to components that use `context/1` expressions. Supports a `:_global` key for
    values available to all components. See `put_run_context/2`.

  ## Warning

  Workflows that don't terminate (e.g., hooks that continuously add steps) will
  cause infinite loops. For non-terminating workflows, use `react/2` in a
  controlled loop with exit conditions.

  ## Best For

  - IEx/REPL experimentation
  - Scripts and notebooks
  - Testing workflows
  - Simple batch processing

  For production use with complex scheduling needs, consider `prepare_for_dispatch/1`
  with a custom scheduler process.
  """
  @spec react_until_satisfied(t(), Fact.t() | term(), keyword()) :: t()
  def react_until_satisfied(workflow, fact_or_value \\ nil, opts \\ [])

  def react_until_satisfied(%__MODULE__{} = workflow, nil, opts) do
    opts = maybe_convert_deadline(opts)
    workflow = maybe_apply_run_context(workflow, opts)

    {workflow, _stopped?, _execution} =
      do_react_until_satisfied(workflow, is_runnable?(workflow), opts, nil)

    workflow
  end

  def react_until_satisfied(%__MODULE__{} = wrk, %Fact{ancestry: nil} = fact, opts) do
    opts = maybe_convert_deadline(opts)
    wrk = maybe_apply_run_context(wrk, opts)

    wrk
    |> invoke(root(), fact)
    |> react_until_satisfied(nil, opts)
  end

  def react_until_satisfied(%__MODULE__{} = wrk, raw_fact, opts) do
    react_until_satisfied(wrk, Fact.new(value: raw_fact), opts)
  end

  defp maybe_convert_deadline(opts) do
    case {Keyword.get(opts, :deadline_ms), Keyword.get(opts, :deadline_at)} do
      {nil, _} ->
        opts

      {_deadline_ms, deadline_at} when not is_nil(deadline_at) ->
        # Already converted
        opts

      {deadline_ms, nil} ->
        deadline_at = System.monotonic_time(:millisecond) + deadline_ms

        opts
        |> Keyword.put(:deadline_at, deadline_at)
    end
  end

  defp do_react_until_satisfied(%__MODULE__{} = workflow, true = _is_runnable?, opts, execution) do
    checkpoint = Keyword.get(opts, :checkpoint)

    {workflow, stopped?, execution} = react_cycle(workflow, opts, execution)
    if is_function(checkpoint, 1), do: checkpoint.(workflow)

    if stopped?,
      do: {workflow, true, execution},
      else: do_react_until_satisfied(workflow, is_runnable?(workflow), opts, execution)
  end

  defp do_react_until_satisfied(
         %__MODULE__{} = workflow,
         false = _is_runnable?,
         _opts,
         execution
       ),
       do: {workflow, false, execution}

  @doc """
  Removes all `%Fact{}` vertices and generation integers from the workflow graph.

  This clears the workflow's accumulated memory while preserving its structure
  (steps, rules, conditions, and flow edges). Useful for long-running workflows
  to free memory between processing batches.

  ## Example

      require Runic
      alias Runic.Workflow

      workflow = Runic.workflow(steps: [Runic.step(fn x -> x + 1 end)])
      workflow = Workflow.react(workflow, 5)

      # Facts exist after reaction
      refute Enum.empty?(Workflow.facts(workflow))

      # Purge clears them
      workflow = Workflow.purge_memory(workflow)
      assert Enum.empty?(Workflow.facts(workflow))
  """
  def purge_memory(%__MODULE__{} = wrk) do
    %__MODULE__{
      wrk
      | graph:
          Multigraph.Reducers.Bfs.reduce(wrk.graph, wrk.graph, fn
            %Fact{} = fact, g ->
              {:next, Multigraph.delete_vertex(g, fact)}

            generation, g when is_integer(generation) ->
              {:next, Multigraph.delete_vertex(g, generation)}

            _node, g ->
              {:next, g}
          end)
    }
  end

  @doc """
  For a new set of inputs, `plan/2` prepares the workflow agenda for the next set of reactions by
  matching through left-hand-side conditions in the workflow network.

  For an inference engine's match -> select -> execute phase, this is the match phase.

  Runic Workflow evaluation is forward chaining meaning from the root of the graph it starts
    by evaluating the direct children of the root node. If the workflow has any sort of
    conditions (from rules, etc) these conditions are prioritized in the agenda for the next cycle.

  Plan will always match through a single level of nodes and identify the next runnable activations
  available.

  ## Examples

      iex> require Runic
      iex> alias Runic.Workflow
      iex> workflow = Runic.workflow(steps: [Runic.step(fn x -> x * 2 end, name: :double)])
      iex> workflow = Workflow.plan(workflow, 5)
      iex> Workflow.is_runnable?(workflow)
      true
      iex> workflow |> Workflow.react() |> Workflow.raw_productions()
      [10]
  """
  def plan(%__MODULE__{} = wrk, %Fact{} = fact) do
    invoke(wrk, root(), fact)
  end

  def plan(%__MODULE__{} = wrk, raw_fact) do
    plan(wrk, Fact.new(value: raw_fact))
  end

  @doc """
  `plan/1` will, for all next left hand side / match phase runnables activate and prepare next match runnables.

  ## Examples

      iex> require Runic
      iex> alias Runic.Workflow
      iex> rule = Runic.rule(fn x when x > 0 -> :positive end, name: :pos)
      iex> workflow = Runic.workflow(rules: [rule])
      iex> workflow = Workflow.plan(workflow, 5)
      iex> workflow = Workflow.plan(workflow)
      iex> Workflow.is_runnable?(workflow)
      true
  """
  def plan(%__MODULE__{} = wrk) do
    wrk
    |> maybe_prepare_next_generation_from_state_accumulations()
    |> next_match_runnables()
    |> Enum.reduce(wrk, fn {node, fact}, wrk ->
      invoke(wrk, node, fact)
    end)
  end

  @doc """
  Eagerly plans through all produced facts in the workflow that haven't yet activated
  subsequent runnables.

  This is useful for after a workflow has already been ran and satisfied without runnables
  and you want to continue preparing reactions in the workflow from output facts.

  Finds facts via `:produced` edges that don't have pending `:runnable` or `:matchable` edges.
  Stops at the first failed match, leaving unstarted activations in the returned
  workflow. A later planning or execution call can continue that work.

  ## Examples

      iex> require Runic
      iex> alias Runic.Workflow
      iex> workflow = Runic.workflow(steps: [
      ...>   {Runic.step(fn x -> x + 1 end, name: :add),
      ...>    [Runic.step(fn x -> x * 2 end, name: :double)]}
      ...> ])
      iex> workflow = Workflow.react_until_satisfied(workflow, 5)
      iex> Workflow.is_runnable?(workflow)
      false
      iex> workflow = Workflow.plan_eagerly(workflow)
      iex> Workflow.is_runnable?(workflow)
      true
  """
  def plan_eagerly(%__MODULE__{} = workflow) do
    {workflow, _failed} = plan_eagerly_with_result(workflow)
    workflow
  end

  # Keep the outcome outside the reusable graph. Managed drivers must observe
  # match failures before admitting any right-hand-side work.
  @doc false
  @spec plan_eagerly_with_result(t()) :: {t(), Runnable.t() | nil}
  def plan_eagerly_with_result(%__MODULE__{graph: graph} = workflow) do
    # Find all produced facts that don't have pending activations
    # Also exclude facts that have :ran edges - those have already been processed
    new_productions =
      for edge <- Multigraph.edges(graph, by: [:produced, :state_produced, :reduced]),
          fact = edge.v2,
          is_struct(fact, Fact),
          Enum.empty?(Multigraph.out_edges(graph, fact, by: [:runnable, :matchable, :ran])) do
        fact
      end
      |> Enum.uniq()

    Enum.reduce(new_productions, workflow, fn output_fact, wrk ->
      plan(wrk, output_fact)
    end)
    |> activate_matches_with_result()
  end

  @doc """
  Invokes all left hand side / match-phase runnables in the workflow for a given input fact until all are satisfied.

  On success, only right hand side runnables remain for react or
  react_until_satisfied. A failed match stops this planning call and retains
  unstarted matches. The graph itself has no persistent failure scope.

  ## Examples

      iex> require Runic
      iex> alias Runic.Workflow
      iex> rule = Runic.rule(fn x when x > 0 -> :positive end, name: :pos)
      iex> workflow = Runic.workflow(rules: [rule])
      iex> workflow = Workflow.plan_eagerly(workflow, 5)
      iex> Workflow.is_runnable?(workflow)
      true
      iex> workflow |> Workflow.react() |> Workflow.raw_productions()
      [:positive]
  """
  def plan_eagerly(%__MODULE__{} = workflow, input) do
    {workflow, _failed} = plan_eagerly_with_result(workflow, input)
    workflow
  end

  @doc false
  @spec plan_eagerly_with_result(t(), Fact.t() | term()) :: {t(), Runnable.t() | nil}
  def plan_eagerly_with_result(%__MODULE__{} = workflow, input) do
    workflow
    |> plan(input)
    |> activate_matches_with_result()
  end

  defp activate_matches_with_result(workflow) do
    {workflow, failed, _execution} =
      activate_matches_with_result(
        workflow,
        &{Invokable.execute(&1.node, &1), []},
        nil
      )

    {workflow, failed}
  end

  defp activate_matches_with_result(workflow, execute, execution, order \\ nil) do
    {workflow, matches} = ordered_match_runnables(workflow, order)

    case matches do
      [] ->
        {workflow, nil, execution}

      [match | _] ->
        # Read a fresh frontier after applying each match. Recursing inside a
        # reduce over an older frontier can execute an already-consumed match.
        {workflow, result} = invoke_match_with_result(workflow, match, execute)
        execution = if result, do: Execution.record(execution, workflow, result), else: execution

        case result do
          %Runnable{status: :failed} -> {workflow, result, execution}
          _ -> activate_matches_with_result(workflow, execute, execution, order)
        end
    end
  end

  defp ordered_match_runnables(workflow, key) when is_function(key, 1) do
    {workflow, runnables} =
      workflow
      |> next_match_runnables()
      |> Enum.reduce({workflow, []}, fn {node, fact}, {wrk, runnables} ->
        case Invokable.prepare(node, wrk, fact) do
          {:ok, runnable} -> {wrk, [runnable | runnables]}
          {action, reducer} when action in [:skip, :defer] -> {reducer.(wrk), runnables}
        end
      end)

    {workflow, runnables |> Enum.reverse() |> order_runnables(key)}
  end

  defp ordered_match_runnables(workflow, _order),
    do: {workflow, next_match_runnables(workflow)}

  defp invoke_match_with_result(workflow, %Runnable{} = runnable, execute),
    do: execute_and_apply_runnable(workflow, runnable, execute)

  defp invoke_match_with_result(workflow, {node, fact}, execute),
    do: invoke_with_result(workflow, node, fact, execute)

  @doc """
  Executes the Invokable protocol for a runnable step and fact using the three-phase model.

  This is a lower level API than as with the react or plan functions intended for process based
  scheduling and execution of workflows.

  The three-phase execution model:
  1. **Prepare** - Extract minimal context from workflow, build a `%Runnable{}`
  2. **Execute** - Run the node's work function in isolation
  3. **Apply** - Reduce results back into the workflow

  See `invoke_with_events/2` for a version that returns events produced by the invokation that can be
  persisted incrementally as the workflow is executed for durable execution of long running workflows.

  ## Examples

      require Runic
      alias Runic.Workflow
      alias Runic.Workflow.Fact

      step = Runic.step(fn x -> x * 2 end, name: :double)
      workflow = Workflow.new() |> Workflow.add(step)
      fact = Fact.new(value: 5)

      workflow = Workflow.invoke(workflow, Workflow.root(), fact)
      Workflow.is_runnable?(workflow)
      # => true
  """
  def invoke(%__MODULE__{} = wrk, step, fact) do
    {workflow, _result} = invoke_with_result(wrk, step, fact)
    workflow
  end

  defp invoke_with_result(wrk, step, fact) do
    invoke_with_result(wrk, step, fact, &{Invokable.execute(&1.node, &1), []})
  end

  defp invoke_with_result(wrk, step, fact, execute) do
    case Invokable.prepare(step, wrk, fact) do
      {:ok, runnable} ->
        execute_and_apply_runnable(wrk, runnable, execute)

      {:skip, reducer_fn} ->
        {reducer_fn.(wrk), nil}

      {:defer, reducer_fn} ->
        {reducer_fn.(wrk), nil}
    end
  end

  defp execute_and_apply_runnable(workflow, runnable, execute) do
    {executed, events} = execute.(runnable)
    {workflow |> append_runnable_events(events) |> apply_runnable(executed), executed}
  end

  @doc """
  Executes the Invokable protocol for runnable.

  ## Examples

      require Runic
      alias Runic.Workflow
      alias Runic.Workflow.Invokable

      step = Runic.step(fn x -> x * 2 end, name: :double)
      workflow = Workflow.new() |> Workflow.add(step)
      workflow = Workflow.plan_eagerly(workflow, 5)

      [runnable | _] = Workflow.prepared_runnables(workflow)
      executed = Workflow.execute_runnable(runnable)
      executed.status
      # => :completed
  """
  def execute_runnable(%Runnable{} = runnable) do
    Invokable.execute(runnable.node, runnable)
  end

  @doc false
  @deprecated "Use causal_depth/2 or ancestry_depth/2 instead"
  def causal_generation(%__MODULE__{} = workflow, %Fact{} = fact) do
    Private.causal_generation(workflow, fact)
  end

  @doc """
  Executes the Invokable protocol for a runnable step and fact and returns all newly caused events produced by the invokation.

  This API is intended to enable durable execution of long running workflows by returning events that can be persisted elsewhere
  so the workflow state can be rebuilt with `from_log/1`.

  ## Examples

      require Runic
      alias Runic.Workflow
      alias Runic.Workflow.Fact

      step = Runic.step(fn x -> x * 2 end, name: :double)
      workflow = Workflow.new() |> Workflow.add(step)
      fact = Fact.new(value: 5)

      {workflow, events} = Workflow.invoke_with_events(workflow, Workflow.root(), fact)
      is_list(events)
      # => true
  """
  def invoke_with_events(%__MODULE__{} = wrk, step, fact) do
    wrk = invoke(wrk, step, fact)
    new_events = events_produced_since(wrk, fact)

    {wrk, new_events}
  end

  @doc """
  Returns all %ReactionOccurred{} events caused since the given fact.

  Uses ancestry-based causal ordering. Returns events with depth greater than
  the reference fact's depth, scoped to the same causal root.

  ## Examples

      require Runic
      alias Runic.Workflow
      alias Runic.Workflow.Fact

      step = Runic.step(fn x -> x * 2 end, name: :double)
      workflow = Workflow.new() |> Workflow.add(step)
      fact = Fact.new(value: 5)
      workflow = Workflow.react(workflow, fact)
      events = Workflow.events_produced_since(workflow, fact)
      length(events) > 0
      # => true
  """
  def events_produced_since(
        %__MODULE__{graph: graph} = wrk,
        %Fact{} = fact
      ) do
    ref_depth = ancestry_depth(wrk, fact)
    ref_root = root_ancestor_hash(wrk, fact)

    reaction_labels = [
      :produced,
      :state_produced,
      :reduced,
      :satisfied,
      :state_initiated,
      :fan_out,
      :joined
    ]

    Multigraph.edges(graph,
      by: reaction_labels,
      where: fn edge -> edge.weight > ref_depth end
    )
    |> Enum.filter(fn edge ->
      # Only include facts from the same causal chain
      case edge.v2 do
        %Fact{} = produced_fact ->
          root_ancestor_hash(wrk, produced_fact) == ref_root

        _ ->
          true
      end
    end)
    |> Enum.map(fn edge ->
      %ReactionOccurred{
        from: edge.v1,
        to: edge.v2,
        reaction: edge.label,
        weight: edge.weight,
        properties: edge.properties
      }
    end)
  end

  defp next_match_runnables(%__MODULE__{graph: graph}) do
    for %{v1: fact, v2: step} <- Multigraph.edges(graph, by: :matchable) do
      {step, fact}
    end
  end

  @doc """
  Returns `true` if the workflow has pending work (runnable or matchable nodes).

  Use this in scheduler loops to determine when to stop processing.

  ## Example

      iex> require Runic
      iex> alias Runic.Workflow
      iex> workflow = Runic.workflow(steps: [Runic.step(fn x -> x * 2 end)])
      iex> Workflow.is_runnable?(workflow)
      false
      iex> workflow = Workflow.plan_eagerly(workflow, 5)
      iex> Workflow.is_runnable?(workflow)
      true
      iex> workflow = Workflow.react(workflow)
      iex> Workflow.is_runnable?(workflow)
      false
  """
  @spec is_runnable?(Runic.Workflow.t()) :: boolean()
  def is_runnable?(%__MODULE__{graph: graph}) do
    map_size(Map.get(graph.edge_index, :runnable, %{})) > 0 or
      map_size(Map.get(graph.edge_index, :matchable, %{})) > 0
  end

  @doc """
  Returns a list of `{node, fact}` pairs ready for activation in the next cycle.

  All runnables returned are independent and can be executed in parallel.
  This is a low-level API for custom schedulers. For most use cases, prefer
  `prepare_for_dispatch/1` which returns fully prepared `%Runnable{}` structs.

  ## Example

      runnables = Workflow.next_runnables(workflow)
      # => [{%Step{name: :add}, %Fact{value: 5}}, ...]
  """
  def next_runnables(%__MODULE__{graph: graph}) do
    for %Multigraph.Edge{} = edge <- Multigraph.edges(graph, by: [:runnable, :matchable]) do
      {edge.v2, edge.v1}
    end
  end

  def next_runnables(workflow, fact_or_raw), do: Private.next_runnables(workflow, fact_or_raw)

  @doc false
  def log_fact(workflow, fact), do: Private.log_fact(workflow, fact)

  defp maybe_prepare_next_generation_from_state_accumulations(workflow), do: workflow

  @doc false
  @deprecated "Generation counters removed; use ancestry_depth/2 for causal ordering"
  def prepare_next_generation(%__MODULE__{} = workflow, %Fact{} = fact),
    do: Private.prepare_next_generation(workflow, fact)

  def prepare_next_generation(%__MODULE__{} = workflow, [%Fact{} | _] = facts),
    do: Private.prepare_next_generation(workflow, facts)

  @doc false
  def draw_connection(workflow, node_1, node_2, connection, opts \\ []),
    do: Private.draw_connection(workflow, node_1, node_2, connection, opts)

  @doc false
  def mark_runnable_as_ran(workflow, step, fact),
    do: Private.mark_runnable_as_ran(workflow, step, fact)

  @doc false
  def prepare_next_runnables(workflow, node, fact),
    do: Private.prepare_next_runnables(workflow, node, fact)

  @doc """
  Computes the causal depth of a fact from its ancestry chain.

  Replaces generation counter for causal ordering. A fact with no ancestry
  (root input) has depth 0. Each causal step adds 1 to the depth.

  A production edge can record depth as its weight. When the weight is
  ambiguous, follow the fact's parent to the nearest recorded ancestor.

  ## Examples

      iex> ancestry_depth(workflow, root_fact)
      0

      iex> ancestry_depth(workflow, fact_after_two_steps)
      2
  """
  @spec ancestry_depth(t(), Fact.t() | FactRef.t()) :: non_neg_integer()
  def ancestry_depth(%__MODULE__{}, %Fact{ancestry: nil}), do: 0
  def ancestry_depth(%__MODULE__{}, %FactRef{ancestry: nil}), do: 0

  def ancestry_depth(
        %__MODULE__{graph: graph} = workflow,
        %{ancestry: {producer_hash, parent_fact_hash}, hash: hash} = fact
      )
      when is_struct(fact, Fact) or is_struct(fact, FactRef) do
    case recorded_depth(graph, producer_hash, hash) do
      nil ->
        case Map.get(graph.vertices, parent_fact_hash) do
          %Fact{} = parent -> 1 + ancestry_depth(workflow, parent)
          %FactRef{} = parent -> 1 + ancestry_depth(workflow, parent)
          nil -> 1
        end

      depth ->
        depth
    end
  end

  # Multigraph defaults to 1 when a custom node omits the depth. An initial
  # accumulator state uses the triggering input's depth but has its own parent.
  # In both cases only the ancestry link establishes the depth.
  @production_labels [:produced, :state_produced, :reduced, :fan_out]

  defp recorded_depth(graph, producer_hash, fact_hash) do
    graph
    |> Multigraph.edges(producer_hash, fact_hash)
    |> Enum.find_value(fn
      %{label: label, weight: weight}
      when label in @production_labels and is_integer(weight) and weight > 1 ->
        weight

      _edge ->
        nil
    end)
  end

  @doc """
  Returns the causal depth of a fact by walking its ancestry chain.

  Alias for `ancestry_depth/2`. For facts without ancestry (root inputs), returns 0.

  ## Examples

      iex> causal_depth(workflow, root_fact)
      0

      iex> causal_depth(workflow, produced_fact)
      3  # produced after 3 causal steps
  """
  @spec causal_depth(t(), Fact.t() | FactRef.t()) :: non_neg_integer()
  def causal_depth(%__MODULE__{} = workflow, fact)
      when is_struct(fact, Fact) or is_struct(fact, FactRef) do
    ancestry_depth(workflow, fact)
  end

  @doc """
  Finds the root ancestor fact hash for a given fact.

  Walks the ancestry chain until it finds a fact with `ancestry: nil` (root input).
  Returns the hash of that root fact, or the fact's own hash if it is a root.
  Supports both `Fact` and `FactRef` ancestors without loading their values.

  ## Examples

      iex> root_ancestor_hash(workflow, root_fact)
      123456  # root_fact.hash

      iex> root_ancestor_hash(workflow, deeply_nested_fact)
      123456  # hash of the original root input
  """
  @spec root_ancestor_hash(t(), Fact.t() | FactRef.t()) :: Fact.hash() | nil
  def root_ancestor_hash(%__MODULE__{}, %{ancestry: nil, hash: hash} = fact)
      when is_struct(fact, Fact) or is_struct(fact, FactRef),
      do: hash

  def root_ancestor_hash(
        %__MODULE__{graph: graph} = workflow,
        %{ancestry: {_producer_hash, parent_fact_hash}} = fact
      )
      when is_struct(fact, Fact) or is_struct(fact, FactRef) do
    case Map.get(graph.vertices, parent_fact_hash) do
      parent_fact when is_struct(parent_fact, Fact) or is_struct(parent_fact, FactRef) ->
        root_ancestor_hash(workflow, parent_fact)

      nil ->
        nil
    end
  end

  @doc """
  Gets the hooks for a given node hash.

  Returns a tuple of {before_hooks, after_hooks} for use in CausalContext.
  """
  @spec get_hooks(t(), integer()) :: {list(), list()}
  def get_hooks(workflow, node_hash), do: Private.get_hooks(workflow, node_hash)

  # =============================================================================
  # Three-Phase Execution API (Phase 4 & 5)
  # =============================================================================

  @doc """
  Returns a list of prepared `%Runnable{}` structs ready for execution.

  This is the three-phase version of `next_runnables/1`. Each runnable contains
  everything needed to execute independently of the workflow.

  ## Three-Phase Execution Model

  1. **Prepare** - This function calls `Invokable.prepare/3` for each pending node
  2. **Execute** - Call `Invokable.execute/2` on each runnable (can be parallelized)
  3. **Apply** - Call `Workflow.apply_runnable(workflow, runnable)` to fold events back

  ## Returns

  A list of `%Runnable{}` structs with status `:pending`, ready for `execute/2`.
  Nodes that return `{:skip, _}` or `{:defer, _}` from prepare are handled immediately
  and not included in the returned list.

  ## Example

      runnables = Workflow.prepared_runnables(workflow)
      executed = Enum.map(runnables, &Invokable.execute(&1.node, &1))
      workflow = Enum.reduce(executed, workflow, &Workflow.apply_runnable(&2, &1))
  """
  @spec prepared_runnables(t()) :: [Runnable.t()]
  def prepared_runnables(%__MODULE__{graph: graph} = workflow) do
    for %Multigraph.Edge{} = edge <- Multigraph.edges(graph, by: [:runnable, :matchable]),
        node = edge.v2,
        fact = edge.v1,
        runnable <- prepare_node(workflow, node, fact) do
      runnable
    end
  end

  defp prepare_node(workflow, node, fact) do
    case Invokable.prepare(node, workflow, fact) do
      {:ok, runnable} -> [runnable]
      {:skip, _reducer_fn} -> []
      {:defer, _reducer_fn} -> []
    end
  end

  @doc """
  Prepares all available runnables for external dispatch.

  Returns `{workflow, [%Runnable{}]}` where the workflow may have been updated
  by skip/defer reducers, and the runnables list contains nodes ready for execution.

  This is designed for external schedulers that want to dispatch execution
  to worker pools or distributed systems.

  ## Example

      {workflow, runnables} = Workflow.prepare_for_dispatch(workflow)

      # Dispatch to worker pool (can be parallel)
      executed = Task.async_stream(runnables, fn r ->
        Invokable.execute(r.node, r)
      end, timeout: :infinity)

      # Apply results back
      workflow = Enum.reduce(executed, workflow, fn {:ok, r}, w ->
        Workflow.apply_runnable(w, r)
      end)
  """
  @spec prepare_for_dispatch(t()) :: {t(), [Runnable.t()]}
  def prepare_for_dispatch(%__MODULE__{graph: graph} = workflow) do
    workflow = Runic.Workflow.Batch.validate!(workflow)

    Multigraph.edges(graph, by: [:runnable, :matchable])
    |> Enum.reduce({workflow, []}, fn %Multigraph.Edge{v2: node, v1: fact}, {wrk, runnables} ->
      case Invokable.prepare(node, wrk, fact) do
        {:ok, runnable} ->
          {wrk, [runnable | runnables]}

        {:skip, reducer_fn} ->
          {reducer_fn.(wrk), runnables}

        {:defer, reducer_fn} ->
          {reducer_fn.(wrk), runnables}
      end
    end)
    |> then(fn {wrk, runnables} -> {wrk, Enum.reverse(runnables)} end)
  end

  @doc """
  Lazily enumerates pending activation references without preparing node contexts.

  Each descriptor contains `:fact_hash`, `:node_hash`, and `:activation_kind`.
  Enumeration order is unspecified. The stream is tied to this immutable workflow
  snapshot and retains it until released; it is a local selection tool, not a
  transport envelope. Create a new stream after applying results or composing nodes.

  Only active edge partitions are visited. Resolve FactRef inputs before
  preparation, as for the eager dispatch API. Each partition is indexed at both
  ends. Visit the side of the first entry so that selecting one activation
  does not scan the other endpoints of a wide fan-out or join.
  """
  @spec activation_descriptors(t()) :: Enumerable.t()
  def activation_descriptors(%__MODULE__{graph: graph}) do
    [:runnable, :matchable]
    |> Stream.flat_map(fn label ->
      owners = Map.get(graph.edge_index, label, %{})

      case :maps.next(:maps.iterator(owners)) do
        :none ->
          []

        {first, _, _} ->
          from_facts? = fact_owner?(graph, first)

          owners
          |> dispatch_map_entries()
          |> Stream.filter(fn {owner, _keys} -> fact_owner?(graph, owner) == from_facts? end)
          |> Stream.flat_map(fn {_owner, keys} ->
            Stream.map(dispatch_keys(keys), fn {from, to} ->
              %{fact_hash: from, node_hash: to, activation_kind: label}
            end)
          end)
      end
    end)
  end

  # Enumerable.MapSet can build a list before delivering its first item.
  # Walk the map-backed representation lazily, retaining the Enumerable
  # fallback for other set layouts and old snapshots.
  defp dispatch_keys(%{__struct__: MapSet, map: entries}) when is_map(entries) do
    Stream.map(dispatch_map_entries(entries), &elem(&1, 0))
  end

  defp dispatch_keys(keys), do: keys

  defp fact_owner?(graph, owner) do
    vertex = Map.get(graph.vertices, owner)
    is_struct(vertex, Fact) or is_struct(vertex, FactRef)
  end

  # Use the map iterator explicitly: selecting a prefix must not first materialize
  # a list of every vertex in the active partition.
  defp dispatch_map_entries(map) do
    Stream.unfold(:maps.iterator(map), fn iterator ->
      case :maps.next(iterator) do
        :none -> nil
        {key, value, next} -> {{key, value}, next}
      end
    end)
  end

  @doc """
  Prepares a selected prefix of pending activations for external dispatch.

  Options:

    * `:limit` — maximum selected activations to prepare, including skip/defer
      results; defaults to `:infinity`. Zero performs no preparation.
    * `:exclude` — unary predicate on an activation descriptor. Matching
      activations are left untouched and do not count against the limit.

  Selection precedes `Invokable.prepare/3`, so only selected nodes resolve context.
  Skip/defer reducers are applied immediately, as in `prepare_for_dispatch/1`.
  Consequently an empty returned list does not guarantee the workflow is drained.
  Unselected work remains pending. Preparation does not reserve work: callers
  dispatching asynchronously must exclude in-flight activations on subsequent calls.

  With no options this delegates to the existing eager API, preserving its order.
  An explicit limit uses unspecified activation order; source-ordered FanIn folds
  remain coordinator-owned. The bound covers prepared contexts, not source data,
  full provenance, the FanOut emission barrier, or coordinator accumulator space.

  This API is opt-in for schedulers that permit prefix selection. Schedulers needing
  the complete frontier for grouping must continue using `prepare_for_dispatch/1`.
  """
  @spec prepare_for_dispatch(t(), keyword()) :: {t(), [Runnable.t()]}
  def prepare_for_dispatch(%__MODULE__{} = workflow, []), do: prepare_for_dispatch(workflow)

  def prepare_for_dispatch(%__MODULE__{} = workflow, opts) when is_list(opts) do
    opts = Keyword.validate!(opts, limit: :infinity, exclude: fn _ -> false end)
    limit = Keyword.fetch!(opts, :limit)
    exclude = Keyword.fetch!(opts, :exclude)

    unless limit == :infinity or (is_integer(limit) and limit >= 0) do
      raise ArgumentError, ":limit must be a non-negative integer or :infinity"
    end

    unless is_function(exclude, 1) do
      raise ArgumentError, ":exclude must be a unary activation-descriptor predicate"
    end

    descriptors = workflow |> activation_descriptors() |> Stream.reject(exclude)
    selected = if limit == :infinity, do: descriptors, else: Stream.take(descriptors, limit)

    selected
    |> Enum.reduce({workflow, []}, &prepare_descriptor/2)
    |> then(fn {wrk, runnables} -> {wrk, Enum.reverse(runnables)} end)
  end

  @doc false
  def prepare_one(workflow), do: prepare_slots(workflow, 1, MapSet.new())

  # Unlike the public prefix API, skip/defer transitions do not fill slots.
  # A Worker must keep scanning until it can dispatch or exhausts this frontier.
  @doc false
  def prepare_slots(workflow, 0, _active), do: {workflow, []}

  def prepare_slots(workflow, slots, active) when is_integer(slots) and slots > 0 do
    workflow = Runic.Workflow.Batch.validate!(workflow)

    workflow
    |> activation_descriptors()
    |> Stream.reject(&MapSet.member?(active, {&1.node_hash, &1.fact_hash}))
    |> Enum.reduce_while({workflow, [], slots}, fn descriptor, {wrk, ready, left} ->
      case prepare_activation(wrk, descriptor) do
        {next, []} -> {:cont, {next, ready, left}}
        {next, [r]} when left == 1 -> {:halt, {next, [r | ready], 0}}
        {next, [r]} -> {:cont, {next, [r | ready], left - 1}}
      end
    end)
    |> then(fn {wrk, ready, _} -> {wrk, Enum.reverse(ready)} end)
  end

  @doc false
  def prepare_activation(workflow, descriptor),
    do: prepare_descriptor(descriptor, {workflow, []}, :arrival)

  defp prepare_descriptor(descriptor, {wrk, runnables}, mode \\ :snapshot) do
    # Earlier skip/defer reducers can consume other activations from this snapshot.
    pending? =
      wrk.graph.edges
      |> Map.get({descriptor.fact_hash, descriptor.node_hash}, %{})
      |> Map.has_key?(descriptor.activation_kind)

    if pending? do
      node = Map.fetch!(wrk.graph.vertices, descriptor.node_hash)
      fact = Map.fetch!(wrk.graph.vertices, descriptor.fact_hash)

      prepared =
        if mode == :arrival and is_struct(node, Runic.Workflow.Join) do
          Runic.Workflow.Join.prepare_arrival(node, wrk, fact)
        else
          Invokable.prepare(node, wrk, fact)
        end

      case prepared do
        {:ok, runnable} -> {wrk, [runnable | runnables]}
        {:skip, reducer_fn} -> {reducer_fn.(wrk), runnables}
        {:defer, reducer_fn} -> {reducer_fn.(wrk), runnables}
      end
    else
      {wrk, runnables}
    end
  end

  @doc """
  Applies a completed runnable back to the workflow.

  Called by schedulers after receiving execution results.

  Events from the runnable are folded via `apply_event/2`, hook apply_fns
  are run, and downstream nodes are activated.

  ## Parameters

  - `workflow` - The current workflow state
  - `runnable` - A runnable with status `:completed`, `:failed`, `:skipped`, or `:pending`

  ## Returns

  Updated workflow with the runnable's effects applied.

  ## Example

      executed = Invokable.execute(runnable.node, runnable)
      workflow = Workflow.apply_runnable(workflow, executed)
  """
  @spec apply_runnable(t(), Runnable.t()) :: t()

  def apply_runnable(%__MODULE__{} = workflow, %Runnable{} = runnable) do
    do_apply_runnable(workflow, validate_runnable(runnable))
  end

  @doc false
  def validate_runnable(runnable), do: Runic.Workflow.Call.validate_preparation(runnable)

  @doc false
  def validate_runnable_result(runnable, events) do
    checked = validate_runnable(runnable)

    if checked.status != runnable.status do
      lifecycle = %RunnableFailed{
        runnable_id: checked.id,
        activation_id: Runnable.activation_id(checked),
        attempt_id: checked.attempt_id,
        node_hash: checked.node.hash,
        order_key: Runnable.order_key(checked),
        error: checked.error,
        failed_at: System.monotonic_time(:millisecond),
        attempts: (checked.attempt_number || 0) + 1,
        failure_action: :halt
      }

      {checked, Enum.reject(events, &is_struct(&1, RunnableCompleted)) ++ [lifecycle]}
    else
      {checked, events}
    end
  end

  defp do_apply_runnable(
         %__MODULE__{} = workflow,
         %Runnable{status: :completed, events: events} = runnable
       )
       when is_list(events) and events != [] do
    # 1. Fold core events
    wf = Enum.reduce(events, workflow, fn event, wf -> apply_event(wf, event) end)

    # 2. Run hook apply_fns if present (collected during execute, not serializable)
    {wf, dynamic_build_events} =
      case runnable.hook_apply_fns || [] do
        [] ->
          {wf, []}

        hook_apply_fns ->
          build_event_count = length(wf.build_log)
          wf = apply_hook_fns(wf, hook_apply_fns)
          {wf, wf |> build_log() |> Enum.drop(build_event_count)}
      end

    # 3. Coordination finalization (Join completion check, etc.)
    #    Returns {wf, derived_events} — derived events are already folded into wf
    {wf, derived_events} = maybe_finalize_coordination(wf, runnable)

    # 4. Emit downstream activations (skipped when coordination produced derived events,
    #    since coordination already handled downstream activation)
    #    Returns {wf, activation_events} so activation edges are captured in the event stream
    {wf, activation_events} =
      if derived_events == [] do
        emit_downstream_activations(wf, runnable)
      else
        {wf, []}
      end

    # 5. Buffer all events as uncommitted (only when emit_events is enabled)
    if wf.emit_events do
      all_new =
        Enum.reverse(activation_events) ++
          Enum.reverse(derived_events) ++
          Enum.reverse(dynamic_build_events) ++ Enum.reverse(events)

      %{wf | uncommitted_events: all_new ++ wf.uncommitted_events}
    else
      wf
    end
  end

  # Skipped runnable: fold events (marks activation as consumed),
  # then suppress downstream work for the same input.
  defp do_apply_runnable(
         %__MODULE__{} = workflow,
         %Runnable{status: :skipped, events: events, node: node, input_fact: fact} = runnable
       )
       when is_list(events) and events != [] do
    wf = Enum.reduce(events, workflow, fn event, wf -> apply_event(wf, event) end)

    wf =
      if wf.emit_events do
        %{wf | uncommitted_events: Enum.reverse(events) ++ wf.uncommitted_events}
      else
        wf
      end

    wf |> suppress_downstream_for_input(node, fact) |> Runic.Workflow.Batch.terminal(runnable)
  end

  defp do_apply_runnable(%__MODULE__{} = workflow, %Runnable{status: :failed} = runnable) do
    workflow |> handle_failed_runnable(runnable) |> Runic.Workflow.Batch.terminal(runnable)
  end

  defp do_apply_runnable(%__MODULE__{} = workflow, %Runnable{status: :pending}) do
    workflow
  end

  @doc """
  Enables event emission on the workflow.

  When `emit_events` is `true`, `apply_runnable/2` buffers events into
  `uncommitted_events` for consumption by durable execution stores.
  """
  @spec enable_event_emission(t()) :: t()
  def enable_event_emission(%__MODULE__{} = wf), do: %{wf | emit_events: true}

  @doc """
  Disables event emission on the workflow.

  When `emit_events` is `false` (the default), `apply_runnable/2` skips
  the `uncommitted_events` buffer entirely, avoiding allocation overhead
  for in-memory scripting use cases.
  """
  @spec disable_event_emission(t()) :: t()
  def disable_event_emission(%__MODULE__{} = wf), do: %{wf | emit_events: false}

  # Emit downstream activations: dispatches to Activator protocol if implemented,
  # otherwise uses the default activation logic (find :flow successors, draw activation edges).
  # Returns {wf, activation_events} so all graph mutations are captured in the event stream.
  defp emit_downstream_activations(%__MODULE__{} = wf, %Runnable{node: node} = runnable) do
    if Runic.Workflow.Activator.impl_for(node) do
      Runic.Workflow.Activator.activate_downstream(node, wf, runnable)
    else
      default_emit_downstream(wf, runnable)
    end
  end

  # Default: single Fact result — activate :flow successors via RunnableActivated events
  defp default_emit_downstream(%__MODULE__{} = wf, %Runnable{result: result, node: node})
       when is_struct(result, Fact) do
    next = next_steps(wf, node)

    activation_events =
      Enum.map(next, fn step ->
        %RunnableActivated{
          fact_hash: result.hash,
          node_hash: step.hash,
          activation_kind: Private.connection_for_activatable(step)
        }
      end)

    wf = Enum.reduce(activation_events, wf, fn event, w -> apply_event(w, event) end)
    {wf, activation_events}
  end

  defp default_emit_downstream(%__MODULE__{} = wf, _runnable), do: {wf, []}

  # Coordination finalization: dispatches to Coordinator protocol if implemented,
  # otherwise returns {wf, []} (no coordination needed).
  defp maybe_finalize_coordination(%__MODULE__{} = wf, %Runnable{node: node} = runnable) do
    if Runic.Workflow.Coordinator.impl_for(node) do
      Runic.Workflow.Coordinator.finalize(node, wf, runnable)
    else
      {wf, []}
    end
  end

  defp handle_failed_runnable(%__MODULE__{} = workflow, %Runnable{
         node: node,
         input_fact: fact,
         error: error
       }) do
    Logger.warning("Runnable failed for node #{inspect(node)} with error: #{inspect(error)}")

    activation_consumed = %ActivationConsumed{
      fact_hash: fact.hash,
      node_hash: node.hash,
      from_label: Private.connection_for_activatable(node)
    }

    workflow = apply_event(workflow, activation_consumed)

    workflow =
      if workflow.emit_events do
        %{workflow | uncommitted_events: [activation_consumed | workflow.uncommitted_events]}
      else
        workflow
      end

    suppress_downstream_for_input(workflow, node, fact)
  end

  @doc """
  Marks all nodes transitively downstream of `failed_node` as unreachable.

  Walks the structural `:flow` edges from `failed_node` to find all transitive
  dependents, then relabels any pending `:runnable` or `:joined` edges pointing
  to those nodes as `:upstream_failed`. This prevents the workflow from getting
  stuck waiting for work that can never complete due to a missing upstream fact.

  When event emission is enabled, each changed edge emits an
  `ActivationSuppressed` event for replay.
  """
  @spec skip_downstream_subgraph(t(), struct()) :: t()
  def skip_downstream_subgraph(%__MODULE__{graph: graph} = workflow, failed_node) do
    do_skip_downstream_subgraph(workflow, graph, failed_node, fn _edge -> true end)
  end

  defp suppress_downstream_for_input(
         %__MODULE__{graph: graph} = workflow,
         failed_node,
         failed_fact
       )
       when is_struct(failed_fact, Fact) or is_struct(failed_fact, FactRef) do
    predicate =
      case Runic.Workflow.Batch.item_scope(workflow, failed_node, failed_fact) do
        nil ->
          child_or_root_suppression_predicate(workflow, failed_node, failed_fact)

        item ->
          fn edge -> Runic.Workflow.Batch.descendant?(workflow, edge.v1, item) end
      end

    do_skip_downstream_subgraph(workflow, graph, failed_node, predicate)
  end

  defp child_or_root_suppression_predicate(workflow, failed_node, failed_fact) do
    failed_root = local_root_ancestor_hash(workflow, failed_fact)

    case child_request_boundary(workflow, failed_node) do
      nil when is_struct(failed_node, Runic.Workflow.Call) ->
        fn edge ->
          same_local_root?(workflow, edge.v1, failed_root) and
            not descends_from_call_request?(workflow, edge.v1, failed_node.hash)
        end

      nil ->
        &same_local_root?(workflow, &1.v1, failed_root)

      {request_hash, call_hash} ->
        fn edge ->
          descends_from?(workflow, edge.v1, request_hash) or
            (same_local_root?(workflow, edge.v1, failed_root) and
               not descends_from_call_request?(workflow, edge.v1, call_hash))
        end
    end
  end

  defp child_request_boundary(workflow, node) do
    workflow.graph
    |> Multigraph.in_edges(node, by: :compiled_for)
    |> Enum.find_value(fn
      %{
        v1: %Runic.Workflow.ChildInvocation.Occurrence{request_fact_hash: hash},
        properties: %{kind: :child_scope}
      } ->
        case Map.get(workflow.graph.vertices, hash) do
          %{ancestry: {call_hash, _}} -> {hash, call_hash}
          _ -> nil
        end

      _ ->
        nil
    end)
  end

  defp descends_from?(workflow, fact, hash),
    do: lineage_reachability(workflow, fact, {:fact, hash}) |> elem(0)

  defp descends_from_call_request?(workflow, fact, hash),
    do: lineage_reachability(workflow, fact, {:call_request, hash}) |> elem(0)

  # One visited set covers every branch of a query. Diagnostics return its size
  # so the convergence bound can be tested without a wall-clock threshold.
  @doc false
  def lineage_reachability(workflow, fact, target),
    do: walk_lineage(workflow, [fact], target, :sets.new(version: 2))

  defp walk_lineage(_workflow, [], _target, seen), do: {false, :sets.size(seen)}

  defp walk_lineage(workflow, [%{hash: hash} = fact | rest], target, seen) do
    if :sets.is_element(hash, seen) do
      walk_lineage(workflow, rest, target, seen)
    else
      seen = :sets.add_element(hash, seen)

      case lineage_step(workflow, fact, target) do
        :match -> {true, :sets.size(seen)}
        inputs -> walk_lineage(workflow, inputs ++ rest, target, seen)
      end
    end
  end

  defp walk_lineage(workflow, [_ | rest], target, seen),
    do: walk_lineage(workflow, rest, target, seen)

  defp lineage_step(_workflow, %{hash: hash}, {:fact, hash}), do: :match

  defp lineage_step(_workflow, %{ancestry: {call_hash, _}}, {:call_request, call_hash}),
    do: :match

  defp lineage_step(workflow, %{ancestry: {producer, parent}} = fact, target) do
    case Map.get(workflow.graph.vertices, producer) do
      %Join{} ->
        case join_contributions(workflow, fact) do
          {:known, inputs} -> inputs
          :unknown -> unknown_lineage(workflow, fact, target)
        end

      _ ->
        case Map.get(workflow.graph.vertices, parent) do
          nil -> []
          input -> [input]
        end
    end
  end

  defp lineage_step(_, _, _), do: []

  defp unknown_lineage(workflow, fact, {:fact, request_hash}) do
    case Map.get(workflow.graph.vertices, request_hash) do
      nil ->
        []

      request ->
        if same_local_root?(workflow, fact, local_root_ancestor_hash(workflow, request)),
          do: :match,
          else: []
    end
  end

  defp unknown_lineage(_, _, _), do: []

  @doc false
  def join_contributions(workflow, result) do
    edges = Multigraph.in_edges(workflow.graph, result, by: :produced)

    case Enum.find(edges, &is_struct(&1.v1, Join)) do
      %{properties: %{join_contribution_fact_hashes: ids}} when is_list(ids) and ids != [] ->
        inputs = Enum.map(ids, &Map.get(workflow.graph.vertices, &1))

        if Enum.all?(inputs, &(is_struct(&1, Fact) or is_struct(&1, FactRef))),
          do: {:known, inputs},
          else: :unknown

      _ ->
        :unknown
    end
  end

  # The facts a join has received and not yet consumed, read from the `:joined`
  # edge partition so that the join's other edges are not visited.
  @doc false
  def joined_edges(%__MODULE__{graph: graph} = workflow, join, fact) do
    graph
    |> Multigraph.in_edges(join, by: :joined)
    |> Enum.filter(join_input_filter(workflow, join, fact))
  end

  @doc false
  def joined_count(%__MODULE__{graph: graph}, join) do
    graph.edge_index
    |> Map.get(:joined, %{})
    |> Map.get(Components.vertex_id_of(join), MapSet.new())
    |> MapSet.size()
  end

  @doc false
  # Parallel branches inside a map consume the same emitted item. Arrivals
  # from another item may be interleaved, even in a single reaction.
  def join_input_filter(_, %Join{same_input: true}, %Fact{ancestry: {_, item}}) do
    &match?(%{v1: %Fact{ancestry: {_, ^item}}}, &1)
  end

  # Outside a flat map, only Call-containing joins acquire the input-root
  # contract. Other native joins retain producer-only selection.
  def join_input_filter(workflow, join, fact) do
    if calls?(workflow) and
         call_flow_ancestor?(workflow.graph, [join], :sets.new(version: 2)) do
      root = local_root_ancestor_hash(workflow, fact)
      &same_local_root?(workflow, &1.v1, root)
    else
      fn _ -> true end
    end
  end

  # Connecting a Call draws one `:call_site` edge, so a graph without that edge
  # partition has no Call and no join in it needs the ancestor walk.
  @doc false
  def mark_call_site(%__MODULE__{} = workflow, %Runic.Workflow.Call{output: output} = call),
    do: draw_connection(workflow, call, output, :call_site)

  # A snapshot from before the `:call_site` edge holds Calls without one.
  @doc false
  def mark_call_sites(%__MODULE__{graph: graph} = workflow) do
    for %Runic.Workflow.Call{output: output} = call <- Multigraph.vertices(graph),
        Multigraph.has_vertex?(graph, output),
        reduce: Map.put(workflow, :call_sites_indexed?, true) do
      marked -> mark_call_site(marked, call)
    end
  end

  defp calls?(%{call_sites_indexed?: true, graph: %Multigraph{edge_index: index}}) do
    case index do
      %{call_site: sites} -> map_size(sites) > 0
      _ -> false
    end
  end

  # A raw workflow can bypass Runner.decode_snapshot/1. Without the index
  # marker, use the original ancestor check even for newly composed joins.
  defp calls?(_legacy), do: true

  defp call_flow_ancestor?(graph, nodes, seen), do: call_flow_ancestor?(graph, nodes, seen, :any)
  defp call_flow_ancestor?(_graph, [], _seen, _call_hash), do: false

  defp call_flow_ancestor?(_graph, [%Runic.Workflow.Call{hash: hash} | _], _seen, wanted)
       when wanted == :any or hash == wanted, do: true

  defp call_flow_ancestor?(graph, [node | rest], seen, wanted) do
    id = Components.vertex_id_of(node)

    if :sets.is_element(id, seen) do
      call_flow_ancestor?(graph, rest, seen, wanted)
    else
      parents = Enum.map(Multigraph.in_edges(graph, node, by: :flow), & &1.v1)
      call_flow_ancestor?(graph, parents ++ rest, :sets.add_element(id, seen), wanted)
    end
  end

  defp do_skip_downstream_subgraph(workflow, graph, failed_node, suppress_edge?) do
    downstream_nodes = reachable_via_flow(graph, failed_node) -- [failed_node]

    Enum.reduce(downstream_nodes, workflow, fn node, wf ->
      [:runnable, :joined]
      |> Enum.flat_map(&Multigraph.in_edges(wf.graph, node, by: &1))
      |> Enum.filter(suppress_edge?)
      |> Enum.reduce(wf, fn edge, wrk ->
        event = %ActivationSuppressed{
          fact_hash: edge.v1.hash,
          node_hash: edge.v2.hash,
          from_label: edge.label
        }

        wrk = apply_event(wrk, event)

        if wrk.emit_events do
          %{wrk | uncommitted_events: [event | wrk.uncommitted_events]}
        else
          wrk
        end
      end)
    end)
  end

  defp same_local_root?(workflow, fact, failed_root_hash)
       when not is_nil(failed_root_hash) and
              (is_struct(fact, Fact) or is_struct(fact, FactRef)) do
    local_root_ancestor_hash(workflow, fact) == failed_root_hash
  end

  defp same_local_root?(_workflow, _fact, _failed_root_hash), do: false

  # A fact passed from another workflow can retain ancestry outside this graph.
  # Use its own hash as the local input boundary, so separate handoff facts do
  # not share a suppression scope merely because they have an external parent.
  defp local_root_ancestor_hash(workflow, fact),
    do: local_root_ancestor_hash(workflow, fact, :sets.new(version: 2))

  defp local_root_ancestor_hash(_workflow, %{ancestry: nil, hash: hash}, _seen), do: hash

  defp local_root_ancestor_hash(
         %__MODULE__{graph: graph} = workflow,
         %{ancestry: {_, parent}, hash: hash},
         seen
       ) do
    if :sets.is_element(hash, seen) do
      nil
    else
      case Map.get(graph.vertices, parent) do
        fact when is_struct(fact, Fact) or is_struct(fact, FactRef) ->
          local_root_ancestor_hash(workflow, fact, :sets.add_element(hash, seen))

        nil ->
          hash
      end
    end
  end

  defp reachable_via_flow(graph, start_node) do
    do_reachable_via_flow(graph, [start_node], :sets.new(version: 2), [])
  end

  defp do_reachable_via_flow(_graph, [], _visited, acc), do: acc

  defp do_reachable_via_flow(graph, [node | rest], visited, acc) do
    node_id = graph.vertex_identifier.(node)

    if :sets.is_element(node_id, visited) do
      do_reachable_via_flow(graph, rest, visited, acc)
    else
      visited = :sets.add_element(node_id, visited)
      children = for e <- Multigraph.out_edges(graph, node, by: :flow), do: e.v2
      do_reachable_via_flow(graph, children ++ rest, visited, [node | acc])
    end
  end

  # =============================================================================
  # Serialization API
  # =============================================================================

  @doc """
  Serializes the workflow to Mermaid flowchart format.

  Returns a string that can be rendered by Mermaid.js.

  ## Options

  - `:direction` - Flow direction: `:TB` (default), `:LR`, `:BT`, `:RL`
  - `:include_memory` - Include causal reaction edges (default: `false`)
  - `:title` - Optional title comment

  ## Examples

      iex> workflow |> Workflow.to_mermaid()
      "flowchart TB\\n    ..."

      iex> workflow |> Workflow.to_mermaid(direction: :LR, include_memory: true)
      "flowchart LR\\n    ..."
  """
  @spec to_mermaid(t(), Keyword.t()) :: String.t()
  def to_mermaid(%__MODULE__{} = workflow, opts \\ []) do
    Runic.Workflow.Serializers.Mermaid.serialize(workflow, opts)
  end

  @doc """
  Serializes causal reactions as a Mermaid sequence diagram.

  Shows how facts flow through steps and produce new facts over time.
  Best used after workflow execution to visualize the causal chain.

  ## Example

      iex> workflow |> Workflow.plan_eagerly(input) |> Workflow.react() |> Workflow.to_mermaid_sequence()
      "sequenceDiagram\\n    ..."
  """
  @spec to_mermaid_sequence(t(), Keyword.t()) :: String.t()
  def to_mermaid_sequence(%__MODULE__{} = workflow, opts \\ []) do
    Runic.Workflow.Serializers.Mermaid.serialize_causal(workflow, opts)
  end

  @doc """
  Serializes the workflow to DOT (Graphviz) format.

  Returns a string that can be rendered with Graphviz tools.

  ## Example

      iex> dot = Workflow.to_dot(workflow)
      iex> File.write!("workflow.dot", dot)
  """
  @spec to_dot(t(), Keyword.t()) :: String.t()
  def to_dot(%__MODULE__{} = workflow, opts \\ []) do
    Runic.Workflow.Serializers.DOT.serialize(workflow, opts)
  end

  @doc """
  Serializes the workflow to Cytoscape.js element JSON format.

  Returns a list of node and edge elements compatible with Cytoscape.js
  and Kino.Cytoscape in Livebook.

  ## Example

      iex> elements = Workflow.to_cytoscape(workflow)
      iex> Kino.Cytoscape.new(elements)
  """
  @spec to_cytoscape(t(), Keyword.t()) :: list(map())
  def to_cytoscape(%__MODULE__{} = workflow, opts \\ []) do
    Runic.Workflow.Serializers.Cytoscape.serialize(workflow, opts)
  end

  @doc """
  Serializes the workflow to an edgelist format.

  Returns a list of `{from, to, label}` tuples by default.

  ## Options

  - `:format` - `:tuples` (default) or `:string`
  - `:include_memory` - Include causal edges (default: `false`)

  ## Examples

      iex> Workflow.to_edgelist(workflow)
      [{:root, :step1, :flow}, {:step1, :step2, :flow}]

      iex> Workflow.to_edgelist(workflow, format: :string)
      "root -> step1 [flow]\\nstep1 -> step2 [flow]"
  """
  @spec to_edgelist(t(), Keyword.t()) :: list(tuple()) | String.t()
  def to_edgelist(%__MODULE__{} = workflow, opts \\ []) do
    Runic.Workflow.Serializers.Edgelist.serialize(workflow, opts)
  end

  # =============================================================================
  # Meta Expression Support
  # =============================================================================

  @doc """
  Prepares meta context for a node by traversing its `:meta_ref` edges.

  Each `:meta_ref` edge has a `getter_fn` in its properties that extracts
  the needed value from the workflow. This function executes all getter functions
  and builds a map of context_key => value pairs.

  ## Example

      # For a Condition with state_of(:cart_accumulator) in its where clause
      meta_context = prepare_meta_context(workflow, condition)
      # => %{cart_accumulator_state: %{total: 150, items: [...]}}
  """
  @spec prepare_meta_context(t(), struct()) :: map()
  def prepare_meta_context(workflow, node), do: Private.prepare_meta_context(workflow, node)

  @doc """
  Returns the list of components that a node depends on via `:meta_ref` edges.

  This is useful for understanding what state a rule or step will read during
  execution, and for validation/visualization.

  ## Example

      deps = meta_dependencies(workflow, my_rule_condition)
      # => [%Accumulator{name: :cart_state, ...}]
  """
  @spec meta_dependencies(t(), struct()) :: list(struct())
  def meta_dependencies(%__MODULE__{graph: graph} = _workflow, node) do
    node_vertex =
      case node do
        %{hash: hash} -> hash
        _ -> node
      end

    graph
    |> Multigraph.out_edges(node_vertex, by: :meta_ref)
    |> Enum.map(fn edge ->
      case edge.v2 do
        %{hash: hash} ->
          Map.get(graph.vertices, hash, edge.v2)

        hash when is_integer(hash) or is_struct(hash, Runic.Identity) ->
          Map.get(graph.vertices, hash)

        _ ->
          edge.v2
      end
    end)
    |> Enum.reject(&is_nil/1)
  end

  @doc """
  Returns the list of nodes that depend on a component via `:meta_ref` edges.

  This is the inverse of `meta_dependencies/2` - it shows what nodes will
  read this component's state.

  ## Example

      dependents = meta_dependents(workflow, cart_accumulator)
      # => [%Condition{...}, %Step{...}]
  """
  @spec meta_dependents(t(), struct()) :: list(struct())
  def meta_dependents(%__MODULE__{graph: graph} = _workflow, node) do
    node_vertex =
      case node do
        %{hash: hash} -> hash
        _ -> node
      end

    graph
    |> Multigraph.in_edges(node_vertex, by: :meta_ref)
    |> Enum.map(fn edge ->
      case edge.v1 do
        %{hash: hash} ->
          Map.get(graph.vertices, hash, edge.v1)

        hash when is_integer(hash) or is_struct(hash, Runic.Identity) ->
          Map.get(graph.vertices, hash)

        _ ->
          edge.v1
      end
    end)
    |> Enum.reject(&is_nil/1)
  end

  @doc """
  Builds a getter function for a meta reference based on its kind.

  The getter function has signature `(workflow, target) -> value` and is
  stored in the `:meta_ref` edge properties for use during the prepare phase.

  ## Supported Kinds

  - `:state_of` - Returns the last known state of an Accumulator/StateMachine
  - `:step_ran?` - Returns boolean indicating if step has run
  - `:fact_count` - Returns count of facts produced by a component
  - `:latest_value` - Returns the most recent value produced
  - `:latest_fact` - Returns the most recent fact produced
  - `:all_values` - Returns all values produced as a list
  - `:all_facts` - Returns all facts produced as a list
  """
  @spec build_getter_fn(map()) :: (t(), term() -> term())
  def build_getter_fn(meta_ref), do: Private.build_getter_fn(meta_ref)

  @doc """
  Creates a `:meta_ref` edge from a node to its meta expression target.

  This is called during `Component.connect/3` when a node has meta references.
  The edge stores the getter function and context key for use during prepare.

  ## Example

      workflow = draw_meta_ref_edge(
        workflow,
        condition.hash,
        accumulator.hash,
        %{kind: :state_of, field_path: [:total], context_key: :cart_total}
      )
  """
  @spec draw_meta_ref_edge(t(), term(), term(), map()) :: t()
  def draw_meta_ref_edge(workflow, from, to, meta_ref),
    do: Private.draw_meta_ref_edge(workflow, from, to, meta_ref)

  @doc false
  def latest_state_fact(workflow, accumulator),
    do: Private.latest_state_fact(workflow, accumulator)
end
