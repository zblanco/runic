# Run in a fresh VM. The separate instrumentation pass uses a VM-wide call counter.
# ERL_FLAGS="+S 4:4" mix run bench/ordered_slots.exs
defmodule OrderedSlotsBench do
  require Runic
  alias Runic.{Runner, Workflow}

  def run do
    Logger.configure(level: :warning)

    IO.puts(
      "source,width,slots,mode,rep,us,vm_reds,worker_reds,dispatch_high_bytes,idle_gc_bytes,constructed"
    )

    for width <- [32, 96], source <- [:fresh, :lazy], slots <- [1, 4, 8] do
      steps =
        for i <- 1..width do
          name = "branch-#{i}"
          Runic.step(fn x -> x + ^i end, name: ^name)
        end

      workflow =
        Workflow.add(Runic.workflow(steps: steps), Runic.step(fn xs -> xs end, name: :all),
          to: Enum.map(steps, & &1.name)
        )

      for rep <- 0..5, mode <- modes(rep) do
        metrics = measure(workflow, source, slots, mode, width, false)
        if rep > 0, do: print([source, width, slots, mode, rep] ++ metrics)
      end

      for mode <- modes(0) do
        metrics = measure(workflow, source, slots, mode, width, true)
        print([source, width, slots, mode, "probe"] ++ metrics)
      end
    end
  end

  defp print(row), do: IO.puts(Enum.join(row, ","))
  defp modes(rep) when rem(rep, 2) == 0, do: [:eager, :ordered]
  defp modes(_), do: [:ordered, :eager]

  defp measure(workflow, source, slots, mode, width, probe?) do
    {:ok, supervisor} = Runner.start_link(name: __MODULE__)
    parent = self()
    ref = make_ref()

    opts = [
      checkpoint_strategy: :manual,
      max_concurrency: slots,
      runnable_order: {:by_input, fn node, _ -> Map.get(node, :name) end},
      prepare_slots: mode == :ordered,
      hooks:
        [on_idle: fn _ -> send(parent, ref) end] ++
          if(probe?, do: [on_dispatch: &sample/2], else: [])
    ]

    if source == :lazy do
      {:ok, _} = Runner.start_workflow(__MODULE__, :join, workflow, dispatch_mode: :manual)
      :ok = Runner.run(__MODULE__, :join, 0)
      :ok = Runner.stop(__MODULE__, :join)
    end

    mfa = {Workflow.Runnable, :new, 3}
    if probe?, do: 1 = :erlang.trace_pattern(mfa, true, [:call_count])
    {before, _} = :erlang.statistics(:exact_reductions)

    {us, worker} =
      :timer.tc(fn ->
        {:ok, pid} =
          case source do
            :fresh ->
              {:ok, pid} = Runner.start_workflow(__MODULE__, :join, workflow, opts)
              :ok = Runner.run(__MODULE__, :join, 0)
              {:ok, pid}

            :lazy ->
              Runner.resume(__MODULE__, :join, [rehydration: :lazy] ++ opts)
          end

        receive do
          ^ref -> pid
        after
          30_000 -> raise "workflow failed to finish"
        end
      end)

    {after_run, _} = :erlang.statistics(:exact_reductions)
    {:reductions, reds} = Process.info(worker, :reductions)

    metrics =
      if probe? do
        {:call_count, count} = :erlang.trace_info(mfa, :call_count)
        :erlang.trace_pattern(mfa, false, [:call_count])
        :erlang.garbage_collect(worker)
        {:memory, memory} = Process.info(worker, :memory)

        [
          "",
          "",
          "",
          Process.info(worker, :dictionary) |> elem(1) |> Keyword.fetch!(:dispatch_high),
          memory,
          count
        ]
      else
        [us, after_run - before, reds, "", "", ""]
      end

    expected = Enum.to_list(1..width)
    {:ok, %{all: ^expected}} = Runner.get_results(__MODULE__, :join, components: [:all])
    Supervisor.stop(supervisor)
    metrics
  end

  defp sample(_, _) do
    {:memory, bytes} = Process.info(self(), :memory)
    # Only the Worker writes its own high-water mark.
    Process.put(:dispatch_high, max(bytes, Process.get(:dispatch_high, 0)))
  end
end

OrderedSlotsBench.run()
