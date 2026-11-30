defmodule CodingAgentFramework.Jobs.DatabaseTest do
  # A run's own database (F-372, Clone.tla) on a pool host: a test sshd of this test's own
  # (TestSshd), whose "remote host" is this machine, and a PostgreSQL server of this test's own
  # in its directory as the host's (TestPostgres). Each test is named for the rule it checks.
  use ExUnit.Case, async: true

  doctest CodingAgentFramework.Jobs.Database

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Copies, Jobs, Programs, TestPostgres, TestSshd}

  setup do
    dir = test_dir()
    on_exit(fn -> end_recorded(dir) end)
    wt = Path.join(dir, "wt")
    env = [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_NOSYSTEM", "1"}]
    File.mkdir_p!(Path.join(wt, "migrations"))
    {_, 0} = System.cmd(program!(:git), ["-C", wt, "init", "-q"], env: env)
    File.write!(Path.join(wt, "migrations/001.sql"), "CREATE TABLE one (n int);\n")

    pg = TestPostgres.start(Path.join(dir, "pg"))
    sshd = TestSshd.start(Path.join(dir, "sshd"))
    {:ok, remote} = Programs.new(sshd.host, programs().paths)
    copies = start_supervised!({Copies, dir: Path.join(dir, "copies"), programs: programs()})
    box = %{programs: remote, dir: Path.join(dir, "box"), postgres: pg.published}
    hosts = %{"box" => box, "bare" => Map.delete(box, :postgres)}

    opts = [
      dir: Path.join(dir, "jobs"),
      copies: copies,
      hosts: hosts,
      on_late_end: fn _ -> :ok end
    ]

    jobs = start_supervised!({Jobs, opts})
    inst = File.read!(Path.join([dir, "jobs", "instance"])) |> String.trim()
    %{dir: dir, wt: wt, pg: pg, opts: opts, jobs: jobs, inst: inst, copies: copies}
  end

  # The app's migrate command: it counts its runs, waits while `hold` exists (bounded), and
  # runs every migration of the copy, in name order, against the database it is handed.
  defp db(c) do
    script = """
    echo "$PGDATABASE" >> "#{c.dir}/migrated"
    i=0; while [ -e "#{c.dir}/hold" ] && [ $i -lt 200 ]; do #{program!(:sleep)} 0.05; i=$((i+1)); done
    for f in migrations/*.sql; do #{program!(:psql)} -X -q -v ON_ERROR_STOP=1 -f "$f" || exit 1; done
    """

    %{template: ["migrations"], migrate: [program!(:sh), "-c", script]}
  end

  # The job: what it sees of its database, written to `seen-<id>`.
  defp run(c, id, opts \\ []) do
    sql =
      "SELECT current_database() || ' ' || string_agg(tablename, ',' ORDER BY tablename) " <>
        "FROM pg_tables WHERE schemaname = 'public'"

    script = ~s(#{program!(:psql)} -X -A -t -c "#{sql}" > "#{c.dir}/seen-#{id}")
    where = %{host: Keyword.get(opts, :host, "box"), project: "p", name: "w-" <> id}
    db = Keyword.get(opts, :db, db(c))
    Jobs.run(c.jobs, id, where, c.wt, [program!(:sh), "-c", script], timeout: 30_000, db: db)
  end

  defp seen(c, id), do: String.trim(File.read!(Path.join(c.dir, "seen-#{id}")))

  defp job(c, id), do: "caf_#{c.inst}_job_" <> id

  defp templates(c), do: TestPostgres.databases(c.pg, "caf_#{c.inst}_tpl_")

  # A restart of the instance; its sweep runs in its continue, before it answers any call.
  defp restart(c, opts) do
    stop_supervised!(Jobs)
    jobs = start_supervised!({Jobs, opts})
    {:refused, {:no_job, _}} = Jobs.row(jobs, "none")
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

  defp migrated(c), do: c.dir |> Path.join("migrated") |> File.read!() |> String.split()

  defp dropped(c, id) do
    await(fn ->
      case Jobs.row(c.jobs, id) do
        {:ok, %{clone: nil}} -> {:ok, TestPostgres.databases(c.pg, job(c, id))}
        other -> other
      end
    end)
  end

  test "NoSharedClone, DropAfterEnd: two runs of one digest clone one template, each its own",
       c do
    assert {:ok, %{exit: 0}} = run(c, "r1")
    assert {:ok, %{exit: 0}} = run(c, "r2")

    assert seen(c, "r1") == job(c, "r1") <> " one"
    assert seen(c, "r2") == job(c, "r2") <> " one"
    assert [template] = templates(c)
    # Built once, into its build database, before it took its name.
    assert migrated(c) == [template <> "_build"]

    assert {:ok, []} = dropped(c, "r1")
    assert {:ok, []} = dropped(c, "r2")
    assert TestPostgres.databases(c.pg, job(c, "")) == []
  end

  test "TemplateImmutable: a run while its template is built is refused template_busy", c do
    File.write!(Path.join(c.dir, "hold"), "")
    first = Task.async(fn -> run(c, "b1") end)

    assert {:ok, [_build]} =
             await(fn ->
               case templates(c) do
                 [] -> :none
                 found -> {:ok, found}
               end
             end)

    assert {:refused, {:db, :template_busy}} = run(c, "b2")
    assert {:ok, %{state: "refused"}} = Jobs.row(c.jobs, "b2")
    refute File.exists?(Path.join(c.dir, "seen-b2"))

    File.rm!(Path.join(c.dir, "hold"))
    assert {:ok, %{exit: 0}} = Task.await(first, 30_000)
    assert {:ok, %{exit: 0}} = run(c, "b3")
    assert length(migrated(c)) == 1
  end

  test "TemplateImmutable: a new migration makes a new template; the old one is untouched", c do
    assert {:ok, %{exit: 0}} = run(c, "m1")
    [old] = templates(c)
    of = "SELECT oid, datistemplate, datallowconn FROM pg_database WHERE datname = '#{old}'"
    {:ok, before} = TestPostgres.query(c.pg, of)
    assert before =~ "|t|f"

    File.write!(Path.join(c.wt, "migrations/002.sql"), "CREATE TABLE two (n int);\n")
    assert {:ok, %{exit: 0}} = run(c, "m2")

    assert seen(c, "m2") == job(c, "m2") <> " one,two"
    assert [_, _] = templates = templates(c)
    assert old in templates
    assert {:ok, ^before} = TestPostgres.query(c.pg, of)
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

    restart(c, c.opts)

    assert TestPostgres.databases(c.pg, "caf_") == []
    assert TestPostgres.databases(c.pg, "keep") == ["keep"]
  end

  test "names per instance: two Jobs on one server each sweep only their own", c do
    opts = Keyword.put(c.opts, :dir, Path.join(c.dir, "jobs2"))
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
    |> Jobs.row("none")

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

  test "a database's shape it cannot read is refused before any row, and a host without a server refuses the job",
       c do
    assert {:refused, {:bad, :db}} = run(c, "x1", db: %{template: ["/abs"], migrate: ["sh"]})
    assert {:refused, {:no_job, "x1"}} = Jobs.row(c.jobs, "x1")

    assert {:refused, {:db, {:no_files, ["absent"]}}} =
             run(c, "x2", db: %{db(c) | template: ["absent"]})

    assert {:refused, {:db, :no_server}} = run(c, "x3", host: "bare")
    assert {:ok, %{state: "refused"}} = Jobs.row(c.jobs, "x3")
  end
end
