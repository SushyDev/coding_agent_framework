defmodule CodingAgentFramework.Runs.HostRunsTest do
  # The leases of the commands that agents on other hosts run there (F-891, unit 10a), named after the
  # invariants of `model/tla/HostRun.tla` they hold, on a real `Scheduler`. The test plays the link and the
  # node: it applies a node's facts and keeps the orders. The host's beat and the clock are the test's.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost
  import CodingAgentFramework.TestLog

  alias CodingAgentFramework.Runs.{HostAsker, HostRuns}
  alias CodingAgentFramework.{Runs, Scheduler, Store}

  doctest CodingAgentFramework.Runs.HostRuns

  @gb 1_000_000_000
  @lost 10_000

  # The table as the first build with it made it, and a run that was open there.
  @first """
  CREATE TABLE IF NOT EXISTS host_runs (id INTEGER PRIMARY KEY, host TEXT NOT NULL,
    run TEXT NOT NULL, agent TEXT NOT NULL, fence INTEGER NOT NULL, pid TEXT NOT NULL,
    start TEXT NOT NULL, class TEXT NOT NULL, command TEXT NOT NULL, place TEXT,
    wait INTEGER NOT NULL, age INTEGER NOT NULL, at INTEGER NOT NULL, state TEXT NOT NULL,
    line TEXT, over_at INTEGER, UNIQUE (host, run));
  CREATE INDEX IF NOT EXISTS host_runs_open ON host_runs (id) WHERE state = 'open';
  INSERT INTO host_runs (host, run, agent, fence, pid, start, class, command, wait, age, at, state)
    VALUES ('mac', 'r1', 'app-fix', 2, '42', 'Mon Dec 28 01:00:00 2026', 'heavy', 'mix test', 600000, 0,
      #{System.os_time(:millisecond)}, 'open');
  """

  setup context do
    me = self()
    path = Path.join(test_dir(), "ws.db")
    if context[:first_table], do: {:ok, _} = Store.open(path, @first)
    {:ok, db} = HostRuns.open(path)
    {:ok, asked} = HostRuns.open(path)
    world = start_supervised!({Agent, fn -> %{now: 1_000_000, beats: []} end}, id: :world)

    scheduler = [
      db: Path.join(test_dir(), "leases.db"),
      host: "ws",
      resources: %{"slot" => 1},
      holders: %{"host_run" => &HostRuns.states(asked, &1)},
      notify: &send(me, {:cue, &1}),
      clock: fn -> Agent.get(world, & &1.now) end,
      pool: [
        hosts: ["mac", "box"],
        beats: fn -> Agent.get(world, & &1.beats) end,
        lost: @lost,
        runs: %{"mac" => 1}
      ],
      max_wait: 600_000
    ]

    # One process writes, as a host's `Link` does.
    link = start_supervised!({Agent, fn -> db end}, id: :link)

    write = fn "mac", fun ->
      orders = written(link, fun)
      for order <- orders, do: send(me, {:order, order.body["run"], order.body["line"]})
      {:ok, orders}
    end

    entry = fn row ->
      if row.class == "heavy",
        do: {:ok, %{needs: %{cores: 2}, key: "^mix test", units: %{}}},
        else: {:refused, :not_on_this_host}
    end

    folders = Path.join(test_dir(), "run-folders")

    asker = [
      path: path,
      hosts: ["mac"],
      scheduler: fn -> Process.whereis(name(me)) end,
      entry: entry,
      write: write,
      again_after: 50,
      folders: %{
        at: %{dir: folders, programs: programs()},
        over: fn -> {:ok, fn _agent -> false end} end
      }
    ]

    ctx = %{db: db, world: world, link: link, scheduler: scheduler, asker: asker}
    beat(ctx)
    ctx
  end

  # The name is this test's own, so two run in one VM.
  defp name(pid), do: :"scheduler_#{:erlang.phash2(pid)}"

  defp start(ctx) do
    scheduler!(ctx)
    asker!(ctx)
  end

  defp scheduler!(ctx) do
    pid = start_supervised!({Scheduler, ctx.scheduler}, id: :scheduler, restart: :temporary)
    Process.register(pid, name(self()))
    pid
  end

  defp asker!(ctx), do: start_supervised!({HostAsker, ctx.asker}, id: :asker)

  defp written(link, fun) do
    Agent.get(link, fn db ->
      {:ok, orders} = Store.transaction(db, fn -> {:ok, fun.(db)} end)
      orders
    end)
  end

  defp beat(ctx) do
    Agent.update(ctx.world, fn w ->
      row = %{
        os: :darwin,
        cores: 8,
        memory: 32 * @gb,
        free_cores: 8,
        free_memory: 32 * @gb,
        veto: [],
        beat_at: w.now,
        late_at: w.now + 1_000,
        expires_at: w.now + 2_000
      }

      %{w | beats: for(host <- ["mac", "box"], do: Map.put(row, :host, host))}
    end)
  end

  defp later(ctx, ms), do: Agent.update(ctx.world, &%{&1 | now: &1.now + ms})

  # A fact of the node, and what it answers. The asker hears its cue, as from `Cues`.
  defp fact(ctx, kind, run, body \\ %{}) do
    known = %{
      "run" => run,
      "pid" => "42",
      "start" => "Mon Dec 28 01:00:00 2026",
      "class" => "heavy",
      "command" => "mix test",
      "place" => nil,
      "wait" => 600_000
    }

    body = if kind == "run", do: Map.merge(known, body), else: %{"run" => run}
    fact = %{agent: "app-fix", kind: kind, fence: 2, age: 0, body: body}
    answer = Agent.get(ctx.link, &HostRuns.apply_fact(&1, "mac", 2, fact))
    look()
    answer
  end

  defp look do
    with {:ok, pid} <- ExUnit.fetch_test_supervisor(),
         {_, asker, _, _} when is_pid(asker) <-
           List.keyfind(Supervisor.which_children(pid), :asker, 0),
         do: HostAsker.cue(asker)
  end

  defp check, do: Scheduler.cue(name(self()), %{topic: "host_runs:mac"})
  defp lease(id), do: Enum.find(Scheduler.leases(name(self())), &(&1.request_id =~ id))

  defp waiting do
    {:ok, view} = Scheduler.view(name(self()))
    for request <- view.waiting, do: request.id
  end

  defp granted(run) do
    assert_receive {:order, ^run, "granted " <> id}, scaled(5_000)
    String.to_integer(id)
  end

  test "a run that accepts a share hears what it got before it starts", ctx do
    needs = %{whole: true, cores: 8, mem_per_core: @gb, share: %{cores: 2, mem_per_core: 2 ** 30}}
    entry = fn _row -> {:ok, %{needs: needs, key: "k", units: %{}}} end
    ctx = put_in(ctx.asker[:entry], entry)
    start(ctx)
    fact(ctx, "run", "r1")
    assert_receive {:order, "r1", line}, scaled(5_000)
    assert line == "note this run has the whole host mac"
    granted("r1")
    fact(ctx, "run_over", "r1")
    check()

    # With "mac" the only host that is up, the next run gets its share.
    Agent.update(ctx.world, &%{&1 | beats: Enum.filter(&1.beats, fn b -> b.host == "mac" end)})
    fact(ctx, "run", "r2")
    assert_receive {:order, "r2", "note" <> _ = line}, scaled(5_000)
    assert line == "note this run has a share of mac: 2 cores, 1024 MiB per core"
    granted("r2")
  end

  test "a run is granted its own host, and its lease goes with its process alone", ctx do
    start(ctx)
    assert {:ok, [], [%{topic: "host_runs:mac"}]} = fact(ctx, "run", "r1")
    id = granted("r1")
    assert %{id: ^id, host: "mac", module: "app-fix", released_at: nil} = lease("r1")

    check()
    assert %{released_at: nil} = lease("r1")
    fact(ctx, "run_over", "r1")
    check()
    assert %{released_by: "monitor"} = lease("r1")
  end

  # LeaseCoversRun.
  test "a host that is silent past the pool's bound keeps the lease, and the view says so", ctx do
    start(ctx)
    fact(ctx, "run", "r1")
    id = granted("r1")
    later(ctx, 2_000)

    log =
      capture_log(fn ->
        check()
        # Its answer comes after the check.
        lease("r1")
      end)

    assert log =~ "lease #{id}" and log =~ "mac"
    later(ctx, @lost * 10)
    check()
    assert %{lost_at: lost, released_at: nil} = lease("r1")
    assert is_integer(lost)

    s = name(self())
    assert {:ok, %{leases: [%{fence: ^id, waits_for: {:host, "mac"}}]}} = Scheduler.view(s)
    # Its command still runs, so its agent is not stalled.
    assert {:ok, %{open: [%{module: "app-fix", state: :held}]}} = Scheduler.open_runs(s)

    beat(ctx)
    check()
    assert %{lost_at: nil, released_at: nil} = lease("r1")
    assert {:ok, %{leases: [%{waits_for: nil}]}} = Scheduler.view(s)
  end

  # LeaseEnds.
  test "a removal frees the leases, and refuses nothing after", ctx do
    start(ctx)
    fact(ctx, "run", "r1")
    granted("r1")
    later(ctx, @lost * 10)
    assert [%{topic: "host_runs:mac"}] = Agent.get(ctx.link, &HostRuns.removed(&1, "mac"))
    check()
    assert %{released_at: at} = lease("r1")
    assert is_integer(at)
    assert {:ok, [], _} = fact(ctx, "run_over", "r1")
  end

  test "a run waits for the one before it, and one whose process went is not granted", ctx do
    start(ctx)
    fact(ctx, "run", "r1")
    granted("r1")
    fact(ctx, "run", "r2")
    assert_receive {:order, "r2", "queued (position 1" <> _}, scaled(5_000)
    fact(ctx, "run", "r3")
    assert_receive {:order, "r3", "queued (position 2" <> _}, scaled(5_000)

    fact(ctx, "run_over", "r2")

    # Its request goes with its process, which ends after the cue. Else the next grant could be r2's.
    assert {:ok, _} =
             await(fn ->
               if waiting() == ["host_run:mac r3"], do: {:ok, :gone}, else: :not_yet
             end)

    fact(ctx, "run_over", "r1")
    check()
    granted("r3")
    refute_received {:order, "r2", _}
    refute match?(%{outcome: "granted"}, lease("r2"))
  end

  # Rule 2.
  test "a restart of either part asks again under the same id, with the first ask's time", ctx do
    start(ctx)
    fact(ctx, "run", "r1")
    granted("r1")
    fact(ctx, "run", "r2")
    assert_receive {:order, "r2", "queued" <> _}, scaled(5_000)

    capture_log(fn ->
      stop_supervised!(:scheduler)
      scheduler!(ctx)
      assert_receive {:order, "r2", "queued" <> _}, scaled(5_000)
    end)

    stop_supervised!(:asker)
    asker!(ctx)
    assert_receive {:order, "r2", "queued" <> _}, scaled(5_000)
    fact(ctx, "run_over", "r1")
    check()
    granted("r2")
    assert [_] = Enum.filter(Scheduler.leases(name(self())), &(&1.request_id =~ "r2" and &1.host))
  end

  # F-1037. Nothing else reaches the wrapper of such a run until its wait ends.
  test "a run whose steps fail says so once, and again when they fail after one that worked",
       ctx do
    me = self()
    scheduler = fn -> tap(ctx.asker[:scheduler].(), fn _ -> send(me, :step) end) end
    slow = Keyword.merge(ctx.asker, scheduler: scheduler, say: 500, again_after: 1_000)
    # With no beat the run waits in the queue.
    Agent.update(ctx.world, &%{&1 | beats: []})

    capture_log(fn ->
      start_supervised!({HostAsker, slow}, id: :asker)
      fact(ctx, "run", "r1")
      assert_receive {:order, "r1", line}, scaled(10_000)
      assert line =~ ~r/\Anote waits \d+ s: no_scheduler; asked again each 1 s\z/

      steps()
      for _ <- 1..3, do: assert_receive(:step, scaled(10_000))
      refute_received {:order, "r1", _}

      scheduler!(ctx)
      assert_receive {:order, "r1", "queued" <> _}, scaled(10_000)
      stop_supervised!(:scheduler)
      assert_receive {:order, "r1", "note waits " <> _}, scaled(10_000)
    end)
  end

  defp steps do
    receive do
      :step -> steps()
    after
      0 -> :ok
    end
  end

  test "a lease that was granted as the asker ended is handed back", ctx do
    scheduler!(ctx)
    fact(ctx, "run", "r1")
    # The grant's row was written, and the order was not.
    broken = Keyword.put(ctx.asker, :write, fn "mac", _fun -> {:unknown, :gone} end)

    capture_log(fn ->
      start_supervised!({HostAsker, broken}, id: :asker)
      await(fn -> if lease = lease("r1"), do: {:ok, lease}, else: :not_yet end)
      stop_supervised!(:asker)
    end)

    asker!(ctx)
    id = granted("r1")
    assert [%{id: ^id}] = Scheduler.leases(name(self()))
  end

  # Rule 6.
  test "a new store of the node has each open run's order again, and frees no lease", ctx do
    start(ctx)
    fact(ctx, "run", "r1")
    id = granted("r1")
    fact(ctx, "run", "r2")
    assert_receive {:order, "r2", "queued" <> _}, scaled(5_000)

    assert {:ok, orders, []} = Agent.get(ctx.link, &HostRuns.lost(&1, "mac"))
    line = "granted #{id}"
    assert [%{body: %{"run" => "r1", "line" => ^line}}, %{body: %{"line" => nil}}] = orders
    assert Enum.all?(orders, &match?(%{"pid" => "42", "start" => "Mon" <> _}, &1.body))
    check()
    assert %{released_at: nil} = lease("r1")
    # The same process asks the new store again.
    assert {:ok, [%{body: %{"line" => ^line}}], []} = fact(ctx, "run", "r1")
  end

  test "what may not run is refused by its name", ctx do
    start(ctx)
    fact(ctx, "run", "r1", %{"class" => "landing"})
    assert_receive {:order, "r1", "refused not_on_this_host -"}, scaled(5_000)
    fact(ctx, "run", "r2", %{"wait" => 3_600_001})
    assert_receive {:order, "r2", "refused long_wait -"}, scaled(5_000)

    fact = %{agent: "app-fix", kind: "run", fence: 1, age: 0, body: body("r3")}
    assert {:ok, [%{body: %{"line" => "refused old_fence -"}}], []} = apply_fact(ctx, fact)
    # A process that ended asked for r3, so this is another one.
    assert {:ok, [%{body: %{"line" => "refused used -"}}], []} =
             apply_fact(ctx, %{fact | fence: 2})

    for bad <- [%{"pid" => "x"}, %{"run" => "a b"}, %{"wait" => 0}, %{"command" => nil}] do
      assert {:refused, {:bad_fact, "run"}} =
               apply_fact(ctx, %{fact | body: Map.merge(body("r4"), bad)})
    end
  end

  test "a hold refuses the run that waits, and leaves the one that runs", ctx do
    start(ctx)
    fact(ctx, "run", "r1")
    granted("r1")
    fact(ctx, "run", "r2")
    assert_receive {:order, "r2", "queued" <> _}, scaled(5_000)
    {:ok, :held} = Scheduler.hold_host(name(self()), "mac", "it is\nrepaired")
    assert_receive {:order, "r2", "refused no_member - held: it is repaired"}, scaled(5_000)
    check()
    assert %{released_at: nil} = lease("r1")
  end

  test "a person who passes over a fact refuses its run, or ends it", ctx do
    fact = %{agent: "app-fix", kind: "run", fence: 2, age: 0, body: body("r1")}
    pass = fn fact -> Agent.get(ctx.link, &HostRuns.passed(&1, "mac", fact)) end
    assert {:ok, [%{body: %{"line" => "refused passed -"}}], [], %{run: "over"}} = pass.(fact)
    assert {:ok, [], [], %{run: nil}} = pass.(%{fact | body: %{}})

    fact(ctx, "run", "r2")
    over = %{fact | kind: "run_over", body: %{"run" => "r2"}}
    assert {:ok, [], [_], %{run: "over"}} = pass.(over)

    assert HostRuns.states(ctx.db, ["mac r2", "mac r9"]) == %{
             "mac r2" => :ended,
             "mac r9" => {:unknown, :no_row}
           }
  end

  test "a run takes the lowest folder that no open run of its agent has", ctx do
    for run <- ~w(r1 r2 r3), do: fact(ctx, "run", run)
    row = &Agent.get(ctx.link, fn db -> HostRuns.get(db, "mac", &1) end)

    take = fn run ->
      asked = row.(run)
      [] = written(ctx.link, &HostRuns.take_folder(&1, asked))
      row.(run).folder
    end

    assert [take.("r1"), take.("r2"), take.("r1")] == [1, 2, 1]
    fact(ctx, "run_over", "r1")
    assert take.("r3") == 1
    # Another agent has folders of its own, and a run that is over takes none.
    fact = %{agent: "other", kind: "run", fence: 2, age: 0, body: body("r4")}
    apply_fact(ctx, fact)
    assert take.("r4") == 1
    fact(ctx, "run", "r5")
    fact(ctx, "run_over", "r5")
    assert take.("r5") == nil
    held = &Agent.get(ctx.link, fn db -> HostRuns.folder_held?(db, &1, &2) end)
    assert [held.("app-fix", 2), held.("app-fix", 3), held.("other", 2)] == [true, false, false]
  end

  @tag :first_table
  test "a store that the first build with the table made is read, and its open run goes on",
       ctx do
    row = fn -> Agent.get(ctx.link, &HostRuns.get(&1, "mac", "r1")) end
    assert %{state: "open", folder: nil} = asked = row.()
    start(ctx)
    granted("r1")
    assert written(ctx.link, &HostRuns.take_folder(&1, asked)) == []
    assert %{folder: 1} = row.()

    # The columns that later builds added take what a run brings now.
    assert HostRuns.back(row.()) == []
    fact(ctx, "run", "r2", %{"commit" => String.duplicate("a", 40), "fetch" => "a.txt\nout/x"})

    assert HostRuns.back(Agent.get(ctx.link, &HostRuns.get(&1, "mac", "r2"))) == [
             "a.txt",
             "out/x"
           ]
  end

  test "the folders of an agent that is over go at the start and at each look, but one that a run holds",
       ctx do
    fact(ctx, "run", "r1")
    row = Agent.get(ctx.link, &HostRuns.get(&1, "mac", "r1"))
    written(ctx.link, &HostRuns.take_folder(&1, row))
    dir = ctx.asker[:folders].at.dir
    path = &Path.join([dir, &1, &2])

    for {agent, n} <- [{"app-fix", "1"}, {"app-fix", "2"}, {"lives", "1"}],
        do: File.mkdir_p!(path.(agent, n))

    here = fn ->
      for f <- Path.wildcard(dir <> "/*/*"), do: Path.relative_to(f, dir)
    end

    gone = fn left ->
      await(fn -> if here.() == left, do: {:ok, left}, else: {:left, here.()} end)
    end

    folders = %{ctx.asker[:folders] | over: fn -> {:ok, &(&1 != "lives")} end}
    ctx = %{ctx | asker: Keyword.merge(ctx.asker, folders: folders, sweep: 50)}
    start(ctx)
    assert {:ok, _} = gone.(["app-fix/1", "lives/1"])
    fact(ctx, "run_over", "r1")
    assert {:ok, _} = gone.(["lives/1"])
  end

  test "a timeout over the bound is refused, and takes no lease", ctx do
    fact(ctx, "run", "r1", %{"timeout" => Runs.max_timeout() + 1})
    start(ctx)
    assert_receive {:order, "r1", "refused bad_timeout -"}, scaled(5_000)
    assert Scheduler.leases(Process.whereis(name(self()))) == []

    for bad <- [%{"timeout" => 0}, %{"timeout" => "9"}, %{"data" => "a\nb"}, %{"data" => 7}] do
      fact = %{agent: "app-fix", kind: "run", fence: 2, age: 0, body: Map.merge(body("r2"), bad)}
      assert apply_fact(ctx, fact) == {:refused, {:bad_fact, "run"}}
    end
  end

  test "a row goes after its end, and an open one never does", ctx do
    fact(ctx, "run", "r1")
    fact(ctx, "run", "r2")
    fact(ctx, "run_over", "r2")
    HostRuns.sweep(ctx.db, 60_000)
    assert %{state: "over"} = HostRuns.get(ctx.db, "mac", "r2")
    HostRuns.sweep(ctx.db, -1)
    assert HostRuns.get(ctx.db, "mac", "r2") == nil
    assert %{state: "open"} = HostRuns.get(ctx.db, "mac", "r1")
  end

  defp apply_fact(ctx, fact), do: Agent.get(ctx.link, &HostRuns.apply_fact(&1, "mac", 2, fact))

  defp body(run) do
    %{"run" => run, "pid" => "42", "start" => "Mon", "class" => "heavy"}
    |> Map.merge(%{"command" => "mix test", "place" => nil, "wait" => 60_000})
  end
end
