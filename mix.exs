defmodule Runic.MixProject do
  use Mix.Project

  @repo_url "https://github.com/zblanco/runic"
  @version "0.1.0-alpha.15"

  def project do
    [
      app: :runic,
      version: @version,
      elixir: "~> 1.18",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      aliases: aliases(),
      description: "Powerful workflow graph composition and runtime for Elixir",
      name: "Runic",
      package: package(),
      docs: docs()
    ]
  end

  defp docs do
    [
      logo: "logo.png",
      source_url: @repo_url,
      before_closing_body_tag: &before_closing_body_tag/1,
      extras: [
        "README.md",
        "guides/cheatsheet.md",
        "guides/usage-rules.md",
        "guides/protocols.md",
        "guides/custom-components.md",
        "guides/composite-ports-and-child-calls.md",
        "guides/execution-observation.md",
        "guides/batches.md",
        "guides/scheduling.md",
        "guides/durable-execution.md",
        "guides/execution-strategies.md",
        "guides/state-based-components.md"
      ],
      groups_for_extras: [
        Guides: ~r/guides\/.*/
      ],
      groups_for_modules: [
        Core: [Runic, Runic.Workflow, Runic.Workflow.Connection],
        Components: [
          Runic.Workflow.Step,
          Runic.Workflow.Rule,
          Runic.Workflow.Condition,
          Runic.Workflow.StateMachine,
          Runic.Workflow.FSM,
          Runic.Workflow.Aggregate,
          Runic.Workflow.Saga,
          Runic.Workflow.ProcessManager,
          Runic.Workflow.Accumulator,
          Runic.Workflow.Map,
          Runic.Workflow.Batch,
          Runic.Workflow.Batch.Input,
          Runic.Workflow.Batch.Outcome,
          Runic.Workflow.Batch.Result,
          Runic.Workflow.Reduce,
          Runic.Workflow.Join,
          Runic.Workflow.Call,
          Runic.Workflow.ChildInvocation
        ],
        "Scheduling & Execution": [
          Runic.Workflow.SingleOutput,
          Runic.Workflow.SingleOutput.Context,
          Runic.Workflow.SingleOutput.Result,
          Runic.Workflow.SchedulerPolicy,
          Runic.Workflow.PolicyDriver,
          Runic.Workflow.Execution,
          Runic.Workflow.Execution.Outcome,
          Runic.Workflow.RunnableDispatched,
          Runic.Workflow.RunnableCompleted,
          Runic.Workflow.RunnableFailed,
          Runic.Workflow.ExecutionUncertain
        ],
        Runner: [
          Runic.Runner,
          Runic.Runner.Worker,
          Runic.Runner.Executor,
          Runic.Runner.Executor.Task,
          Runic.Runner.Executor.GenStage,
          Runic.Runner.Scheduler,
          Runic.Runner.Scheduler.Default,
          Runic.Runner.Scheduler.ChainBatching,
          Runic.Runner.Scheduler.FlowBatch,
          Runic.Runner.Scheduler.ContractTest,
          Runic.Runner.Promise,
          Runic.Runner.PromiseBuilder,
          Runic.Runner.Store,
          Runic.Runner.Store.ETS,
          Runic.Runner.Store.Mnesia,
          Runic.Runner.Telemetry
        ],
        Protocols: [
          Runic.Workflow.Invokable,
          Runic.Component,
          Runic.Transmutable
        ],
        Internal: [
          Runic.Workflow.Fact,
          Runic.Workflow.Definition,
          Runic.Workflow.FanOut,
          Runic.Workflow.FanIn,
          Runic.Workflow.Runnable,
          Runic.Workflow.Components,
          Runic.Closure,
          Runic.ClosureMetadata
        ]
      ]
    ]
  end

  defp before_closing_body_tag(:html) do
    """
    <script type="module">
      import mermaid from "https://cdn.jsdelivr.net/npm/mermaid@11.13.0/dist/mermaid.esm.min.mjs";

      window.addEventListener("exdoc:loaded", () => {
        mermaid.initialize({
          startOnLoad: false,
          theme: document.body.className.includes("dark") ? "dark" : "default"
        });

        let id = 0;

        for (const codeEl of document.querySelectorAll("pre code.mermaid")) {
          const preEl = codeEl.parentElement;
          const graphDefinition = codeEl.textContent;
          const graphEl = document.createElement("div");
          const graphId = "mermaid-graph-" + id++;

          mermaid.render(graphId, graphDefinition).then(({svg, bindFunctions}) => {
            graphEl.innerHTML = svg;
            bindFunctions?.(graphEl);
            preEl.insertAdjacentElement("afterend", graphEl);
            preEl.remove();
          });
        }
      });
    </script>
    """
  end

  defp before_closing_body_tag(:epub), do: ""

  # Run "mix help compile.app" to learn about applications.
  def application do
    [
      extra_applications: [:logger, :mnesia, :crypto]
    ]
  end

  # Run "mix help deps" to learn about dependencies.
  defp deps do
    [
      {:telemetry, "~> 1.0"},
      {:multigraph, "~> 0.16.1-mg.5"},
      {:ex_doc, "~> 0.34", only: :dev, runtime: false, warn_if_outdated: true},
      {:tidewave, "~> 0.4", only: :dev},
      {:bandit, "~> 1.0", only: :dev},
      {:benchee, "~> 1.3", only: :dev},
      {:gen_stage, "~> 1.2"},
      {:flow, "~> 1.2"}
    ]
  end

  defp elixirc_paths(:test),
    do: ["lib", "test/support", "examples/single_output", "examples/batch"]

  defp elixirc_paths(_), do: ["lib"]

  defp aliases do
    [
      tidewave:
        "run --no-halt -e 'Agent.start(fn -> Bandit.start_link(plug: Tidewave, port: 4000) end)'"
    ]
  end

  defp package do
    [
      files: ~w(lib .formatter.exs mix.exs README.md LICENSE CHANGELOG.md
                test/support/durable_store_contract.ex test/support/group_commit_contract.ex),
      maintainers: ["Zack White"],
      licenses: ["Apache-2.0"],
      links: %{"Github" => @repo_url}
    ]
  end
end
