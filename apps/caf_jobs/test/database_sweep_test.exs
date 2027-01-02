defmodule CodingAgentFramework.Jobs.DatabaseSweepTest do
  # What a sweep or a job's end drops, and what it leaves.
  # `CodingAgentFramework.Jobs.DatabaseSetup` says what is real and what a stand-in,
  # and how a test is named.
  use ExUnit.Case, async: true

  import CodingAgentFramework.Jobs.DatabaseSetup
  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Jobs, TestPostgres}
  alias CodingAgentFramework.Jobs.Database

  setup {CodingAgentFramework.Jobs.DatabaseSetup, :database_host}

  # A restart of the instance; its sweep runs in its host work (F-728), and `host_work/1` says
  # when it ended. A sweep that drops several databases on a loaded host takes a while (F-701).
  defp restart(c, opts) do
    stop_supervised!(Jobs)
    jobs = start_supervised!({Jobs, opts})
    swept(jobs)
    %{c | jobs: jobs}
  end

  defp create(c, name), do: {:ok, _} = TestPostgres.query(c.pg, ~s(CREATE DATABASE "#{name}"))

  # Names template `t` last used `ago` ms before now, keeping its family.
  defp used(c, t, ago) do
    of = "SELECT shobj_description(oid, 'pg_database') FROM pg_database WHERE datname = '#{t}'"
    {:ok, note} = TestPostgres.query(c.pg, of)
    [family, _] = String.split(String.trim(note), " ")
    at = System.os_time(:millisecond) - ago
    {:ok, _} = TestPostgres.query(c.pg, ~s(COMMENT ON DATABASE "#{t}" IS '#{family} #{at}'))
  end

  # A new migration, then a run that makes its template: that template's name.
  defp new_template(c, id, n) do
    before = templates(c)
    File.write!(Path.join(c.wt, "migrations/00#{n}.sql"), "CREATE TABLE t#{n} (n int);\n")
    assert {:ok, %{exit: 0}} = run(c, id)
    [t] = templates(c) -- before
    t
  end

  test "SweepDropsOrphans: at its start, Jobs drops a clone whose job is gone and a cut build, and the names of before F-386 once",
       c do
    create(c, job(c, "ghost"))
    create(c, "caf_#{c.inst}_tpl_0123abcd_build")
    # Of before F-386: a clone, a cut build and a template, of no instance.
    create(c, "caf_job_ghost")
    create(c, "caf_tpl_0123abcd_build")
    create(c, "caf_tpl_0123abcd")
    {:ok, _} = TestPostgres.query(c.pg, ~s(ALTER DATABASE "caf_tpl_0123abcd" IS_TEMPLATE true))
    create(c, "keep")

    # A server that is too busy to answer the sweep is swept at the next start.
    left = fn -> TestPostgres.databases(restart(c, c.opts).pg, "caf_") end
    assert {:ok, []} = await(fn -> {:ok, left.()} end, &(&1 == []), scaled(20_000))
    assert TestPostgres.databases(c.pg, "keep") == ["keep"]
  end

  test "names per instance: two Jobs on one server each sweep only their own", c do
    # On a host directory of its own: in the first one's, a run of the same id would find that
    # one's exit file, wait out its own timeout and answer the other run's end.
    hosts = Map.update!(c.opts[:hosts], "box", &%{&1 | dir: Path.join(c.dir, "box2")})
    opts = Keyword.merge(c.opts, dir: Path.join(c.dir, "jobs2"), hosts: hosts)
    other = start_supervised!(Supervisor.child_spec({Jobs, opts}, id: :other))
    inst = File.read!(Path.join([c.dir, "jobs2", "instance"])) |> String.trim()
    assert inst =~ ~r/\A[0-9a-f]{8}\z/ and inst != c.inst

    assert {:ok, %{exit: 0}} = run(c, "a1")
    assert {:ok, %{exit: 0}} = run(%{c | jobs: other}, "a1")
    assert seen(c, "a1") == "caf_#{inst}_job_a1 one"
    assert [_] = templates(c)
    assert [_] = TestPostgres.databases(c.pg, "caf_#{inst}_tpl_")

    # Each one's clone of a job the other also has a row of, and a cut build, once the real
    # clones are dropped.
    assert {:ok, []} = dropped(c, "a1")
    assert {:ok, []} = dropped(%{c | jobs: other, inst: inst}, "a1")

    for i <- [c.inst, inst] do
      create(c, "caf_#{i}_job_a1")
      create(c, "caf_#{i}_tpl_0123abcd_build")
    end

    c = restart(c, c.opts)
    assert TestPostgres.databases(c.pg, job(c, "")) == []
    assert TestPostgres.databases(c.pg, "caf_#{inst}_") |> length() == 3

    stop_supervised!(:other)

    start_supervised!(Supervisor.child_spec({Jobs, opts}, id: :other))
    |> swept()

    assert TestPostgres.databases(c.pg, "caf_#{inst}_job_") == []
    assert TestPostgres.databases(c.pg, "caf_#{inst}_tpl_") |> length() == 1
    assert [_] = templates(c)
  end

  test "TemplateKeptWhileUsed: a template unused past the bound goes; the newest and one used within it stay",
       c do
    opts = Keyword.put(c.opts, :template_keep, 3_600_000)
    t1 = new_template(c, "k1", 2)
    t2 = new_template(c, "k2", 3)
    t3 = new_template(c, "k3", 4)

    used(c, t1, 3 * 3_600_000)
    used(c, t2, 60_000)
    c = restart(c, opts)
    assert templates(c) == Enum.sort([t2, t3])

    # Past the bound, the one of its migrations last used stays.
    used(c, t2, 3 * 3_600_000)
    used(c, t3, 2 * 3_600_000)
    c = restart(c, opts)
    assert templates(c) == [t3]

    assert {:ok, %{exit: 0}} = run(c, "k4")
    assert seen(c, "k4") == job(c, "k4") <> " one,t2,t3,t4"
  end

  # F-408: a run's extra databases, under its own prefix.
  test "NoExtraWithoutClone: what a job makes under CAF_DB_PREFIX goes with its clone; another run's and another instance's stay",
       c do
    prefix = Database.prefix(c.inst, "e1")
    other = if c.inst == "ffffffff", do: "eeeeeeee", else: "ffffffff"
    # Another run's, another instance's of the same id, and one an unescaped `_` would match.
    keep = [
      Database.prefix(c.inst, "e2") <> "keep",
      Database.prefix(other, "e1") <> "keep",
      String.trim_trailing(prefix, "_") <> "Zkeep"
    ]

    # A server too busy for the start's sweep is swept later: that one drops `e2`'s, of no run.
    late_swept(c)
    for name <- keep, do: create(c, name)

    assert {:ok, %{exit: 0}} = run(c, "e1", script: extras(c, "e1"))
    assert seen(c, "e1") == prefix
    assert byte_size(prefix) == 23

    assert {:ok, []} = dropped(c, "e1")
    assert TestPostgres.databases(c.pg, prefix) == []
    for name <- keep, do: assert(TestPostgres.databases(c.pg, name) == [name])
  end

  test "SweepDropsOrphans: after a crash, the next start drops the prefix of a run with no row and keeps a running one's until its end",
       c do
    ghost = Database.prefix(c.inst, "ghost")
    for s <- ["a", "b"], do: create(c, ghost <> s)

    File.write!(Path.join(c.dir, "hold-e3"), "")
    spawn(fn -> run(c, "e3", script: extras(c, "e3")) end)
    assert {:ok, prefix} = await_seen(c, "e3")

    # The crash: `Jobs` goes while the job runs; the job runs on. Its row is `running`, or
    # still `starting` when the call had not yet written the start it read.
    c = restart(c, c.opts)
    late_swept(c)
    assert TestPostgres.databases(c.pg, ghost) == []
    assert TestPostgres.databases(c.pg, prefix) == [prefix <> "a", prefix <> "b"]

    File.rm!(Path.join(c.dir, "hold-e3"))

    # A row the restart read `starting` settles only once its start bound has passed, then
    # ends at a later cue. Until then it is not done: an `{:ok, row}` would end the wait.
    gone = fn ->
      case Jobs.row(c.jobs, "e3") do
        {:ok, %{clone: nil, state: "exited"}} -> {:ok, TestPostgres.databases(c.pg, prefix)}
        {:ok, row} -> {:not_yet, row}
        other -> other
      end
    end

    assert {:ok, []} =
             await_cued(c.jobs, fn -> Jobs.cue(c.jobs, %{topic: :f408}) end, gone, scaled(30_000))

    assert TestPostgres.databases(c.pg, job(c, "e3")) == []
  end

  # F-1048: the host's server as one too busy: its `psql` fails while the file `busy` is there. Its
  # drop of a prefix, the one step that hands `psql` no `-c`, waits while `hold-drop` is.
  defp busy_server(c) do
    psql = Path.join(c.dir, "psql")

    File.write!(psql, """
    #!#{program!(:sh)}
    [ -e "#{c.dir}/busy" ] && exit 2
    case " $* " in *" -c "*) ;; *) #{shell_while_file("#{c.dir}/hold-drop")} ;; esac
    exec #{program!(:psql)} "$@"
    """)

    File.chmod!(psql, 0o755)
    [dir, port, _psql] = String.split(File.read!(c.pg.published), "\t")
    File.write!(c.pg.published, Enum.join([dir, port, psql], "\t") <> "\n")
    File.write!(Path.join(c.dir, "busy"), "")
  end

  defp unswept(jobs) do
    {:ok, %{unswept: hosts}} = Jobs.host_work(jobs)
    hosts
  end

  defp late_swept(c) do
    cue = fn -> Jobs.cue(c.jobs, %{topic: :f1048}) end
    check = fn -> if unswept(c.jobs) == [], do: {:ok, :swept} end
    assert {:ok, :swept} = await_cued(c.jobs, cue, check, scaled(20_000))
  end

  test "SweptLater: a server too busy at the start is named in the log, and swept at a later settle beside a run",
       c do
    ghost = Database.prefix(c.inst, "ghost")
    build = "caf_#{c.inst}_tpl_0123abcd_build"
    for name <- [job(c, "ghost"), ghost <> "a", build], do: create(c, name)
    busy_server(c)

    {c, log} = CodingAgentFramework.TestLog.with_log(fn -> restart(c, c.opts) end)
    assert log =~ "the start's sweep left databases on box:"
    assert unswept(c.jobs) == ["box"]

    # A run of this life goes on, and keeps its clone and its own databases.
    File.write!(Path.join(c.dir, "hold-r1"), "")
    File.rm!(Path.join(c.dir, "busy"))
    first = Task.async(fn -> run(c, "r1", script: extras(c, "r1")) end)
    assert {:ok, prefix} = await_seen(c, "r1")
    late_swept(c)

    assert TestPostgres.databases(c.pg, job(c, "")) == [job(c, "r1")]
    assert TestPostgres.databases(c.pg, "caf_#{c.inst}_x") == [prefix <> "a", prefix <> "b"]
    # A build may be a run's at work, so it waits for a start.
    assert TestPostgres.databases(c.pg, build) == [build]

    File.rm!(Path.join(c.dir, "hold-r1"))
    assert {:ok, %{exit: 0}} = Task.await(first, scaled(40_000))
  end

  test "ExtrasKeptWhileRunning: a run is refused the prefix a late sweep drops now", c do
    # Two ids whose SHA-256 begin alike, c51deb06.
    create(c, Database.prefix(c.inst, "c17439") <> "a")
    busy_server(c)
    c = restart(c, c.opts)
    File.write!(Path.join(c.dir, "hold-drop"), "")
    File.rm!(Path.join(c.dir, "busy"))
    Jobs.cue(c.jobs, %{topic: :f1048})
    taking? = fn -> match?(%{work: %{taking: _}}, state_of(c.jobs)) end
    assert {:ok, true} = await(fn -> {:ok, taking?.()} end, & &1, scaled(20_000))

    assert {:refused, {:db, {:prefix_taken, :sweep}} = why} = run(c, "c24164")
    assert Jobs.refusal_class(why) == :wait
    assert Jobs.refusal_class({:db, {:prefix_taken, "c17439"}}) == :final
    File.rm!(Path.join(c.dir, "hold-drop"))
    late_swept(c)
    assert TestPostgres.databases(c.pg, "caf_#{c.inst}_x") == []
    # The refused job keeps its row, so what waited asks again under a new id.
    assert {:refused, {:job_exists, "c24164"}} = run(c, "c24164")
    assert {:ok, %{exit: 0}} = run(c, "c17439")
  end
end
