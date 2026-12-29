defmodule CodingAgentFramework.RegistryTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias CodingAgentFramework.{Registry, SessionFiles, Shell, Store, TestHost}
  alias CodingAgentFramework.Registry.{SessionFile, Table}

  @subject_slow_ps 300

  doctest CodingAgentFramework.Registry
  doctest CodingAgentFramework.Registry.SessionFile
  doctest CodingAgentFramework.Registry.Table

  defp start(dir, opts \\ []) do
    File.mkdir_p!(Path.join(dir, "sessions"))
    me = self()

    opts =
      Keyword.merge(
        [
          programs: TestHost.programs(),
          accounts: %{"a" => dir},
          db: Path.join(dir, "registry.db"),
          notify: &send(me, {:cue, &1})
        ],
        opts
      )

    {:ok, reg} = Registry.start_link(opts)
    reg
  end

  defp put(dir, file, content),
    do: File.write!(Path.join([dir, "sessions", file]), content)

  defp lstart(pid) do
    {out, 0} =
      System.cmd(TestHost.program!(:ps), ["-o", "lstart=", "-p", "#{pid}"],
        env: [{"LC_ALL", "C"}, {"TZ", "UTC"}]
      )

    String.trim(out)
  end

  defp by_file(reg) do
    {:ok, %{rows: rows}} = Registry.rows(reg, "a")
    Map.new(rows, &{&1.file, &1})
  end

  describe "reading" do
    test "a missing sessions directory is a read with no rows, after :unread" do
      dir = TestHost.test_dir()

      {:ok, reg} =
        Registry.start_link(
          programs: TestHost.programs(),
          accounts: %{"a" => dir},
          db: Path.join(dir, "r.db")
        )

      assert Registry.rows(reg, "a") == :unread
      assert {:ok, %{files: 0, problems: 0, ids: []}} = Registry.read(reg)
      assert {:ok, %{rows: [], files: 0}} = Registry.rows(reg, "a")
    end

    test "liveness by pid and start time: live, replaced, gone" do
      dir = TestHost.test_dir()
      reg = start(dir)
      me = String.to_integer(System.pid())
      # A pid that has exited and been reaped once the run returns. A port's own pid could not be
      # read when the program exited before `Port.info/2`.
      {:ok, %{status: 0, output: out}} =
        Shell.run(TestHost.host(), TestHost.program!(:sh), ["-c", "echo $$"],
          timeout: TestHost.scaled(5_000)
        )

      gone = String.to_integer(String.trim(out))

      put(dir, "1.json", JSON.encode!(%{pid: me, sessionId: "live", procStart: lstart(me)}))

      put(
        dir,
        "2.json",
        JSON.encode!(%{pid: me, sessionId: "reused", procStart: "Thu Jan  1 00:00:00 1970"})
      )

      put(dir, "3.json", JSON.encode!(%{pid: gone, sessionId: "gone", procStart: "x"}))
      put(dir, "4.json", JSON.encode!(%{pid: me, sessionId: "no start"}))

      assert {:ok, %{files: 4}} = Registry.read(reg)
      rows = by_file(reg)
      assert rows["1.json"].alive == :live
      assert rows["2.json"].alive == :replaced
      assert rows["3.json"].alive == :gone
      assert rows["4.json"].alive == :unknown
    end

    # F-177: for a caller with no Registry of those directories, such as `bin/caf-import`.
    test "running/3 reads directories' session files once, each pid by its start time" do
      dir = TestHost.test_dir()
      [a, b, c] = for n <- ~w(a b c), do: Path.join(dir, n)
      for d <- [a, b, c], do: File.mkdir_p!(Path.join(d, "sessions"))
      me = String.to_integer(System.pid())

      {:ok, %{status: 0, output: out}} =
        Shell.run(TestHost.host(), TestHost.program!(:sh), ["-c", "echo $$"],
          timeout: TestHost.scaled(5_000)
        )

      gone = String.to_integer(String.trim(out))
      put(a, "1.json", JSON.encode!(%{pid: me, sessionId: "live", procStart: lstart(me)}))
      # Half written: its name still names the process, with no start time.
      put(b, "#{me}.json", ~s({"pid": #{me}, "sess))
      old = "Thu Jan  1 00:00:00 1970"
      put(c, "2.json", JSON.encode!(%{pid: me, sessionId: "reused", procStart: old}))
      put(c, "3.json", JSON.encode!(%{pid: gone, sessionId: "gone", procStart: old}))
      programs = TestHost.programs()

      assert {:ok, %{live: [^me], unknown: []}} = Registry.running(programs, [a, b])
      assert {:ok, %{live: [], unknown: [^me]}} = Registry.running(programs, [b])

      assert {:ok, %{live: [], unknown: []}} =
               Registry.running(programs, [c, Path.join(dir, "none")])

      assert {:refused, {:no_program, [:ps]}} =
               Registry.running(%{programs | paths: Map.delete(programs.paths, :ps)}, [a])
    end

    test "a ps that fails, or does not answer in time, answers unknown, not gone" do
      dir = TestHost.test_dir()
      failing = Path.join(dir, "ps-fails")
      sh = TestHost.program!(:sh)
      File.write!(failing, "#!#{sh}\necho 'ps: cannot read' >&2\nexit 1\n")
      slow = Path.join(dir, "ps-slow")
      File.write!(slow, "#!#{sh}\nexec #{TestHost.program!(:sleep)} 5\n")
      Enum.each([failing, slow], &File.chmod!(&1, 0o755))
      me = String.to_integer(System.pid())

      for {ps, n} <- [{failing, 1}, {slow, 2}, {"/no/such/ps", 3}] do
        d = Path.join(dir, "#{n}")

        reg =
          start(d,
            programs: TestHost.programs(TestHost.host(), %{ps: ps}),
            timeout: @subject_slow_ps
          )

        put(d, "1.json", JSON.encode!(%{pid: me, sessionId: "s", procStart: lstart(me)}))
        assert {:ok, %{files: 1}} = Registry.read(reg)
        assert by_file(reg)["1.json"].alive == :unknown
      end
    end

    # F-850: sh's own `read` takes each file's bytes, as `cat` gave them before.
    test "files over several lines, with no last newline, a backslash, empty or unreadable" do
      dir = TestHost.test_dir()
      reg = start(dir)
      put(dir, "1.json", "{\n  \"pid\": 1,\n  \"sessionId\": \"s1\",\n  \"name\": \"one\"\n}\n\n")
      put(dir, "2.json", ~S({"pid":2,"sessionId":"s2","name":"a\\b \"c\" é"}))
      put(dir, "3.json", "")
      put(dir, "4.json", ~S({"pid":4,"sessionId":"s4"}))
      File.chmod!(Path.join(dir, "sessions/4.json"), 0o000)

      assert {:ok, %{files: 4, problems: 2}} = Registry.read(reg)
      files = by_file(reg)
      assert %{name: "one", session_id: "s1", problem: nil} = files["1.json"]
      assert %{name: ~S(a\b "c" é), problem: nil} = files["2.json"]
      assert %{problem: "not_json"} = files["3.json"]
      assert %{problem: "unreadable"} = files["4.json"]
    end

    test "a half-written file keeps the last good data and names the problem; a gone file is deleted" do
      dir = TestHost.test_dir()
      reg = start(dir)
      good = JSON.encode!(%{pid: 7, sessionId: "s7", name: "alpha", status: "busy", future: [1]})
      put(dir, "7.json", good)
      assert {:ok, %{ids: [id]}} = Registry.read(reg)
      assert_receive {:cue, %{ids: [^id]}}
      assert %{name: "alpha", problem: nil, extra: %{"future" => [1]}} = by_file(reg)["7.json"]

      put(dir, "7.json", binary_part(good, 0, 20))
      assert {:ok, %{problems: 1, ids: [^id]}} = Registry.read(reg)
      assert %{name: "alpha", session_id: "s7", problem: "not_json"} = by_file(reg)["7.json"]

      put(dir, "7.json", good)
      assert {:ok, %{problems: 0, ids: [^id]}} = Registry.read(reg)
      assert {:ok, %{ids: []}} = Registry.read(reg)

      File.rm!(Path.join(dir, "sessions/7.json"))
      assert {:ok, %{files: 0, ids: [^id]}} = Registry.read(reg)
      assert {:ok, %{rows: []}} = Registry.rows(reg, "a")
    end

    test "a restarted Registry resumes from its table; two accounts in one file stay apart" do
      dir = TestHost.test_dir()
      reg = start(dir)
      put(dir, "7.json", JSON.encode!(%{pid: 7, sessionId: "s7"}))
      {:ok, _} = Registry.read(reg)
      GenServer.stop(reg)

      again = start(dir)
      assert {:ok, %{files: 1, rows: [%{session_id: "s7"}]}} = Registry.rows(again, "a")
      assert {:ok, %{ids: []}} = Registry.read(again)
      GenServer.stop(again)

      b = Path.join(dir, "b")
      File.mkdir_p!(b)
      both = start(dir, accounts: %{"a" => dir, "b" => b})
      assert Registry.rows(both, "b") == :unread
      assert {:ok, %{files: 1}} = Registry.read(both)
      assert {:ok, %{files: 0}} = Registry.rows(both, "b")
      assert {:ok, %{files: 1}} = Registry.rows(both, "a")
    end

    test "one Registry over every account: a session moved between accounts stays found" do
      dir = TestHost.test_dir()
      {a, b} = {Path.join(dir, "a"), Path.join(dir, "b")}
      Enum.each([a, b], &File.mkdir_p!(Path.join(&1, "sessions")))
      reg = start(dir, accounts: %{"a" => a, "b" => b})
      file = JSON.encode!(%{pid: 7, sessionId: "s7", name: "alpha"})
      put(a, "7.json", file)

      assert {:ok, %{files: 1, ids: [id]}} = Registry.read(reg)
      assert_receive {:cue, %{topic: "registry:test:a", ids: [^id]}}
      assert_receive {:cue, %{topic: "registry:test:b", ids: []}}

      # The move: the file leaves one account's directory and lands in the other's.
      File.rm!(Path.join([a, "sessions", "7.json"]))
      put(b, "7.json", file)

      assert {:ok, %{files: 1, ids: ids}} = Registry.read(reg)
      assert_receive {:cue, %{topic: "registry:test:a", ids: [^id]}}
      assert_receive {:cue, %{topic: "registry:test:b", ids: [moved]}}
      assert Enum.sort(ids) == Enum.sort([id, moved])
      assert {:ok, %{rows: []}} = Registry.rows(reg, "a")
      assert {:ok, %{rows: [%{name: "alpha", account: "b"}]}} = Registry.rows(reg, "b")
    end

    # F-281: a turn's end was read only at the interval, or at another part's read, so a tree
    # whose interval was long showed a main `working` well after its file read idle.
    test "a turn in flight is read again within follow, with no call, while each read is slow" do
      dir = TestHost.test_dir()
      me = String.to_integer(System.pid())
      session = fn status -> %{pid: me, sessionId: "s", procStart: lstart(me), status: status} end
      File.mkdir_p!(Path.join(dir, "sessions"))
      put(dir, "1.json", JSON.encode!(session.("busy")))
      # A loaded read: the files are taken at once, and its `ps` ends 300 ms later. The shell
      # starts no program to read a file (F-850), so `ps` is what can be slowed.
      slow = Path.join(dir, "slow-ps")
      [sh, ps, sleep] = Enum.map([:sh, :ps, :sleep], &TestHost.program!/1)
      File.write!(slow, "#!#{sh}\n#{ps} \"$@\"; s=$?; #{sleep} 0.3; exit $s\n")
      File.chmod!(slow, 0o755)
      programs = TestHost.programs(TestHost.host(), %{ps: slow})

      reg = start(dir, programs: programs, interval: 3_600_000, follow: 200)
      assert_receive {:cue, %{topic: "registry:test:a", ids: [id]}}
      assert %{status: "busy", alive: :live} = by_file(reg)["1.json"]

      # Written whole and renamed, as Claude Code writes it: no read sees half of it.
      tmp = Path.join(dir, "sessions/1.json.tmp")
      File.write!(tmp, JSON.encode!(session.("idle")))
      File.rename!(tmp, Path.join(dir, "sessions/1.json"))

      # Within `follow` and two slow reads (one may have begun just before the change), with
      # room for a loaded host; the interval alone would take an hour.
      assert_receive {:cue, %{topic: "registry:test:a", ids: [^id]}}, TestHost.scaled(10_000)
      assert %{status: "idle", alive: :live} = by_file(reg)["1.json"]
    end
  end

  describe "state rules, over generated session files" do
    property "parsing is total: every file is a row or a named problem" do
      check all({kind, bytes} <- SessionFiles.file()) do
        case {kind, SessionFile.parse(bytes)} do
          {:good, {:ok, %{problems: []}}} -> :ok
          {:odd, {:ok, %{problems: [{:wrong_type, _}]}}} -> :ok
          {:bad, {:malformed, _}} -> :ok
        end
      end
    end

    property "unknown keys are kept as data" do
      check all(map <- SessionFiles.good()) do
        {:ok, row} = SessionFile.parse(JSON.encode!(map))
        known = ~w(pid sessionId cwd name nameSource status version kind entrypoint procStart
                   startedAt statusUpdatedAt updatedAt)
        assert row.extra == Map.drop(map, known)
      end
    end

    # Its 15 runs read 3 times each, and a read runs one `ps` through `Shell`. The test took 5 to
    # 6.5 s on a quiet machine, and 11 to 95 s in 30 runs beside other tests (load average 16 to
    # 80), five of them past ExUnit's 60 s. Nearly all of it is those 45 reads (11 s of 11.6 s in
    # one run; the generated files take 0.15 s and the table reads 0.02 s), so a smaller generator
    # would save nothing and fewer runs would check less. The bound is raised to 5 minutes, three
    # times the longest run, and grows with the load as the suite's own timeout does (F-342).
    @tag timeout: TestHost.scaled(300_000)
    property "reads count and name every file, and each cue names only ids it wrote" do
      check all(
              gens <-
                list_of(map_of(integer(1..40), SessionFiles.file(), max_length: 8), length: 3),
              max_runs: 15
            ) do
        dir = TestHost.test_dir()
        reg = start(dir)
        assert Registry.rows(reg, "a") == :unread
        {:ok, db} = Table.open(Path.join(dir, "registry.db"))

        Enum.reduce(gens, {%{}, true}, fn files, {before, first} ->
          File.rm_rf!(Path.join(dir, "sessions"))
          File.mkdir_p!(Path.join(dir, "sessions"))
          Enum.each(files, fn {n, {_, bytes}} -> put(dir, "#{n}.json", bytes) end)

          bad = Enum.count(files, fn {_, {kind, _}} -> kind != :good end)
          assert {:ok, %{files: n, problems: ^bad, ids: ids}} = Registry.read(reg)
          assert n == map_size(files)

          {:ok, %{rows: rows}} = Registry.rows(reg, "a")

          assert Enum.sort(Enum.map(rows, & &1.file)) ==
                   Enum.sort(Enum.map(files, &"#{elem(&1, 0)}.json"))

          # Rows not named by the cue are exactly as they were before the read.
          now = Map.new(rows, &{&1.id, &1})
          for {id, row} <- before, id not in ids, do: assert(now[id] == row)
          for {id, _} <- now, not Map.has_key?(before, id), do: assert(id in ids)

          if ids != [] or first do
            assert_receive {:cue, cue}
            # A small map's atom keys come in the atoms' creation order, which depends on what
            # ran before in this VM; compare them sorted.
            assert Enum.sort(Map.keys(cue)) == [:ids, :topic] and cue.ids == ids
            assert Enum.all?(Table.rows_by_id(db, ids), &(&1.id in ids))
          else
            refute_received {:cue, _}
          end

          {now, false}
        end)

        GenServer.stop(reg)
      end
    end
  end

  # F-325: each read wrote its reads row, so an idle Registry took its file's write lock every
  # interval. `data_version` moves on another connection only when one commits.
  describe "a quiet read" do
    test "that changes nothing writes nothing after the first; a new file still writes" do
      dir = TestHost.test_dir()
      reg = start(dir)
      me = String.to_integer(System.pid())
      put(dir, "1.json", JSON.encode!(%{pid: me, sessionId: "one", procStart: lstart(me)}))
      assert {:ok, %{files: 1}} = Registry.read(reg)
      {:ok, db} = Table.open(Path.join(dir, "registry.db"))
      {:ok, %{read_at: at, rows: [row]}} = Registry.rows(reg, "a")

      version = version(db)
      for _ <- 1..20, do: assert({:ok, %{files: 1, ids: []}} = Registry.read(reg))
      assert version(db) == version
      assert {:ok, %{read_at: ^at, rows: [^row]}} = Registry.rows(reg, "a")

      put(dir, "2.json", JSON.encode!(%{pid: me, sessionId: "two", procStart: lstart(me)}))
      assert {:ok, %{files: 2, ids: [id]}} = Registry.read(reg)
      assert version(db) != version
      assert_receive {:cue, %{ids: [^id]}}
      assert [%{file: "2.json", session_id: "two"}] = Table.rows_by_id(db, [id])
      assert {:ok, %{files: 2}} = Table.last_read(db, row.host, "a")
    end

    test "whose counts changed writes them, with no row changed" do
      {:ok, db} = Table.open(Path.join(TestHost.test_dir(), "counts.db"))
      read = %{read_at: 1, files: 0, problems: 0}
      assert {:ok, %{first: true}} = Table.write(db, "h", "a", [], read)
      assert {:ok, %{ids: [], first: false}} = Table.write(db, "h", "a", [], %{read | read_at: 2})
      assert {:ok, %{read_at: 1}} = Table.last_read(db, "h", "a")
      assert {:ok, _} = Table.write(db, "h", "a", [], %{read | read_at: 3, problems: 1})
      assert {:ok, %{read_at: 3, problems: 1}} = Table.last_read(db, "h", "a")
      assert {:ok, _} = Table.write(db, "h", "a", [], %{read | read_at: 4, files: 1})
      assert {:ok, %{read_at: 4, files: 1, problems: 0}} = Table.last_read(db, "h", "a")
    end
  end

  defp version(db), do: CodingAgentFramework.Store.query(db, "PRAGMA data_version", [])

  describe "shared reads (F-847, RegistryRead.tla)" do
    # A `ps` that marks `took-<n>` (the read has taken the files: n counts the reads, one line
    # each in `began`), then holds while `hold` exists, until `release-<n>` does. Each read runs
    # one `ps` while a file names a pid. With `fail`, the read's sh fails as a shell does.
    defp gated(dir) do
      [ps, sh] = Enum.map(["gated-ps", "failing-sh"], &Path.join(dir, &1))
      [real_ps, real_sh] = Enum.map([:ps, :sh], &TestHost.program!/1)
      release = TestHost.shell_until_file("$d/release-$n")

      File.write!(ps, """
      #!#{real_sh}
      d='#{dir}'
      echo >> "$d/began"; n=0; while read -r _; do n=$((n + 1)); done < "$d/began"
      : > "$d/took-$n"
      if [ -e "$d/hold" ]; then #{release}; fi
      exec #{real_ps} "$@"
      """)

      File.write!(sh, "#!#{real_sh}\n[ -e '#{dir}/fail' ] && exit 3\nexec #{real_sh} \"$@\"\n")
      Enum.each([ps, sh], &File.chmod!(&1, 0o755))
      start(dir, programs: TestHost.programs(TestHost.host(), %{ps: ps, sh: sh}))
    end

    # Read n has taken the files.
    defp took(dir, n) do
      TestHost.await(fn ->
        if File.exists?(Path.join(dir, "took-#{n}")), do: {:ok, n}, else: {:not_yet, n}
      end)
    end

    defp waiting(reg, n) do
      TestHost.await(fn ->
        case TestHost.state_of(reg).waiting do
          calls when length(calls) == n -> {:ok, n}
          calls -> {:not_yet, length(calls)}
        end
      end)
    end

    # A call's answer. A read call ends by its own bound (`Registry.read/2`, 20 s); the wait is
    # longer and sized by the load (F-421), so the answer, not the wait, ends it.
    defp answer(task), do: Task.await(task, TestHost.scaled(25_000))

    defp release(dir, n), do: File.touch!(Path.join(dir, "release-#{n}"))
    defp session(status), do: JSON.encode!(%{pid: 1, sessionId: "s1", status: status})

    test "rows answers during a read; calls made then share one later read, its rows written first" do
      dir = TestHost.test_dir()
      reg = gated(dir)
      put(dir, "1.json", session("busy"))
      assert {:ok, %{files: 1}} = Registry.read(reg)
      File.touch!(Path.join(dir, "hold"))

      first = Task.async(fn -> Registry.read(reg) end)
      {:ok, 2} = took(dir, 2)
      assert %{"1.json" => %{status: "busy"}} = by_file(reg)

      # The change comes after read 2 took the files: only a read that began later holds it.
      put(dir, "1.json", session("idle"))
      db = Path.join(dir, "registry.db")

      sharers =
        for _ <- 1..2 do
          Task.async(fn ->
            {:ok, conn} = Table.open(db)
            answer = Registry.read(reg)
            {answer, Table.rows(conn, "test", "a")}
          end)
        end

      {:ok, 2} = waiting(reg, 2)
      release(dir, 2)
      assert {:ok, %{files: 1}} = answer(first)
      assert %{"1.json" => %{status: "busy"}} = by_file(reg)

      {:ok, 3} = took(dir, 3)
      assert Enum.map(sharers, &Task.yield(&1, 0)) == [nil, nil]
      release(dir, 3)

      for {answer, {:ok, %{rows: [row]}}} <- Enum.map(sharers, &answer/1) do
        assert {:ok, %{files: 1}} = answer
        assert row.status == "idle"
      end

      assert File.read!(Path.join(dir, "began")) == "\n\n\n"
    end

    test "a failed read answers each call it serves unknown, and the next read answers" do
      dir = TestHost.test_dir()
      reg = gated(dir)
      put(dir, "1.json", session("busy"))
      File.touch!(Path.join(dir, "hold"))

      first = Task.async(fn -> Registry.read(reg) end)
      {:ok, 1} = took(dir, 1)
      sharers = for _ <- 1..2, do: Task.async(fn -> Registry.read(reg) end)
      {:ok, 2} = waiting(reg, 2)
      File.touch!(Path.join(dir, "fail"))
      release(dir, 1)
      assert {:ok, %{files: 1}} = answer(first)
      assert [{:unknown, {:sh, 3, _}}, {:unknown, {:sh, 3, _}}] = Enum.map(sharers, &answer/1)

      File.rm!(Path.join(dir, "fail"))
      release(dir, 2)
      assert {:ok, %{files: 1}} = Registry.read(reg)
    end

    test "a crash of the reading process answers its calls unknown, and the Registry lives on" do
      dir = TestHost.test_dir()
      reg = gated(dir)
      put(dir, "1.json", session("busy"))
      File.touch!(Path.join(dir, "hold"))

      log =
        CodingAgentFramework.TestLog.capture_log(fn ->
          call = Task.async(fn -> Registry.read(reg) end)
          {:ok, 1} = took(dir, 1)
          %{reading: %{pid: reading}} = TestHost.state_of(reg)
          Process.exit(reading, :kill)
          assert answer(call) == {:unknown, {:read_down, :killed}}
        end)

      assert log =~ "Registry's read ended: :killed"
      release(dir, 1)
      release(dir, 2)
      assert {:ok, %{files: 1}} = Registry.read(reg)
    end

    test "a held read of one Registry holds no other in the same VM" do
      held = TestHost.test_dir()
      other = Path.join(held, "other")
      File.mkdir_p!(other)
      reg = gated(held)
      put(held, "1.json", session("busy"))
      File.touch!(Path.join(held, "hold"))
      call = Task.async(fn -> Registry.read(reg) end)
      {:ok, 1} = took(held, 1)

      free = start(other)
      put(other, "1.json", session("idle"))
      assert {:ok, %{files: 1}} = Registry.read(free)
      assert %{"1.json" => %{status: "idle"}} = by_file(free)

      release(held, 1)
      assert {:ok, %{files: 1}} = answer(call)
    end
  end

  describe "a busy store (F-469)" do
    # Another connection holds the file's write lock past `Store.busy_bound/0`, as a long
    # transaction under load did: the tick is skipped and counted, the part lives on, and the
    # next tick reads and writes as usual.
    test "a tick is skipped, a call answers store_busy, and the next tick runs" do
      dir = TestHost.test_dir()
      db = Path.join(dir, "registry.db")
      reg = start(dir, db: db, interval: 60_000)
      assert_receive {:cue, %{topic: "registry:test:a", ids: []}}, TestHost.scaled(10_000)
      put(dir, "1.json", JSON.encode!(%{pid: 1, sessionId: "s1"}))

      {:ok, held} = TestHost.await(fn -> Store.hold(db) end)

      # A tick's read ends in its own time (F-847), so each tick is sent once the last was counted.
      skipped = fn n ->
        TestHost.await(fn ->
          case TestHost.state_of(reg)[:busy] do
            %{skipped: ^n, streak: ^n} -> {:ok, n}
            other -> {:not_yet, other}
          end
        end)
      end

      {skips, log} =
        CodingAgentFramework.TestLog.with_log(fn ->
          TestHost.skips_of(reg, "Registry", fn ->
            send(reg, :tick)
            {:ok, 1} = skipped.(1)
            send(reg, :tick)
            {:ok, 2} = skipped.(2)
          end)
        end)

      assert skips == 1
      assert log =~ "its write lock was held for"
      assert Registry.read(reg) == {:unknown, :store_busy}
      refute_received {:cue, _}

      :ok = Store.let_go(held)
      send(reg, :tick)
      assert_receive {:cue, %{topic: "registry:test:a", ids: [_]}}, TestHost.scaled(10_000)
      assert %{busy: %{skipped: 2, streak: 0}} = TestHost.state_of(reg)
      assert %{"1.json" => %{session_id: "s1"}} = by_file(reg)
    end
  end
end
