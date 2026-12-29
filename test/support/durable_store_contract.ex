defmodule Runic.TestSupport.DurableStoreContract do
  @moduledoc """
  Shared integration tests for receipt-capable adapters with a supervised
  database owner. Compile this file from the adapter test suite only.
  """
  defmacro __using__(opts) do
    quote do
      use ExUnit.Case, async: false
      require Runic
      alias Runic.Runner
      alias Runic.Runner.Store.Append
      @owner unquote(opts[:owner])
      @store unquote(opts[:store])
      @moduletag :tmp_dir

      defp open_store(tmp) do
        path = Path.join(tmp, "workflow.db")
        opts = [path: path, name: Module.concat(__MODULE__, DB), sync_writes: true]

        db =
          start_supervised!(
            {@owner, unquote(opts[:configure] || quote(do: &Function.identity/1)).(opts)},
            id: {@owner, path}
          )

        {:ok, state} = @store.init_store(database: opts[:name])
        {state, db}
      end

      if unquote(opts[:fact_batches]) do
        test "immutable fact groups reject conflicts and accept identical retries", %{
          tmp_dir: tmp
        } do
          {db, _} = open_store(tmp)
          [a, b, c] = for n <- 1..3, do: Runic.Workflow.Fact.new(value: n).hash
          assert :ok = @store.save_fact(a, 1, db)
          assert :ok = @store.save_facts([{a, 1}, {b, nil}, {b, nil}], db)
          assert {:error, :fact_conflict} = @store.save_fact(a, 1.0, db)
          assert {:error, :fact_conflict} = @store.save_facts([{c, 3}, {a, 1.0}], db)
          assert {:error, :fact_conflict} = @store.save_facts([{c, false}, {c, nil}], db)
          assert {:error, :not_found} = @store.load_fact(c, db)
          assert {:ok, 1} = @store.load_fact(a, db)
          assert {:ok, nil} = @store.load_fact(b, db)
          assert :ok = @store.save_fact(b, nil, db)
        end

        test "facts can survive restart without publishing their event prefix", %{tmp_dir: tmp} do
          {db, _} = open_store(tmp)
          {:ok, head} = @store.position(:wf, db)
          rows = for n <- 1..65, do: {Runic.Workflow.Fact.new(value: n).hash, n}
          {group, [last]} = Enum.split(rows, 64)
          :ok = @store.save_facts(group, db)
          stop_supervised!({@owner, Path.join(tmp, "workflow.db")})
          {db, _} = open_store(tmp)
          assert {:ok, ^head} = @store.position(:wf, db)
          assert {:error, :not_found} = @store.load_fact(elem(last, 0), db)
          # Retry the exact prefix after losing the acknowledgement.
          assert :ok = @store.save_facts(group, db)
          assert :ok = @store.save_facts([last], db)
          refs = Enum.map(rows, &elem(&1, 0))
          intent = Append.new(head)
          assert {:ok, 65} = @store.append_once(:wf, refs, intent, db)
          assert {:ok, 65} = @store.append_once(:wf, refs, intent, db)
          stop_supervised!({@owner, Path.join(tmp, "workflow.db")})
          {db, _} = open_store(tmp)
          {:ok, events} = @store.stream(:wf, db)
          assert Enum.to_list(events) == refs
          for {id, value} <- rows, do: assert({:ok, ^value} = @store.load_fact(id, db))
        end

        test "racing groups publish only the winning value and its siblings", %{tmp_dir: tmp} do
          {db, _} = open_store(tmp)
          shared = Runic.Workflow.Fact.new(value: :shared).hash

          results =
            1..8
            |> Task.async_stream(fn n ->
              own = Runic.Workflow.Fact.new(value: n).hash
              {n, own, @store.save_facts([{own, n}, {shared, n}], db)}
            end)
            |> Enum.map(fn {:ok, r} -> r end)

          assert {:ok, winner} = @store.load_fact(shared, db)

          for {n, own, result} <- results do
            if n == winner do
              assert result == :ok
              assert {:ok, ^n} = @store.load_fact(own, db)
            else
              assert result == {:error, :fact_conflict}
              assert {:error, :not_found} = @store.load_fact(own, db)
            end
          end
        end

        test "direct writes enforce both budgets and preserve an oversized singleton", %{
          tmp_dir: tmp
        } do
          {db, _} = open_store(tmp)
          id = Runic.Workflow.Fact.new(value: :large).hash
          large = :binary.copy("v", 262_144)

          for bad <- [[], [:bad], List.duplicate({id, 1}, 65), [{id, large}, {:other, 1}]] do
            assert {:error, :invalid_fact_batch} = @store.save_facts(bad, db)
          end

          assert {:error, :not_found} = @store.load_fact(id, db)
          assert :ok = @store.save_facts([{id, large}], db)
          assert {:ok, ^large} = @store.load_fact(id, db)
        end
      end

      if unquote(opts[:read_tails]) do
        test "bounded tails match ordered stream suffixes including aliases and missing keys", %{
          tmp_dir: tmp
        } do
          {db, _} = open_store(tmp)
          data = %{a: Enum.to_list(1..257), b: [:only], c: [nil, false, {:event, 2}]}
          for {id, events} <- data, do: assert({:ok, _} = @store.append(id, events, db))
          assert {:ok, []} = @store.read_tails([], 1, db)

          for count <- [1, 2, 4, 32, 64, 128, 256] do
            ids = Stream.cycle([:a, :missing, :b, :a, :c]) |> Enum.take(div(256, count))

            expected =
              for id <- ids do
                events = Map.get(data, id, [])
                {%{generation: 0, cursor: length(events)}, Enum.take(events, -count)}
              end

            assert {:ok, ^expected} = @store.read_tails(ids, count, db)
          end

          for {ids, n} <- [{[:a], 0}, {[:b], -1}, {[:a], 1.0}, {[:a], 257}, {[:a, :b], 129}] do
            assert {:error, :invalid_tail_request} = @store.read_tails(ids, n, db)
          end
        end

        test "deletion survives reopen, and an old tail cannot fence a new incarnation", %{
          tmp_dir: tmp
        } do
          {db, _} = open_store(tmp)
          assert {:ok, 1} = @store.append(:a, [:old], db)
          assert {:ok, [{pos, [:old]}]} = @store.read_tails([:a], 1, db)
          assert :ok = @store.delete(:a, db)
          stop_supervised!({@owner, Path.join(tmp, "workflow.db")})
          {db, _} = open_store(tmp)
          assert {:ok, [{%{generation: 1, cursor: 0}, []}]} = @store.read_tails([:a], 2, db)
          assert {:ok, 1} = @store.append(:a, [:new], db)

          assert {:error, :stale_generation} =
                   @store.append_once(:a, [:lost], Append.new(pos), db)

          assert {:ok, [{%{generation: 1, cursor: 1}, [:new]}]} = @store.read_tails([:a], 2, db)
        end

        test "one owner read never splits a competing group commit", %{tmp_dir: tmp} do
          {db, _} = open_store(tmp)
          parent = self()

          writer =
            Task.async(fn ->
              for n <- 1..16 do
                op = Append.new(%{generation: 0, cursor: n - 1})

                assert {:ok, [^n, ^n]} =
                         @store.append_many_once([{:a, [n], op}, {:b, [n], op}], db)

                send(parent, {:wrote, n})
              end
            end)

          for n <- 1..16 do
            assert_receive {:wrote, ^n}, 5000
            assert {:ok, [{pos, events}, {pos, events}]} = @store.read_tails([:a, :b], 3, db)
            assert pos.cursor >= n
            assert List.last(events) == pos.cursor
          end

          Task.await(writer)
        end
      end

      if unquote(opts[:multi_stream]) do
        test "group receipts survive reopen and interoperate with individual appends", %{
          tmp_dir: tmp
        } do
          {db, _} = open_store(tmp)
          op = Append.new(%{generation: 0, cursor: 0}, "same-id")
          requests = [{:a, [1, 2], op}, {:b, [3], op}]
          assert {:ok, 2} = @store.append_once(:a, [1, 2], op, db)
          assert {:ok, [2, 1]} = @store.append_many_once(requests, db)
          stop_supervised!({@owner, Path.join(tmp, "workflow.db")})
          {db, _} = open_store(tmp)
          assert {:ok, 1} = @store.append_once(:b, [3], op, db)
          assert {:ok, 2} = @store.append(:b, [4], db)
          assert {:ok, [2, 1]} = @store.append_many_once(requests, db)

          for {id, expected} <- [a: [1, 2], b: [3, 4]] do
            assert {:ok, rows} = @store.stream(id, db)
            assert Enum.to_list(rows) == expected
          end
        end

        test "a late rejection leaves no events, heads or receipts for earlier members", %{
          tmp_dir: tmp
        } do
          {db, _} = open_store(tmp)
          pos = %{generation: 0, cursor: 0}
          op = Append.new(pos, "0")
          first = {:a, [1], op}
          assert {:ok, 1} = @store.append_once(:b, [2], op, db)
          assert :ok = @store.delete(:deleted, db)
          assert {:error, :empty_batch} = @store.append_many_once([], db)

          for {last, reason} <- [
                {first, :duplicate_stream},
                {{:b, [], op}, :empty_batch},
                {{:b, [2], nil}, :invalid_append},
                {{:b, [:different], op}, :operation_conflict},
                {{:b, [2], Append.new(pos, "late")}, :sequence_mismatch},
                {{:deleted, [3], op}, :stale_generation}
              ] do
            assert {:error, ^reason} = @store.append_many_once([first, last], db)
            assert {:ok, ^pos} = @store.position(:a, db)
          end

          assert {:ok, 1} = @store.append_once(:a, [:changed], op, db)
          assert {:ok, rows} = @store.stream(:a, db)
          assert Enum.to_list(rows) == [:changed]
        end

        test "competing groups commit one whole winner", %{tmp_dir: tmp} do
          {db, _} = open_store(tmp)

          results =
            1..8
            |> Task.async_stream(
              fn n ->
                op = Append.new(%{generation: 0, cursor: 0}, Integer.to_string(n))
                {n, @store.append_many_once([{{:private, n}, [n], op}, {:shared, [n], op}], db)}
              end,
              max_concurrency: 8
            )
            |> Enum.map(fn {:ok, result} -> result end)

          assert [{winner, {:ok, [1, 1]}}] =
                   Enum.reject(results, &match?({_, {:error, :sequence_mismatch}}, &1))

          assert {:ok, rows} = @store.stream(:shared, db)
          assert Enum.to_list(rows) == [winner]

          for n <- 1..8 do
            assert {:ok, %{cursor: head}} = @store.position({:private, n}, db)
            assert head == if(n == winner, do: 1, else: 0)
          end
        end
      end

      alias Runic.Runner.Command

      alias Runic.Runner.Outbox

      defp start_outbox(tmp) do
        {store, db} = open_store(tmp)
        runner = Module.concat(__MODULE__, DeliveryRunner)
        start_supervised!({Runner, name: runner, store: @store, store_opts: [database: db]})
        graph = Runic.workflow(steps: [Runic.step(fn value -> value end, name: :record)])
        parent = self()

        worker_opts = [
          owner: self(),
          snapshot_strategy: {:after_events, 1},
          on_complete: fn _, _ -> send(parent, :saved) end
        ]

        {:ok, worker} = Runner.start_workflow(runner, :flow, graph, worker_opts)
        :ok = Runner.run(runner, :flow, {:emit, 41})
        assert_receive :saved, 5000

        project = fn graph ->
          values = Runic.Workflow.raw_productions(graph)

          if {:emit, 41} in values and {:consumed, 42} not in values,
            do: [{"activation-1", 41}],
            else: []
        end

        opts = [
          scope: "tenant",
          project: project,
          dispatch: fn n, _ ->
            send(parent, :invoked)
            {:ok, n + 1}
          end,
          ack: fn [{"activation-1", result}] -> {:consumed, result} end
        ]

        {runner, worker, worker_opts, {@store, store}, opts}
      end

      defp crash_resume(runner, worker, opts) do
        ref = Process.monitor(worker)
        Process.exit(worker, :kill)
        assert_receive {:DOWN, ^ref, :process, ^worker, :killed}, 5000
        {:ok, pid} = Runner.resume(runner, :flow, opts)
        pid
      end

      test "saved projection is bound to the Worker generation", %{tmp_dir: tmp} do
        {runner, worker, _, {_, state}, _} = start_outbox(tmp)
        {:ok, position} = @store.position(:flow, state)
        assert {:ok, ^position, ^worker} = Runner.project_saved(runner, :flow, fn _ -> self() end)

        assert {:error, :projection_failed} =
                 Runner.project_saved(runner, :flow, fn _ -> raise "reader" end)

        :ok = @store.delete(:flow, state)
        {:ok, _} = @store.append(:flow, List.duplicate(:replacement, position.cursor), state)

        assert {:error, :workflow_changed} =
                 Runner.project_saved(runner, :flow, fn _ -> raise "stale" end)

        assert :ok = Runner.stop(runner, :flow, persist: false)
      end

      test "reference snapshot at the head restores a pending command and its later acknowledgement",
           %{tmp_dir: tmp} do
        {runner, _, config, {_, state} = journal, opts} = start_outbox(tmp)
        assert {:ok, [pending]} = Outbox.pending(runner, :flow, opts)
        assert :ok = Runner.stop(runner, :flow, persist: false)
        {:ok, %{cursor: cut} = position} = @store.position(:flow, state)
        {:ok, {^cut, bytes}} = @store.load_snapshot(:flow, state)
        {:ok, graph} = Runner.decode_snapshot(bytes)
        [fact] = Runic.Workflow.productions(graph, :record)

        snapshot =
          graph |> Runic.Workflow.Rehydration.dehydrate([fact.hash]) |> Runner.encode_snapshot()

        assert :ok = @store.publish_snapshot(:flow, position, snapshot, state)

        config = Keyword.put(config, :snapshot_strategy, :never)
        assert {:ok, worker} = Runner.resume(runner, :flow, config)
        assert {:ok, [^pending]} = Outbox.pending(runner, :flow, opts)
        assert {:ok, [%{result: 42}]} = Outbox.drain(runner, :flow, journal, opts)
        assert_received :invoked
        {:ok, %{cursor: head}} = @store.position(:flow, state)
        assert head > cut
        assert {:ok, {^cut, ^snapshot}} = @store.load_snapshot(:flow, state)
        crash_resume(runner, worker, config)
        assert {:ok, %{event_cursor: ^head}} = Runner.persistence_status(runner, :flow)
        assert {:ok, []} = Outbox.drain(runner, :flow, journal, opts)
        assert {:ok, {:completed, _, 42}} = Command.status(journal, pending.key)
        refute_received :invoked
      end

      test "saved intent survives before admission, after completion and after ack", %{
        tmp_dir: tmp
      } do
        {runner, worker, config, journal, opts} = start_outbox(tmp)
        assert {:ok, [%{key: key}]} = Outbox.pending(runner, :flow, opts)
        assert {:error, :not_found} = Command.status(journal, key)
        worker = crash_resume(runner, worker, config)
        assert {:ok, [%{key: ^key}]} = Outbox.pending(runner, :flow, opts)
        cut = Keyword.put(opts, :ack, fn _ -> throw(:crash_before_ack) end)
        assert catch_throw(Outbox.drain(runner, :flow, journal, cut)) == :crash_before_ack
        assert_received :invoked
        assert {:ok, {:completed, _, 42}} = Command.status(journal, key)
        worker = crash_resume(runner, worker, config)

        assert {:ok, [%{id: "activation-1", result: 42}]} =
                 Outbox.drain(runner, :flow, journal, opts)

        crash_resume(runner, worker, config)
        assert {:ok, []} = Outbox.drain(runner, :flow, journal, opts)
        assert {:ok, results} = Runner.get_results(runner, :flow)
        assert Enum.count(results, &(&1 == {:consumed, 42})) == 1
        refute_received :invoked
      end

      test "uncertain attempts are discoverable and require reconciliation", %{tmp_dir: tmp} do
        {runner, worker, config, journal, opts} = start_outbox(tmp)
        cut = Keyword.put(opts, :dispatch, fn _, _ -> {:error, :lost_reply} end)

        assert {:error, {:command, "activation-1", {:dispatch_failed, token, :lost_reply}}} =
                 Outbox.drain(runner, :flow, journal, cut)

        crash_resume(runner, worker, config)

        assert {:error, {:command, _, {:outcome_unknown, ^token}}} =
                 Outbox.drain(runner, :flow, journal, opts)

        assert {:ok, [%{key: key}]} = Outbox.pending(runner, :flow, opts)
        assert {:ok, 42} = Command.resolve(journal, key, token, 42)

        assert {:ok, [%{id: "activation-1", result: 42}]} =
                 Outbox.drain(runner, :flow, journal, opts)

        refute_received :invoked
      end

      test "rejects competing input and ineffective acknowledgements", %{tmp_dir: tmp} do
        {runner, _, _, journal, opts} = start_outbox(tmp)

        stale =
          Keyword.put(opts, :ack, fn _ ->
            :ok = Runner.run(runner, :flow, :unrelated)
            assert_receive :saved, 5000
            {:consumed, 42}
          end)

        assert {:error, :workflow_changed} = Outbox.drain(runner, :flow, journal, stale)
        wrong = Keyword.put(opts, :ack, fn _ -> {:consumed, 0} end)
        assert {:error, :acknowledgement_missing} = Outbox.drain(runner, :flow, journal, wrong)

        assert {:ok, [%{id: "activation-1", result: 42}]} =
                 Outbox.drain(runner, :flow, journal, opts)

        assert_received :invoked
        refute_received :invoked
      end

      def dispatch_command(key) do
        {:ok, state} = @store.init_store(database: Module.concat(__MODULE__, DB))

        Command.execute({@store, state}, key, fn request, token ->
          send(Module.concat(__MODULE__, Witness), {:called, self(), request, token})

          receive do
            :reply -> {:ok, 42}
          end
        end)
      end

      test "Worker death after dispatch requires evidence and replay returns the resolved value",
           %{tmp_dir: tmp} do
        {store, _} = open_store(tmp)
        journal = {@store, store}
        key = "tenant/workflow/generation/turn/tool"
        Process.register(self(), Module.concat(__MODULE__, Witness))
        assert :ok = Command.admit(journal, key, %{tool: :sum})
        assert {:error, :operation_conflict} = Command.admit(journal, key, %{tool: :other})
        assert {:ok, {:admitted, %{tool: :sum}}} = Command.status(journal, key)

        runner = Module.concat(__MODULE__, ActionRunner)
        start_supervised!({Runner, name: runner})

        workflow =
          Runic.workflow(steps: [Runic.step(&__MODULE__.dispatch_command/1, name: :call)])

        opts = [executor: :inline, owner: self()]
        {:ok, worker} = Runner.start_workflow(runner, :dispatch, workflow, opts)
        assert :ok = Runner.run(runner, :dispatch, key)
        assert_receive {:called, ^worker, %{tool: :sum}, token}, 5000
        monitor = Process.monitor(worker)
        Process.exit(worker, :kill)
        assert_receive {:DOWN, ^monitor, :process, ^worker, :killed}, 5000

        stop_supervised!({@owner, Path.join(tmp, "workflow.db")})
        {store, _} = open_store(tmp)
        journal = {@store, store}
        assert :ok = Command.admit(journal, key, %{tool: :sum})
        assert {:ok, {:pending, ^token}} = Command.status(journal, key)

        assert {:error, {:outcome_unknown, ^token}} =
                 Command.execute(journal, key, fn _, _ -> flunk("blind retry") end)

        assert {:error, :invalid_attempt} = Command.resolve(journal, key, "wrong", 42)
        assert {:ok, 42} = Command.resolve(journal, key, token, 42)
        assert {:ok, 42} = Command.resolve(journal, key, token, 42)
        assert {:error, :operation_conflict} = Command.resolve(journal, key, token, 43)
        assert {:ok, {:completed, ^token, 42}} = Command.status(journal, key)

        parent = self()
        opts = [on_complete: fn _, _ -> send(parent, :done) end] ++ opts
        {:ok, _} = Runner.start_workflow(runner, :replayed, workflow, opts)
        assert :ok = Runner.run(runner, :replayed, key)
        assert_receive :done, 5000
        assert {:ok, [{:ok, 42}]} = Runner.get_results(runner, :replayed)
        refute_received {:called, _, _, _}
      end

      test "concurrent redelivery grants only one dispatch and the terminal reply survives restart",
           %{tmp_dir: tmp} do
        {store, _} = open_store(tmp)
        parent = self()
        key = "one"
        journal = {@store, store}
        assert {:error, :not_found} = Command.status(journal, key)
        assert :ok = Command.admit(journal, key, 41)

        tasks =
          for _ <- 1..8 do
            Task.async(fn ->
              Command.execute(journal, key, fn input, attempt ->
                send(parent, {:winner, self(), attempt})

                receive do
                  :finish -> {:ok, input + 1}
                end
              end)
            end)
          end

        assert_receive {:winner, winner, token}, 5000

        for task <- tasks, task.pid != winner do
          assert Task.await(task, 5000) in [
                   {:error, {:outcome_unknown, token}},
                   {:error, :operation_conflict}
                 ]
        end

        send(winner, :finish)
        assert {:ok, 42} = Task.await(Enum.find(tasks, &(&1.pid == winner)), 5000)
        refute_received {:winner, _, _}

        stop_supervised!({@owner, Path.join(tmp, "workflow.db")})
        {store, _} = open_store(tmp)
        assert {:ok, 42} = Command.execute({@store, store}, key, fn _, _ -> flunk("reissued") end)
      end

      test "failed dispatch stays pending without automatic retry", %{tmp_dir: tmp} do
        {store, _} = open_store(tmp)
        journal = {@store, store}
        assert {:error, :invalid_command_key} = Command.admit(journal, "", 1)
        assert :ok = Command.admit(journal, "timeout", 1)

        assert {:error, {:dispatch_failed, token, :timeout}} =
                 Command.execute(journal, "timeout", fn _, _ -> {:error, :timeout} end)

        assert {:error, {:outcome_unknown, ^token}} =
                 Command.execute(journal, "timeout", fn _, _ -> flunk("reissued") end)

        assert {:ok, :not_applied} = Command.resolve(journal, "timeout", token, :not_applied)
      end

      test "a lost acknowledgement survives owner restart and later appends", %{tmp_dir: tmp} do
        {store, _} = open_store(tmp)
        id = {:workflow, "a"}
        {:ok, start} = @store.position(id, store)
        op = Append.new(start, "known operation")
        batch = [%{i: 1}, %{i: 2}]
        # Discard the caller's first result. Restart all adapter processes.
        @store.append_once(id, batch, op, store)
        stop_supervised!({@owner, Path.join(tmp, "workflow.db")})
        {store, _} = open_store(tmp)
        assert {:ok, %{cursor: 2} = next} = @store.position(id, store)
        assert {:ok, 2} = @store.append_once(id, batch, op, store)
        assert {:error, :operation_conflict} = @store.append_once(id, [:different], op, store)

        assert {:error, :sequence_mismatch} =
                 @store.append_once(id, batch, Append.new(start), store)

        assert {:ok, 4} = @store.append_once(id, batch, Append.new(next), store)
        assert {:ok, 2} = @store.append_once(id, batch, op, store)
        assert {:ok, all} = @store.stream(id, store, batch_size: 1)
        assert Enum.to_list(all) == batch ++ batch
      end

      test "concurrent retries agree and conflicting writers cannot both win", %{tmp_dir: tmp} do
        {store, _} = open_store(tmp)
        {:ok, start} = @store.position(:test, store)
        op = Append.new(start)
        results = Task.async_stream(1..20, fn _ -> @store.append_once(:test, [1], op, store) end)
        assert Enum.uniq(results) == [ok: {:ok, 1}]
        {:ok, pos} = @store.position(:test, store)

        results =
          Task.async_stream(1..2, fn i ->
            @store.append_once(:test, [i], Append.new(pos), store)
          end)

        assert Enum.sort(results) == [ok: {:error, :sequence_mismatch}, ok: {:ok, 2}]
      end

      test "typed, nested and legacy fact identities survive owner restart without display collisions",
           %{tmp_dir: tmp} do
        {store, _} = open_store(tmp)
        id = Runic.Workflow.Fact.new(value: "payload").id
        left = %{id | digest: <<0::80, 1::176>>}
        right = %{id | digest: <<0::80, 2::176>>}
        assert inspect(left) == inspect(right)
        assert inspect({:tool, left}) == inspect({:tool, right})

        keys = [
          left,
          right,
          {:tool, left},
          {:tool, right},
          123,
          "123",
          :run,
          "run",
          Enum.to_list(1..60) ++ [:a],
          Enum.to_list(1..60) ++ [:b]
        ]

        for {key, index} <- Enum.with_index(keys) do
          assert :ok = @store.save_fact(key, {:value, index}, store)
        end

        stop_supervised!({@owner, Path.join(tmp, "workflow.db")})
        {store, _} = open_store(tmp)

        for {key, index} <- Enum.with_index(keys) do
          assert {:ok, {:value, ^index}} = @store.load_fact(key, store)
        end
      end

      test "snapshot plus tail and full hybrid replay agree before the next input", %{
        tmp_dir: tmp
      } do
        {store, db} = open_store(tmp)
        runner = Module.concat(__MODULE__, HybridRunner)
        start_supervised!({Runner, name: runner, store: @store, store_opts: [database: db]})
        graph = Runic.workflow(steps: [Runic.step(fn x -> x + 10 end, name: :add_ten)])
        parent = self()
        config = [owner: parent, on_complete: fn id, _ -> send(parent, {:idle, id}) end]

        for {id, strategy} <- [{:full_log, :never}, {:with_snapshot, {:after_events, 1}}] do
          {:ok, _} =
            Runner.start_workflow(runner, id, graph, [snapshot_strategy: strategy] ++ config)

          :ok = Runner.run(runner, id, 5)
          assert_receive {:idle, ^id}, 5000
          :ok = Runner.stop(runner, id)
          {:ok, _} = Runner.resume(runner, id, config)
          :ok = Runner.run(runner, id, 7)
          assert_receive {:idle, ^id}, 5000
          :ok = Runner.stop(runner, id)
          {:ok, %{cursor: head}} = @store.position(id, store)

          if id == :with_snapshot do
            assert {:ok, {cut, snapshot}} = @store.load_snapshot(id, store)
            assert cut > 0 and cut < head
            assert {:ok, %Runic.Workflow{}} = Runner.decode_snapshot(snapshot)
            assert {:ok, tail} = @store.stream(id, store, after_cursor: cut)
            assert Enum.count(tail) == head - cut
          else
            assert {:error, :not_found} = @store.load_snapshot(id, store)
          end

          {:ok, _} = Runner.resume(runner, id, [rehydration: :hybrid] ++ config)

          assert {:ok, %{event_cursor: ^head, pending_events: 0}} =
                   Runner.persistence_status(runner, id)

          {:ok, results} = Runner.get_results(runner, id)
          assert Enum.sort(results) == [15, 17]
          :ok = Runner.run(runner, id, 9)
          assert_receive {:idle, ^id}, 5000
          {:ok, results} = Runner.get_results(runner, id)
          assert Enum.sort(results) == [15, 17, 19]
          :ok = Runner.stop(runner, id)
        end
      end

      test "generation, snapshots, shared values and related keys", %{tmp_dir: tmp} do
        {store, _} = open_store(tmp)
        {:ok, start} = @store.position("a", store)
        op = Append.new(start)
        assert {:ok, 1} = @store.append_once("a", [1], op, store)
        assert {:ok, 1} = @store.append_once("a:b", [2], op, store)
        assert {:ok, 1} = @store.append_once(:a, [3], op, store)
        assert :ok = @store.save_fact(:key, :value, store)
        {:ok, pos} = @store.position("a", store)
        assert :ok = @store.publish_snapshot("a", pos, "cut", store)
        assert {:ok, 2} = @store.append("a", [2], store)
        assert {:error, :stale_snapshot} = @store.publish_snapshot("a", pos, "bad", store)
        assert {:ok, {1, "cut"}} = @store.load_snapshot("a", store)
        assert :ok = @store.delete("a", store)
        assert {:error, :not_found} = @store.load_snapshot("a", store)
        assert {:error, :stale_generation} = @store.append_once("a", [1], op, store)
        assert {:ok, %{generation: 1, cursor: 0} = fresh} = @store.position("a", store)
        assert {:ok, 1} = @store.append_once("a", [4], Append.new(fresh, op.operation_id), store)
        assert {:error, :stale_snapshot} = @store.publish_snapshot("a", pos, "bad", store)
        assert {:ok, :value} = @store.load_fact(:key, store)

        for {id, expected} <- [{"a", 4}, {"a:b", 2}, {:a, 3}] do
          {:ok, stream} = @store.stream(id, store)
          assert Enum.to_list(stream) == [expected]
        end
      end

      test "a delayed traversal cannot read the replacement generation", %{tmp_dir: tmp} do
        {store, _} = open_store(tmp)
        assert {:ok, 1} = @store.append(:wf, [:original], store)
        assert {:ok, prior} = @store.stream(:wf, store)
        :ok = @store.delete(:wf, store)
        assert {:ok, 1} = @store.append(:wf, [:replacement], store)
        assert_raise RuntimeError, ~r/journal replay failed/, fn -> Enum.to_list(prior) end
      end

      test "bounded reads keep their head and fail on invalid cursors", %{tmp_dir: tmp} do
        {store, _} = open_store(tmp)
        assert {:ok, 10} = @store.append(:w, Enum.to_list(1..10), store)
        {:ok, stream} = @store.stream(:w, store, after_cursor: 7, batch_size: 2)
        assert {:ok, 11} = @store.append(:w, [11], store)
        assert Enum.to_list(stream) == [8, 9, 10]

        for start <- 0..11, size <- [1, 3, 128] do
          {:ok, stream} =
            @store.stream(:w, store, after_cursor: start, batch_size: size, limit: 4)

          assert Enum.to_list(stream) == Enum.slice(1..11, start, 4)
        end

        assert {:error, {:cursor_ahead_of_journal, 12, 11}} =
                 @store.stream(:w, store, after_cursor: 12)
      end

      test "the Worker publishes a tagged snapshot and restores the acknowledged cursor", %{
        tmp_dir: tmp
      } do
        {store, db} = open_store(tmp)
        runner = Module.concat(__MODULE__, RunnerUnderTest)
        start_supervised!({Runner, name: runner, store: @store, store_opts: [database: db]})
        workflow = Runic.workflow(steps: [Runic.step(fn x -> x + 1 end, name: :inc)])
        owner = self()
        opts = [checkpoint_strategy: :manual, on_complete: fn _, _ -> send(owner, :completed) end]

        assert {:ok, _} =
                 Runner.start_workflow(
                   runner,
                   :id,
                   workflow,
                   [snapshot_strategy: {:after_events, 1}] ++ opts
                 )

        assert :ok = Runner.run(runner, :id, 1)
        assert_receive :completed, 5000
        assert :ok = Runner.stop(runner, :id)
        assert {:ok, {cursor, encoded}} = @store.load_snapshot(:id, store)
        assert {:ok, _} = Runner.decode_snapshot(encoded)
        assert {:ok, _} = Runner.resume(runner, :id, opts)
        assert {:ok, %{event_cursor: ^cursor}} = Runner.persistence_status(runner, :id)
        assert :ok = Runner.run(runner, :id, 2)
        assert_receive :completed, 5000
        assert :ok = Runner.stop(runner, :id)
        assert {:ok, {^cursor, ^encoded}} = @store.load_snapshot(:id, store)
        {:ok, %{cursor: head}} = @store.position(:id, store)
        assert head > cursor
        assert {:ok, _} = Runner.resume(runner, :id, opts)
        assert {:ok, %{event_cursor: ^head}} = Runner.persistence_status(runner, :id)
        assert {:ok, results} = Runner.get_results(runner, :id)
        assert Enum.sort(results) == [2, 3]
      end
    end
  end
end
