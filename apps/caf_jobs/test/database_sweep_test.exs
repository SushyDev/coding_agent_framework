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
end
