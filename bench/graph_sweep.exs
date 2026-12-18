Code.require_file("graph_cases.exs", __DIR__)

defmodule Runic.Bench.GraphSweep do
  @moduledoc "Single-workflow latency probe. Run in a quiet VM. Store replay is supplied by the consumer."
  alias Runic.{Runner, Workflow}
  alias Runic.Bench.GraphCases
  alias Runic.Runner.Scheduler
  @runner __MODULE__.RunnerHost

  defp opts(:inline), do: [executor: :inline]
  defp opts(:one), do: [max_concurrency: 1]
  defp opts(:slots), do: [max_concurrency: 4, prepare_slots: true]
  defp opts(:tasks), do: [max_concurrency: 4]
  defp opts(:stable), do: [max_concurrency: 4, runnable_order: :stable]
  defp opts(:chain), do: [scheduler: Scheduler.ChainBatching, max_concurrency: 4]

  defp opts(:flow),
    do: [scheduler: Scheduler.FlowBatch, max_concurrency: 4, scheduler_opts: [flow_stages: 4]]

  defp opts(:adaptive),
    do: [scheduler: Scheduler.Adaptive, max_concurrency: 4, scheduler_opts: [flow_stages: 4]]

  defp clock, do: System.monotonic_time(:microsecond)
  defp reductions(pid), do: elem(Process.info(pid, :reductions), 1)

  defp memory(pid) do
    :erlang.garbage_collect(pid)
    [memory: mem, binary: bins] = Process.info(pid, [:memory, :binary])
    %{heap: mem, binaries: Enum.sum_by(Enum.uniq_by(bins, &elem(&1, 0)), &elem(&1, 1))}
  end

  defp execute(w, inputs, mode, _, _) when mode in [:core, :observed] do
    :erlang.garbage_collect()
    r = reductions(self())
    t = clock()

    done =
      Enum.reduce(inputs, w, fn input, g ->
        if mode == :core,
          do: Workflow.react_until_satisfied(g, input),
          else: elem(Workflow.execute(g, input), 0)
      end)

    stats = %{start_us: 0, run_us: clock() - t, reductions: reductions(self()) - r}
    {done, Map.merge(stats, memory(self()))}
  end

  defp execute(w, inputs, mode, checkpoint, id) do
    caller = self()

    hook = fn state ->
      send(caller, {:idle, state.id, state.persistence, state.admission_causes})
    end

    options = [checkpoint_strategy: checkpoint, hooks: [on_idle: hook]] ++ opts(mode)
    {start_us, {:ok, pid}} = :timer.tc(fn -> Runner.start_workflow(@runner, id, w, options) end)
    r = reductions(pid)
    t = clock()

    for input <- inputs do
      :ok = Runner.run(@runner, id, input)

      receive do
        {:idle, ^id, :saved, []} -> :ok
        {:idle, ^id, persistence, causes} -> raise inspect({persistence, causes}, limit: 8)
      after
        90_000 -> raise "workflow did not become idle"
      end
    end

    stats = %{start_us: start_us, run_us: clock() - t, reductions: reductions(pid) - r}
    sizes = memory(pid)
    {:ok, done} = Runner.get_workflow(@runner, id)
    :ok = Runner.stop(@runner, id, persist: false)
    {done, Map.merge(stats, sizes)}
  end

  defp sample({spec, mode, checkpoint}, replay) do
    id = System.unique_integer([:positive])
    {build_us, {w, inputs}} = :timer.tc(fn -> GraphCases.build(spec) end)
    before = elem(:erlang.statistics(:exact_reductions), 0)
    {done, stats} = execute(w, inputs, mode, checkpoint, id)
    total = elem(:erlang.statistics(:exact_reductions), 0) - before
    stats = Map.put(stats, :vm_reductions, total)
    result = GraphCases.check(done, spec)

    replay_stats =
      if replay do
        {us, {:ok, restored, head}} = :timer.tc(fn -> replay.(Runner.get_store(@runner), id) end)
        ^result = GraphCases.check(restored, spec)
        %{replay_us: us, events: head}
      else
        %{}
      end

    stats
    |> Map.merge(replay_stats)
    |> Map.merge(%{
      build_us: build_us,
      vertices: map_size(done.graph.vertices),
      digest: Base.encode16(:crypto.hash(:sha256, :erlang.term_to_binary(result)))
    })
  end

  def run(store, runner_opts, cases, repeats, replay \\ nil) do
    {:ok, runner} = Runner.start_link([name: @runner] ++ runner_opts)

    try do
      for pass <- 0..repeats,
          {spec, mode, checkpoint} = config <-
            if(rem(pass, 2) == 0, do: cases, else: Enum.reverse(cases)) do
        row = Task.async(fn -> sample(config, replay) end) |> Task.await(:infinity)

        IO.puts(
          JSON.encode!(
            Map.merge(row, %{
              spec: Tuple.to_list(spec),
              mode: mode,
              store: if(mode in [:core, :observed], do: :none, else: store),
              checkpoint: inspect(checkpoint),
              consolidated: Protocol.consolidated?(Runic.Workflow.Invokable),
              pass: pass
            })
          )
        )
      end

      :ok
    after
      Supervisor.stop(runner)
    end
  end
end
