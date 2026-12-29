defmodule Runic.TestSupport.GroupCommitContract do
  @moduledoc "Integration checks for single-owner group commit implementations."

  defmacro __using__(opts) do
    quote do
      use ExUnit.Case, async: false
      alias Runic.Runner.Store.{Append, GroupCommit}
      @owner unquote(opts[:owner])
      @store unquote(opts[:store])
      @moduletag :tmp_dir
      @zero %{generation: 0, cursor: 0}

      defp open(tmp, opts \\ []) do
        group = Keyword.merge([observer: self(), max_wait_ms: 5_000], opts)

        pid =
          start_supervised!({@owner, [path: Path.join(tmp, "db"), group_commit: group]},
            id: :owner
          )

        {:ok, store} = @store.init_store(database: pid)
        {pid, store}
      end

      # Wait on the actual acceptance boundary. A test process can inspect
      # the owner without sending a read that would itself force a flush.
      defp enqueue(pid, store, id, events, op, count) do
        task = Task.async(fn -> @store.append_once(id, events, op, store) end)
        wait_for(pid, count, 500)
        task
      end

      defp wait_for(_, _, 0), do: flunk("owner did not admit append")

      defp wait_for(pid, count, tries) do
        if length(:sys.get_state(pid).group.pending) != count do
          Process.sleep(1)
          wait_for(pid, count, tries - 1)
        end
      end

      defp event(value) do
        Runic.Workflow.Events.FactProduced.new(Runic.Workflow.Fact.new(value: value),
          producer_label: :input
        )
      end

      test "combined writes reuse ordinary receipts in either direction and keep nil", %{
        tmp_dir: tmp
      } do
        {_, s} = open(tmp, max_rows: 1)
        a = event(nil)
        b = event(10)
        events = [a, :marker, b, a]

        stripped =
          Enum.map(events, fn
            :marker -> :marker
            e -> %{e | value: nil}
          end)

        op = Append.new(@zero)
        assert {:ok, 4} = @store.append_with_facts(:a, events, op, s)
        assert {:ok, 4} = @store.append_once(:a, stripped, op, s)
        assert {:ok, nil} = @store.load_fact(a.hash, s)
        assert {:ok, 10} = @store.load_fact(b.hash, s)
        assert {:ok, [{_, ^stripped}]} = @store.read_tails([:a], 10, s)
        assert {:ok, 4} = @store.append_once(:b, stripped, op, s)
        assert {:ok, 4} = @store.append_with_facts(:b, events, op, s)

        assert {:error, :fact_conflict} =
                 @store.append_with_facts(:a, [%{b | value: 10.0}], op, s)

        assert {:error, :operation_conflict} = @store.append_with_facts(:a, [a], op, s)
      end

      test "mixed calls share one bounded write and retain their reply types", %{tmp_dir: tmp} do
        {pid, s} = open(tmp, group_facts: true, max_rows: 4)
        fact = event(4)
        op = Append.new(@zero)
        first = Task.async(fn -> @store.save_facts([{fact.hash, 4}], s) end)
        wait_for(pid, 1, 500)
        second = enqueue(pid, s, :b, [:b], op, 2)
        assert {:ok, 1} = @store.append_with_facts(:a, [fact], op, s)
        assert :ok = Task.await(first)
        assert {:ok, 1} = Task.await(second)

        assert_receive {GroupCommit, ^pid,
                        %{
                          requests: 3,
                          rows: 4,
                          fact_calls: 1,
                          fact_rows: 2,
                          split: false,
                          errors: 0
                        }}

        assert {:ok, 4} = @store.load_fact(fact.hash, s)
      end

      test "conflicting siblings cannot overwrite a value or publish the losing intent", %{
        tmp_dir: tmp
      } do
        {pid, s} = open(tmp, group_facts: true, max_rows: 5)
        a = event(4)
        b = event(8)
        op = Append.new(@zero)
        first = Task.async(fn -> @store.save_facts([{a.hash, 4}], s) end)
        wait_for(pid, 1, 500)

        assert {:error, :fact_conflict} =
                 @store.append_with_facts(:a, [%{a | value: 4.0}, b], op, s)

        assert :ok = Task.await(first)
        assert_receive {GroupCommit, ^pid, %{requests: 2, split: true, errors: 1}}
        assert {:ok, @zero} == @store.position(:a, s)
        assert {:ok, 4} = @store.load_fact(a.hash, s)
        assert {:error, :not_found} = @store.load_fact(b.hash, s)
      end

      test "stale publication rolls back only its facts and rejects changed retries", %{
        tmp_dir: tmp
      } do
        {pid, s} = open(tmp, max_rows: 4)
        a = event(:valid)
        b = event(:stale)
        :ok = @store.delete(:b, s)
        op = Append.new(@zero)
        first = Task.async(fn -> @store.append_with_facts(:a, [a], op, s) end)
        wait_for(pid, 1, 500)
        assert {:error, :stale_generation} = @store.append_with_facts(:b, [b], op, s)
        assert {:ok, 1} = Task.await(first)
        assert_receive {GroupCommit, ^pid, %{split: true, errors: 1}}
        assert {:ok, :valid} = @store.load_fact(a.hash, s)
        assert {:error, :not_found} = @store.load_fact(b.hash, s)
        assert {:ok, %{cursor: 0, generation: 1}} = @store.position(:b, s)
      end

      test "an orphan can be retried and oversized batches defer without writing", %{tmp_dir: tmp} do
        {_, s} = open(tmp, max_rows: 1)
        op = Append.new(@zero)
        a = event(:orphan)
        :ok = @store.save_facts([{a.hash, a.value}], s)
        assert {:ok, 1} = @store.append_with_facts(:a, [a], op, s)
        oversized = event(:binary.copy("x", 262_145))
        assert :separate = @store.append_with_facts(:b, [oversized], op, s)
        assert :separate = @store.append_with_facts(:b, List.duplicate(a, 65), op, s)
        assert {:error, :not_found} = @store.load_fact(oversized.hash, s)
        assert {:ok, @zero} == @store.position(:b, s)
      end

      test "large Worker batches keep bounded fact saves and survive replay", %{tmp_dir: tmp} do
        require Runic
        alias Runic.Runner
        {pid, _} = open(tmp, group_facts: true, max_wait_ms: 1)
        runner = __MODULE__.Host
        start_supervised!({Runner, name: runner, store: @store, store_opts: [database: pid]})
        graph = Runic.workflow(steps: [Runic.step(fn x -> byte_size(x) end, name: :size)])
        caller = self()

        opts = [
          atomic_facts: true,
          checkpoint_strategy: :on_complete,
          hooks: [on_idle: fn s -> send(caller, {:idle, s.persistence}) end]
        ]

        {:ok, _} = Runner.start_workflow(runner, :big, graph, opts)
        :ok = Runner.run(runner, :big, :binary.copy("x", 262_145))
        assert_receive {:idle, :saved}, 5000

        assert_receive {GroupCommit, ^pid, %{fact_calls: 1, fact_rows: 1, bytes: bytes}}
                       when bytes > 262_144

        :ok = Runner.stop(runner, :big, persist: false)
        {:ok, _} = Runner.resume(runner, :big, opts)
        {:ok, restored} = Runner.get_workflow(runner, :big)
        assert [262_145] = Runic.Workflow.raw_productions(restored, :size)
      end

      test "a read flushes in FIFO order and returns individual cursors", %{tmp_dir: tmp} do
        {pid, s} = open(tmp)
        op = Append.new(@zero)
        a = enqueue(pid, s, :a, [1], op, 1)
        b = enqueue(pid, s, :b, [2, 3], op, 2)
        assert Task.yield(a, 0) == nil
        assert Task.yield(b, 0) == nil
        assert {:ok, %{cursor: 2}} = @store.position(:b, s)
        assert_receive {GroupCommit, ^pid, %{requests: 2, rows: 3, split: false, errors: 0}}
        assert {:ok, 1} = Task.await(a)
        assert {:ok, 2} = Task.await(b)
        assert {:ok, [{_, [1]}, {_, [2, 3]}]} = @store.read_tails([:a, :b], 2, s)
      end

      test "logical rejections leave unrelated writes and matching receipts intact", %{
        tmp_dir: tmp
      } do
        {pid, s} = open(tmp)
        op = Append.new(@zero)
        assert {:ok, [1, 1]} = @store.append_many_once([{:dup, [1], op}, {:conflict, [2], op}], s)
        :ok = @store.delete(:old, s)
        mismatch = Append.new(%{@zero | cursor: 3})

        tasks = [
          enqueue(pid, s, :fresh, [4], op, 1),
          enqueue(pid, s, :dup, [1], op, 2),
          enqueue(pid, s, :conflict, [99], op, 3),
          enqueue(pid, s, :old, [3], op, 4),
          enqueue(pid, s, :wrong, [0], mismatch, 5)
        ]

        assert {:ok, %{cursor: 1}} = @store.position(:fresh, s)
        assert_receive {GroupCommit, ^pid, %{requests: 5, split: true, errors: 3}}

        assert [
                 {:ok, 1},
                 {:ok, 1},
                 {:error, :operation_conflict},
                 {:error, :stale_generation},
                 {:error, :sequence_mismatch}
               ] = Task.await_many(tasks)

        assert {:ok, [{_, [4]}, {_, [1]}, {_, [2]}, {_, []}, {_, []}]} =
                 @store.read_tails([:fresh, :dup, :conflict, :old, :wrong], 1, s)
      end

      test "a repeated hot stream cannot postpone a cold peer or overtake its first write", %{
        tmp_dir: tmp
      } do
        {pid, s} = open(tmp)
        op = Append.new(@zero)
        first = enqueue(pid, s, :hot, [1], op, 1)
        cold = enqueue(pid, s, :cold, [2], op, 2)
        duplicate = enqueue(pid, s, :hot, [1], op, 1)
        assert {:ok, 1} = Task.await(first)
        assert {:ok, 1} = Task.await(cold)
        assert_receive {GroupCommit, ^pid, %{requests: 2, split: false}}
        conflict = Task.async(fn -> @store.append_once(:hot, [3], op, s) end)
        assert {:ok, 1} = Task.await(duplicate)
        assert :ok = @store.delete(:hot, s)
        assert {:error, :operation_conflict} = Task.await(conflict)
        assert {:ok, %{cursor: 0, generation: 1}} = @store.position(:hot, s)
      end

      test "caller exit loses the reply, retry after reopening recovers the receipt", %{
        tmp_dir: tmp
      } do
        {pid, s} = open(tmp)
        op = Append.new(@zero)
        task = enqueue(pid, s, :lost, [1], op, 1)
        Task.shutdown(task, :brutal_kill)
        peer = enqueue(pid, s, :live, [2], op, 2)
        assert {:ok, %{cursor: 1}} = @store.position(:live, s)
        assert {:ok, 1} = Task.await(peer)
        assert_receive {GroupCommit, ^pid, %{requests: 2, errors: 0}}
        stop_supervised!(:owner)
        {_, s} = open(tmp, max_rows: 1)
        assert {:ok, 1} = @store.append_once(:lost, [1], op, s)
        assert {:ok, [{_, [1]}, {_, [2]}]} = @store.read_tails([:lost, :live], 2, s)
      end

      test "an isolated request completes on its own timer", %{tmp_dir: tmp} do
        {pid, s} = open(tmp, max_wait_ms: 1)
        task = Task.async(fn -> @store.append_once(:alone, [1], Append.new(@zero), s) end)
        assert {:ok, 1} = Task.await(task, 2000)
        assert_receive {GroupCommit, ^pid, %{requests: 1, errors: 0}}
      end
    end
  end
end
