defmodule Runic.Workflow.Map do
  @moduledoc """
  Map operations contain a FanOut operator and LambdaStep operations to produce facts split from the input and process each.

  ## Runtime Context

  Steps within a map pipeline support `context/1` expressions. Context values
  are resolved from the workflow's `run_context` using `_global` scope or
  the individual step's name.

      Runic.map(fn x -> x * context(:multiplier) end, name: :mult_map)
  """
  defstruct [
    :hash,
    :name,
    :pipeline,
    :components,
    :closure,
    :inputs,
    :outputs
  ]

  alias Runic.Workflow
  alias Runic.Workflow.{Components, FanOut, Join}

  @doc false
  def branches(name, key, parents, children) do
    fan = %FanOut{name: name, hash: Components.fact_hash({key, name})}
    steps = identify(parents, fan.hash)
    pipeline = Workflow.new(name: name) |> Workflow.add_step(fan)
    pipeline = Enum.reduce(steps, pipeline, &Workflow.add_step(&2, fan, &1))

    if children == [] do
      pipeline
    else
      # Join the actual producer IDs and keep arrivals scoped to one item.
      join = %{Join.new(Enum.map(steps, & &1.hash)) | same_input: true}
      pipeline = Enum.reduce(steps, pipeline, &Workflow.add_step(&2, &1, join))
      Enum.reduce(identify(children, join.hash), pipeline, &Workflow.add_step(&2, join, &1))
    end
  end

  defp identify(steps, parent) do
    Enum.with_index(steps, fn step, index ->
      hash = Components.fact_hash({parent, index, step.closure.hash})
      name = if step.name == "step_#{step.hash}", do: "step_#{hash}", else: step.name
      %{step | hash: hash, name: name}
    end)
  end
end
