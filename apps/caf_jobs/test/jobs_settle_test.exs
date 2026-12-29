defmodule CodingAgentFramework.JobsSettleTest do
  # The ends that `Jobs` reads late, hands on once and keeps.
  # `CodingAgentFramework.JobsSetup` says what is real and what a stand-in,
  # and how a test is named.
  use ExUnit.Case, async: true

  import CodingAgentFramework.JobsSetup
  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Copies, Jobs}

  @subject_cut_timeout 500
  @subject_dropped_timeout 1_000

  setup {CodingAgentFramework.JobsSetup, :hosts}

  describe "run history (F-369)" do
    test "a run with a history key writes one row at its end; past N per key and host the oldest go",
         c do
      stop_supervised!(Jobs)
      jobs = start_supervised!({Jobs, c.opts ++ [history_keep: 2]})
      c = %{c | jobs: jobs}
      suite = [history: "^mix test"]

      assert {:ok, %{exit: 0}} = run(c, "h1", "test", ~w(exit 0), suite)
      assert [row] = Jobs.history(jobs, "^mix test")
      assert %{key: "^mix test", host: "test", job: "h1", ended: "exited", code: 0} = row
      assert is_integer(row.duration) and row.duration >= 0
      assert is_integer(row.at)

      # A run with no key writes none; another key and another host keep rows of their own.
      assert {:ok, %{exit: 0}} = run(c, "h0", "test", ~w(exit 0))
      assert {:ok, %{exit: 0}} = run(c, "hb", "box", ~w(exit 0), suite)
      assert {:ok, %{exit: 0}} = run(c, "hk", "test", ~w(exit 0), history: "lint")

      assert {:ok, %{exit: 3}} = run(c, "h2", "test", ~w(exit 3), suite)
      assert {:ok, %{exit: 0}} = run(c, "h3", "test", ~w(exit 0), suite)

      assert [{"box", "hb", 0}, {"test", "h2", 3}, {"test", "h3", 0}] ==
               jobs
               |> Jobs.history("^mix test")
               |> Enum.map(&{&1.host, &1.job, &1.code})
               |> Enum.sort()

      assert [%{job: "hk"}] = Jobs.history(jobs, "lint")
    end

    test "a timeout is a row with no code; an end read late writes none", c do
      assert {:unknown, {:timeout, _}} =
               run(c, "ht", "box", ["wait"], timeout: @subject_cut_timeout, history: "suite")

      assert [%{job: "ht", ended: "timedout", code: nil}] = Jobs.history(c.jobs, "suite")

      task =
        Task.async(fn ->
          run(c, "hd", "box", ["wait"], timeout: @subject_dropped_timeout, history: "suite")
        end)

      {:ok, _} = pid(c, 2)
      File.write!(Path.join(c.dir, "down"), "")
      assert {:unknown, :dropped} = Task.await(task, scaled(15_000))
      File.rm!(Path.join(c.dir, "down"))
      assert {:ok, %{job: "hd", end: {:unknown, :timeout}}} = late(c.jobs)
      assert [%{job: "ht"}] = Jobs.history(c.jobs, "suite")
    end

    test "a key that is not a name is refused before any row", c do
      assert {:refused, {:bad, :history}} = run(c, "hx", "test", ~w(exit 0), history: "")
      assert {:refused, {:bad, :history}} = run(c, "hy", "test", ~w(exit 0), history: :suite)
      assert row(c, "hx") == nil
    end
  end

  test "JobSettles: a restart ends the call, and the job's row is still settled and handed on",
       c do
    task = Task.async(fn -> run(c, "jr", "box", ["wait"]) end)
    {:ok, _} = pid(c, 1)

    {:ok, _} =
      await(
        fn -> if Enum.any?(Jobs.rows(c.jobs), &(&1.state == "running")), do: {:ok, 1} end,
        scaled(5_000)
      )

    stop_supervised!(Jobs)
    Task.shutdown(task, :brutal_kill)
    File.write!(Path.join(c.dir, "fifo"), "4\n")
    {:ok, _} = read_when(Path.join(c.dir, "box/jobs/jr.exit"), "4\n", scaled(5_000))
    jobs = start_supervised!({Jobs, c.opts})

    assert {:ok, %{job: "jr", end: {:exit, 4}, fetch: :not_fetched}} = late(jobs)
    assert {:ok, %{state: "exited", code: 4, late: "told"}} = settled_as(jobs, "jr", "exited")
    no_second(jobs)
  end

  test "JobSettles: an exit file read empty reads unknown, never raises, and is read again",
       c do
    task = Task.async(fn -> run(c, "je", "box", ["wait"]) end)
    {:ok, _} = pid(c, 1)

    {:ok, _} =
      await(
        fn -> if Enum.any?(Jobs.rows(c.jobs), &(&1.state == "running")), do: {:ok, 1} end,
        scaled(5_000)
      )

    stop_supervised!(Jobs)
    Task.shutdown(task, :brutal_kill)
    exit = Path.join(c.dir, "box/jobs/je.exit")
    File.write!(Path.join(c.dir, "fifo"), "6\n")
    {:ok, _} = read_when(exit, "6\n", scaled(5_000))
    # The wrapper moves a whole file into place; an empty one stands in for a cut write.
    File.write!(exit, "")
    jobs = start_supervised!({Jobs, c.opts})

    assert {:unknown, _} = Jobs.settle(jobs, "je")
    assert %{state: "running"} = Enum.find(Jobs.rows(jobs), &(&1.id == "je"))
    File.write!(exit, "6\n")

    # `Jobs`' own settle, queued at its start, may write the end first; this one is then refused.
    case Jobs.settle(jobs, "je") do
      {:ok, row} -> assert %{state: "exited", code: 6} = row
      refused -> assert refused == {:refused, {:ended, "exited"}}
    end

    assert %{state: "exited", code: 6} = Enum.find(Jobs.rows(jobs), &(&1.id == "je"))
  end

  test "JobSettles: a late end the app could not store stays owed, and is handed again at a cue",
       c do
    task = Task.async(fn -> run(c, "jk", "box", ["wait"]) end)
    {:ok, _} = pid(c, 1)

    {:ok, _} =
      await(
        fn -> if Enum.any?(Jobs.rows(c.jobs), &(&1.state == "running")), do: {:ok, 1} end,
        scaled(5_000)
      )

    stop_supervised!(Jobs)
    Task.shutdown(task, :brutal_kill)
    File.write!(Path.join(c.dir, "fifo"), "5\n")
    {:ok, _} = read_when(Path.join(c.dir, "box/jobs/jk.exit"), "5\n", scaled(5_000))
    File.write!(Path.join(c.dir, "unknown-once"), "")
    jobs = start_supervised!({Jobs, c.opts})

    # The first hand-on gets unknown, so the row stays owed and is handed again at a cue; the
    # second is stored, and the row is told. (A cue may already have come between the two.)
    assert {:ok, %{job: "jk", end: {:exit, 5}}} = late(jobs)
    assert {:ok, %{job: "jk", end: {:exit, 5}}} = late(jobs)
    state_of(jobs)
    assert %{state: "exited", late: "told"} = Enum.find(Jobs.rows(jobs), &(&1.id == "jk"))
    no_second(jobs)
  end

  # A restart ends the fetch's call before it removes its temporary folder; the stand-in for
  # that is the folder left under the worktree of a row whose job had ended.
  test "JobSettles: a restart leaves no fetch folder under a row's worktree, and no other", c do
    assert {:ok, %{exit: 0}} = run(c, "jw", "test", ~w(exit 0))
    stop_supervised!(Jobs)

    other = Path.join(c.dir, "other-wt")
    inside = [".caf-fetch-12345/part", ".caf-fetch-7/d/x"]
    keep = [".caf-fetch-x/y", "sub/.caf-fetch-3/z", "caf-fetch-4/z", "a.txt"]

    for f <- inside ++ keep, do: write_whole_in(c.wt, f)
    write_whole_in(other, ".caf-fetch-9/z")

    jobs = start_supervised!({Jobs, c.opts})
    state_of(jobs)

    assert Path.wildcard(Path.join(c.wt, ".caf-fetch-[0-9]*"), match_dot: true) == []
    for f <- keep, do: assert(File.exists?(Path.join(c.wt, f)))
    assert File.exists?(Path.join(other, ".caf-fetch-9/z"))
  end

  test "JobSettles: a row left asked is handed on once as interrupted, across two restarts", c do
    stop_supervised!(Jobs)
    {:ok, db} = Jobs.Table.open(Path.join(c.opts[:dir], "jobs.db"))

    :ok =
      Jobs.Table.put(db, %{
        id: "ja",
        host: "test",
        project: "p",
        name: "w",
        state: "asked",
        worktree: c.wt
      })

    jobs = start_supervised!({Jobs, c.opts})
    assert {:ok, %{job: "ja", end: {:refused, :interrupted}, fetch: :not_fetched}} = late(jobs)
    assert %{state: "interrupted", late: "told"} = Enum.find(Jobs.rows(jobs), &(&1.id == "ja"))
    assert File.ls!(Path.join(c.dir, "pids")) == []
    no_second(jobs)

    stop_supervised!(Jobs)
    jobs = start_supervised!({Jobs, c.opts})
    no_second(jobs)
    assert %{state: "interrupted", late: "told"} = Enum.find(Jobs.rows(jobs), &(&1.id == "ja"))
  end

  # No part cues `Jobs`: an end owed is handed again on its own interval, and each write of a
  # row is announced on `jobs`.
  test "JobSettles: on its interval an owed end is handed again with no cue, and each write cues",
       c do
    stop_supervised!(Jobs)
    {:ok, db} = Jobs.Table.open(Path.join(c.opts[:dir], "jobs.db"))
    row = %{id: "ji", host: "test", project: "p", name: "w", state: "exited", code: 4}
    :ok = Jobs.Table.put(db, Map.merge(row, %{late: "owed", worktree: c.wt}))
    File.write!(Path.join(c.dir, "unknown-once"), "")
    test = self()
    start_supervised!({Jobs, c.opts ++ [interval: 50, notify: &send(test, {:cue, &1})]})

    assert_receive {:late, %{job: "ji", end: {:exit, 4}}}
    assert_receive {:late, %{job: "ji", end: {:exit, 4}}}
    assert_receive {:cue, %{topic: "jobs", ids: ["ji"]}}
    {:ok, _} = await(fn -> ok_told(db, "ji") end, scaled(5_000))
  end

  # A start writes the rows the stop cut. Each is cued as it is then: the `Tracker` reads only
  # the rows a cue names, so no other job's cue shows them (F-905).
  test "a start cues each row it marks owed", c do
    stop_supervised!(Jobs)
    {:ok, db} = Jobs.Table.open(Path.join(c.opts[:dir], "jobs.db"))
    row = %{id: "jr", host: "test", project: "p", name: "w", state: "running", worktree: c.wt}
    :ok = Jobs.Table.put(db, row)
    test = self()
    notify = fn cue -> send(test, {:cue, cue, Jobs.Table.get(db, "jr")}) end
    start_supervised!({Jobs, c.opts ++ [notify: notify]})

    assert_receive {:cue, first, seen}, scaled(5_000)
    assert %{topic: "jobs", ids: ["jr"]} = first
    assert %{state: "running", late: "owed"} = seen
  end

  test "a start's own writes are cued first, then every row by one cue with no ids", c do
    stop_supervised!(Jobs)
    {:ok, db} = Jobs.Table.open(Path.join(c.opts[:dir], "jobs.db"))

    for n <- 1..5 do
      row = %{id: "js#{n}", host: "test", project: "p", name: "w", state: "running"}
      :ok = Jobs.Table.put(db, Map.put(row, :worktree, c.wt))
    end

    test = self()
    pid = start_supervised!({Jobs, c.opts ++ [notify: &send(test, {:cue, &1})]})
    state_of(pid)
    marked = for _ <- 1..5, do: assert_receive({:cue, %{ids: [_]}})
    assert Enum.sort(for {:cue, %{ids: [id]}} <- marked, do: id) == ~w(js1 js2 js3 js4 js5)
    whole = %{topic: "jobs"}
    assert_received {:cue, ^whole}
    refute_received {:cue, ^whole}
  end

  # F-760, `Copy.tla`'s `GiveBackKept`: a store from before F-746 holds turns marked `starting`
  # for rows that never started. At its start, once its rows are settled, `Jobs` gives back the
  # turn of a row of its own that owes nothing, and leaves every other one.
  test "GiveBackKept: at its start Jobs gives back a kept turn whose row owes nothing", c do
    stop_supervised!(Jobs)
    {:ok, jobs_db} = Jobs.Table.open(Path.join(c.opts[:dir], "jobs.db"))
    {:ok, copies_db} = Copies.Table.open(Path.join([c.dir, "copies", "copies.db"]))
    row = %{host: "test", project: "p", name: "w", worktree: c.wt}

    for {id, state, late} <- [{"k1", "interrupted", "told"}, {"k2", "starting", nil}],
        do: :ok = Jobs.Table.put(jobs_db, Map.merge(row, %{id: id, state: state, late: late}))

    :ok = Jobs.Table.put(jobs_db, Map.merge(row, %{id: "k5", state: "refused", late: "told"}))
    until = System.os_time(:millisecond) + 600_000

    # w1 owes nothing; w2's row is owed; w3's holder has no row; w4 is a service's; w5 is a cut
    # sync's, which keeps its `until`.
    for {name, holder, state} <- [
          {"w1", "k1", "starting"},
          {"w2", "k2", "starting"},
          {"w3", "k3", "starting"},
          {"w4", "service:x", "starting"},
          {"w5", "k5", "cut"}
        ] do
      fields = %{holder: holder, state: state, until: if(state == "cut", do: until)}
      :ok = Copies.Table.put(copies_db, {"box", "p", name}, fields)
    end

    log =
      CodingAgentFramework.TestLog.capture_log(fn ->
        # The give-back runs before the start answers any call.
        state_of(start_supervised!({Jobs, c.opts}))
      end)

    turns = Map.new(Copies.turns(c.opts[:copies]), &{&1.name, &1})
    assert %{state: "free", holder: nil} = turns["w1"]
    assert %{state: "starting", holder: "k2"} = turns["w2"]
    assert %{state: "starting", holder: "k3"} = turns["w3"]
    assert %{state: "starting", holder: "service:x"} = turns["w4"]
    assert %{state: "cut", holder: "k5", until: ^until} = turns["w5"]
    assert log =~ "Jobs: gave back the turn of box:p/w1 kept for k1, settled"
    assert log =~ ~s(Jobs: left the starting turn of box:p/w2 for k2: {:owed, "starting", "owed"})
    assert log =~ "Jobs: left the starting turn of box:p/w3 for k3: :no_row"
    refute log =~ "service:x"
    refute log =~ "box:p/w5"
  end

  defp ok_told(db, id),
    do: if(match?(%{late: "told"}, Jobs.Table.get(db, id)), do: {:ok, id})

  test "JobSettles: a file made before the worktree column gains it on open", c do
    path = Path.join(c.dir, "old.db")
    {:ok, db} = Exqlite.Sqlite3.open(path)

    :ok =
      Exqlite.Sqlite3.execute(db, """
      CREATE TABLE jobs (id TEXT PRIMARY KEY, host TEXT NOT NULL, project TEXT NOT NULL,
        name TEXT NOT NULL, state TEXT NOT NULL, code INTEGER, start_until INTEGER,
        deadline INTEGER, late TEXT);
      INSERT INTO jobs (id, host, project, name, state) VALUES ('jo', 'h', 'p', 'n', 'exited');
      """)

    Exqlite.Sqlite3.close(db)
    {:ok, db} = Jobs.Table.open(path)
    assert %{id: "jo", worktree: nil} = Jobs.Table.get(db, "jo")
    assert {:ok, _} = Jobs.Table.open(path)
  end

  describe "a busy store (F-469)" do
    # Another connection holds the jobs file's write lock past `Store.busy_bound/0`: a cue's
    # settle and an interval's tick are skipped and counted, `Jobs` lives on, a call answers
    # `store_busy`, and the next cue hands the late end on and writes it told.
    test "a cue's settle and a tick are skipped, a call answers store_busy, the next cue settles",
         c do
      stop_supervised!(Jobs)
      path = Path.join(c.opts[:dir], "jobs.db")
      {:ok, db} = Jobs.Table.open(path)
      # An end already written, whose hand-on a crash cut: the settle hands it on and writes it.
      row = %{id: "jl", host: "test", project: "p", name: "w", worktree: c.wt, start_until: 0}
      :ok = Jobs.Table.put(db, Map.merge(row, %{state: "lost", late: "owed"}))
      Exqlite.Sqlite3.close(db)
      # The start's own settle hands it on; it is owed again for the cue under the hold.
      jobs = start_supervised!({Jobs, c.opts ++ [interval: 60_000]})
      assert_receive {:late, %{job: "jl"}}, scaled(10_000)
      state_of(jobs)
      {:ok, db} = Jobs.Table.open(path)
      :ok = Jobs.Table.put(db, %{Jobs.Table.get(db, "jl") | late: "owed"})
      Exqlite.Sqlite3.close(db)

      {:ok, held} = await(fn -> CodingAgentFramework.Store.hold(path) end)

      skips =
        skips_of(jobs, "Jobs", fn ->
          Jobs.cue(jobs, %{topic: :host})
          assert %{busy: %{skipped: 1, streak: 1}} = :sys.get_state(jobs, scaled(30_000))
          send(jobs, :tick)
          assert %{busy: %{skipped: 2, streak: 2}} = :sys.get_state(jobs, scaled(30_000))
        end)

      assert skips == 1
      assert {:unknown, :store_busy} = run(%{c | jobs: jobs}, "jx", "test", ~w(exit 0))

      :ok = CodingAgentFramework.Store.let_go(held)
      # Each skipped settle told the app before its write met the lock: a late end is handed on
      # at least once, as after a crash.
      Jobs.cue(jobs, %{topic: :host})
      assert %{busy: %{skipped: 2, streak: 0}} = :sys.get_state(jobs, scaled(30_000))
      assert %{late: "told"} = row(%{c | jobs: jobs}, "jl")
    end

    # F-810: the lock is held through the start. The start's settle is skipped and counted, and
    # so is the first `:tick`, which `Reader.loop/1` sends at once with an interval: it is in the
    # mailbox before the state read. `Jobs` lives on; once the lock is gone, a cue hands the
    # late end on and writes it told.
    test "the start's settle meets a busy store, is skipped, and the next cue settles", c do
      stop_supervised!(Jobs)
      path = Path.join(c.opts[:dir], "jobs.db")
      {:ok, db} = Jobs.Table.open(path)
      row = %{id: "js", host: "test", project: "p", name: "w", worktree: c.wt, start_until: 0}
      :ok = Jobs.Table.put(db, Map.merge(row, %{state: "lost", late: "owed"}))
      Exqlite.Sqlite3.close(db)
      {:ok, held} = await(fn -> CodingAgentFramework.Store.hold(path) end, scaled(10_000))

      {jobs, log} =
        CodingAgentFramework.TestLog.with_log(fn ->
          jobs = start_supervised!({Jobs, c.opts ++ [interval: 60_000]})
          assert %{busy: %{skipped: 2, streak: 2}} = :sys.get_state(jobs, scaled(30_000))
          jobs
        end)

      assert log =~ "Jobs skipped a tick"
      assert %{late: "owed"} = row(%{c | jobs: jobs}, "js")
      :ok = CodingAgentFramework.Store.let_go(held)
      Jobs.cue(jobs, %{topic: :host})
      assert_receive {:late, %{job: "js"}}, scaled(10_000)
      assert %{busy: %{streak: 0}} = :sys.get_state(jobs, scaled(30_000))
      assert %{late: "told"} = row(%{c | jobs: jobs}, "js")
    end

    # F-810: the marks are a guarded step of their own. Two earlier `asked` rows: the start marks
    # both, hands the first one's end on and writes it told, then the second one's told write
    # meets a trigger that aborts it with SQLite's busy text. The settle goes back, the marks do
    # not. The first `:tick` (`Reader.loop/1` sends it at once) settles again and meets the same
    # trigger: the second is handed on once per pass, the first only once. After the trigger,
    # the next cue hands on only the second, and the first still reads told.
    test "a busy write after the marks keeps them: an end handed on is not handed on again", c do
      stop_supervised!(Jobs)
      path = Path.join(c.opts[:dir], "jobs.db")
      {:ok, db} = Jobs.Table.open(path)
      row = %{host: "test", project: "p", name: "w", worktree: c.wt, start_until: 0}

      for id <- ["r1", "r2"],
          do: :ok = Jobs.Table.put(db, Map.merge(row, %{id: id, state: "asked"}))

      CodingAgentFramework.Store.query(
        db,
        "CREATE TRIGGER cut BEFORE INSERT ON jobs WHEN NEW.id = 'r2' AND NEW.late = 'told' " <>
          "BEGIN SELECT RAISE(ABORT, 'database is locked'); END",
        []
      )

      {jobs, _log} =
        CodingAgentFramework.TestLog.with_log(fn ->
          jobs = start_supervised!({Jobs, c.opts ++ [interval: 60_000]})
          assert %{marks: [], busy: %{streak: 2}} = :sys.get_state(jobs, scaled(30_000))
          jobs
        end)

      assert_received {:late, %{job: "r1"}}
      assert_received {:late, %{job: "r2"}}
      assert_received {:late, %{job: "r2"}}
      refute_received {:late, _}
      CodingAgentFramework.Store.query(db, "DROP TRIGGER cut", [])
      Exqlite.Sqlite3.close(db)
      Jobs.cue(jobs, %{topic: :host})
      assert_receive {:late, %{job: "r2"}}, scaled(10_000)
      assert %{busy: %{streak: 0}} = :sys.get_state(jobs, scaled(30_000))
      refute_received {:late, %{job: "r1"}}
      c = %{c | jobs: jobs}
      assert %{state: "interrupted", late: "told"} = row(c, "r1")
      assert %{late: "told"} = row(c, "r2")
    end

    # F-920, LostJob.tla's `LostIsGiven`: what a restart finds of a run whose job was lost. The
    # request not sent ends with the restart, so the lost job is the run's end; a newer job that
    # was sent holds the end itself.
    test "a restart gives a run whose job was lost its one end", c do
      stop_supervised!(Jobs)
      {:ok, db} = Jobs.Table.open(Path.join(c.opts[:dir], "jobs.db"))
      base = %{host: "test", project: "p", name: "w", worktree: c.wt, late: "owed"}
      sent = Map.merge(base, %{began: 1, start_until: 0})
      lost = Map.merge(sent, %{state: "lost", lease: 1})
      :ok = Jobs.Table.put(db, Map.merge(lost, %{id: "qa", run: "q"}))
      asked = %{id: "qb", run: "q", state: "asked", late: nil}
      :ok = Jobs.Table.put(db, Map.merge(base, asked))
      passed = %{id: "sa", run: "s", stale: 2, late: "stale"}
      :ok = Jobs.Table.put(db, Map.merge(lost, passed))
      newer = %{id: "sb", run: "s", state: "exited", code: 0, lease: 2}
      :ok = Jobs.Table.put(db, Map.merge(sent, newer))
      Exqlite.Sqlite3.close(db)

      jobs = start_supervised!({Jobs, c.opts})
      ends = for _ <- 1..3, {:ok, late} = late(jobs), do: {late.job, late.end}

      assert Enum.sort(ends) ==
               [
                 {"qa", {:unknown, :no_exit}},
                 {"qb", {:refused, :interrupted}},
                 {"sb", {:exit, 0}}
               ]

      assert {:ok, %{id: "qa"}} = Jobs.result(jobs, "q")
      assert {:ok, %{id: "sb"}} = Jobs.result(jobs, "s")
      no_second(jobs)
    end

    # F-810: the lock is held through a restart. `Jobs` starts, as its start no longer writes
    # the rows the restart ended. An earlier start's `asked` row reads `asked`, and a call that
    # writes answers `store_busy`, until the lock is gone; then a cue marks it interrupted.
    test "an earlier start's asked row is marked interrupted once the lock is gone", c do
      stop_supervised!(Jobs)
      path = Path.join(c.opts[:dir], "jobs.db")
      {:ok, db} = Jobs.Table.open(path)
      row = %{id: "ja", host: "test", project: "p", name: "w", worktree: c.wt, start_until: 0}
      :ok = Jobs.Table.put(db, Map.put(row, :state, "asked"))
      Exqlite.Sqlite3.close(db)
      {:ok, held} = await(fn -> CodingAgentFramework.Store.hold(path) end, scaled(10_000))

      {jobs, log} =
        CodingAgentFramework.TestLog.with_log(fn ->
          jobs = start_supervised!({Jobs, c.opts ++ [interval: 60_000]})

          assert %{marks: [%{id: "ja", state: "interrupted"}]} =
                   :sys.get_state(jobs, scaled(30_000))

          jobs
        end)

      assert log =~ "Jobs skipped a tick"
      c = %{c | jobs: jobs}
      assert %{state: "asked", late: nil} = row(c, "ja")
      assert {:unknown, :store_busy} = run(c, "jx", "test", ~w(exit 0))
      :ok = CodingAgentFramework.Store.let_go(held)

      marked = fn ->
        with %{state: "interrupted", late: late} = r when late in ~w(owed told) <- row(c, "ja"),
             do: {:ok, r}
      end

      assert {:ok, _} =
               await_cued(jobs, fn -> Jobs.cue(jobs, %{topic: :host}) end, marked, scaled(15_000))
    end
  end

  defp write_whole_in(root, file) do
    path = Path.join(root, file)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "x")
  end
end
