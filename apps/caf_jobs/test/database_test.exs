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

    %{dir: dir, wt: wt, pg: pg, opts: opts, jobs: start_supervised!({Jobs, opts})}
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

  defp migrated(c), do: c.dir |> Path.join("migrated") |> File.read!() |> String.split()

  defp dropped(c, id) do
    await(fn ->
      case Jobs.row(c.jobs, id) do
        {:ok, %{clone: nil}} -> {:ok, TestPostgres.databases(c.pg, "caf_job_" <> id)}
        other -> other
      end
    end)
  end

  test "NoSharedClone, DropAfterEnd: two runs of one digest clone one template, each its own",
       c do
    assert {:ok, %{exit: 0}} = run(c, "r1")
    assert {:ok, %{exit: 0}} = run(c, "r2")

    assert seen(c, "r1") == "caf_job_r1 one"
    assert seen(c, "r2") == "caf_job_r2 one"
    assert [template] = TestPostgres.databases(c.pg, "caf_tpl_")
    # Built once, into its build database, before it took its name.
    assert migrated(c) == [template <> "_build"]

    assert {:ok, []} = dropped(c, "r1")
    assert {:ok, []} = dropped(c, "r2")
    assert TestPostgres.databases(c.pg, "caf_job_") == []
  end

  test "TemplateImmutable: a run while its template is built is refused template_busy", c do
    File.write!(Path.join(c.dir, "hold"), "")
    first = Task.async(fn -> run(c, "b1") end)

    assert {:ok, [_build]} =
             await(fn ->
               case TestPostgres.databases(c.pg, "caf_tpl_") do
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
    [old] = TestPostgres.databases(c.pg, "caf_tpl_")
    of = "SELECT oid, datistemplate, datallowconn FROM pg_database WHERE datname = '#{old}'"
    {:ok, before} = TestPostgres.query(c.pg, of)
    assert before =~ "|t|f"

    File.write!(Path.join(c.wt, "migrations/002.sql"), "CREATE TABLE two (n int);\n")
    assert {:ok, %{exit: 0}} = run(c, "m2")

    assert seen(c, "m2") == "caf_job_m2 one,two"
    assert [_, _] = templates = TestPostgres.databases(c.pg, "caf_tpl_")
    assert old in templates
    assert {:ok, ^before} = TestPostgres.query(c.pg, of)
  end

  test "SweepDropsOrphans: at its start, Jobs drops a clone whose job is gone and a cut build",
       c do
    {:ok, _} = TestPostgres.query(c.pg, ~s(CREATE DATABASE "caf_job_ghost"))
    {:ok, _} = TestPostgres.query(c.pg, ~s(CREATE DATABASE "caf_tpl_0123abcd_build"))
    {:ok, _} = TestPostgres.query(c.pg, ~s(CREATE DATABASE "keep"))

    stop_supervised!(Jobs)
    start_supervised!({Jobs, c.opts})

    assert {:ok, []} =
             await(fn ->
               case TestPostgres.databases(c.pg, "caf_") do
                 [] -> {:ok, []}
                 left -> {:left, left}
               end
             end)

    assert TestPostgres.databases(c.pg, "keep") == ["keep"]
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
