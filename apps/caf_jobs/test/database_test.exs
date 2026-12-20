defmodule CodingAgentFramework.Jobs.DatabaseTest do
  # A run's own database (F-372, Clone.tla) on a pool host: a test sshd of this test's own
  # (TestSshd), whose "remote host" is this machine, and a PostgreSQL server of this test's own
  # in its directory as the host's (TestPostgres). Each test is named for the rule it checks.
  use ExUnit.Case, async: true

  doctest CodingAgentFramework.Jobs.Database

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Copies, Host, Jobs, Programs, TestPostgres, TestSshd}
  alias CodingAgentFramework.Jobs.Database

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

    copies =
      start_supervised!(
        {Copies,
         dir: Path.join(dir, "copies"),
         programs: programs(),
         checkouts: %{"p" => "/src/app_alpha"}}
      )

    box = %{programs: remote, dir: Path.join(dir, "box"), postgres: pg.published}
    no_file = %{box | postgres: Path.join(dir, "no-server")}
    hosts = %{"box" => box, "bare" => Map.delete(box, :postgres), "no_file" => no_file}

    opts = [
      dir: Path.join(dir, "jobs"),
      copies: copies,
      hosts: hosts,
      on_late_end: fn _ -> :ok end
    ]

    jobs = start_supervised!({Jobs, opts})
    # Its start's sweep is done once it answers a call, so a test's databases come after it.
    {:refused, {:no_job, _}} = Jobs.row(jobs, "none")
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

    seen = ~s(#{program!(:psql)} -X -A -t -c "#{sql}" > "#{c.dir}/seen-#{id}")
    script = Keyword.get(opts, :script, seen)
    where = %{host: Keyword.get(opts, :host, "box"), project: "p", name: "w-" <> id}
    db = Keyword.get(opts, :db, db(c))
    Jobs.run(c.jobs, id, where, c.wt, [program!(:sh), "-c", script], timeout: 30_000, db: db)
  end

  # A job that makes two databases of its own under its `CAF_DB_PREFIX`, writes the prefix to
  # `seen-<id>`, then waits while `hold-<id>` exists (bounded).
  defp extras(c, id) do
    psql = "#{program!(:psql)} -X -q -v ON_ERROR_STOP=1"

    """
    #{psql} -c "CREATE DATABASE \\"${CAF_DB_PREFIX}a\\"" || exit 1
    #{psql} -c "CREATE DATABASE \\"${CAF_DB_PREFIX}b\\"" || exit 1
    echo "$CAF_DB_PREFIX" > "#{c.dir}/seen-#{id}"
    i=0; while [ -e "#{c.dir}/hold-#{id}" ] && [ $i -lt 400 ]; do #{program!(:sleep)} 0.05; i=$((i+1)); done
    """
  end

  defp seen(c, id), do: String.trim(File.read!(Path.join(c.dir, "seen-#{id}")))

  # The job's start waits on its copy's sync and its clone, so the wait is a run's.
  defp await_seen(c, id) do
    file = Path.join(c.dir, "seen-#{id}")
    await(fn -> if File.exists?(file), do: {:ok, seen(c, id)} end, 30_000)
  end

  defp job(c, id), do: "caf_#{c.inst}_job_" <> id

  defp templates(c), do: TestPostgres.databases(c.pg, "caf_#{c.inst}_tpl_")

  # A restart of the instance; its sweep runs in its continue, before it answers any call. A
  # sweep that drops several databases on a loaded host takes longer than one call's bound, and
  # that call answers unknown, so the first call answered is the sweep's end (F-701).
  defp restart(c, opts) do
    stop_supervised!(Jobs)
    jobs = start_supervised!({Jobs, opts})

    {:ok, {:refused, {:no_job, _}}} =
      await(fn ->
        case Jobs.row(jobs, "none") do
          {:unknown, _} = unknown -> unknown
          answer -> {:ok, answer}
        end
      end)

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

  # A drop the host did not answer is tried again at the next settle, so the wait cues one. A
  # row that still names its clone is not done: an `{:ok, row}` would end the wait.
  defp dropped(c, id) do
    await_cued(
      c.jobs,
      fn -> Jobs.cue(c.jobs, %{topic: :f408}) end,
      fn ->
        case Jobs.row(c.jobs, id) do
          {:ok, %{clone: nil}} -> {:ok, TestPostgres.databases(c.pg, job(c, id))}
          {:ok, row} -> {:not_yet, row}
          other -> other
        end
      end,
      scaled(5_000)
    )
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
             await(
               fn ->
                 case templates(c) do
                   [] -> :none
                   found -> {:ok, found}
                 end
               end,
               scaled(5_000)
             )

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

  # F-411: an empty clone, of no migrations.

  test "an empty clone: the job gets a fresh database of its own, no template is made, and it is dropped at the end",
       c do
    count =
      "SELECT current_database() || ' ' || count(*) FROM pg_tables WHERE schemaname = 'public'"

    script = """
    echo "$PGDATABASE $CAF_DB_PREFIX $PGUSER" > "#{c.dir}/env-z1"
    #{program!(:psql)} -X -A -t -c "#{count}" > "#{c.dir}/seen-z1"
    """

    empty = %{template: [], migrate: []}
    assert {:ok, %{exit: 0}} = run(c, "z1", db: empty, script: script)

    # No tables: made from template0, not from the worktree's migrations.
    assert seen(c, "z1") == job(c, "z1") <> " 0"
    env = c.dir |> Path.join("env-z1") |> File.read!() |> String.trim()
    # PGUSER is the user the run reaches the host as: the sshd's, this VM's (F-380).
    user = System.get_env("USER") || System.fetch_env!("LOGNAME")
    assert env == Enum.join([job(c, "z1"), Database.prefix(c.inst, "z1"), user], " ")
    refute File.exists?(Path.join(c.dir, "migrated"))
    assert templates(c) == []

    assert {:ok, []} = dropped(c, "z1")
    assert templates(c) == []
  end

  test "half of an empty clone is refused bad db before any row", c do
    for {id, db} <- [
          {"h1", %{template: [], migrate: [program!(:sh)]}},
          {"h2", %{template: ["migrations"], migrate: []}}
        ] do
      assert {:refused, {:bad, :db}} = run(c, id, db: db)
      assert {:refused, {:no_job, ^id}} = Jobs.row(c.jobs, id)
    end
  end

  # F-713: a database only on a granted host with a server (Clone.tla's shape Hosts).

  # The variables a job reaches its database by, each `-` when it is not set.
  @pg ~w(PGHOST PGPORT PGDATABASE PGUSER CAF_DB_PREFIX)
  defp pg_env(c, id) do
    vars = Enum.map_join(@pg, " ", &"${#{&1}--}")
    ~s(echo "#{vars}" > "#{c.dir}/seen-#{id}")
  end

  test "CloneBeforeStart: a conditional database on a host with a server is cloned as any", c do
    db = Map.put(db(c), :when, :host_has_server)
    assert {:ok, %{exit: 0}} = run(c, "w1", db: db)
    assert seen(c, "w1") == job(c, "w1") <> " one"
    assert {:ok, []} = dropped(c, "w1")

    empty = %{template: [], migrate: [], when: :host_has_server}
    assert {:ok, %{exit: 0}} = run(c, "w2", db: empty, script: pg_env(c, "w2"))
    [_dir, _port, name, _user, prefix] = String.split(seen(c, "w2"), " ")
    assert {name, prefix} == {job(c, "w2"), Database.prefix(c.inst, "w2")}
  end

  test "CloneOnlyWithServer: a conditional database on a host without a server makes no clone and gives no variable",
       c do
    # A host whose server's file is not there, as a pool host without the module's server, and
    # one whose entry names no file.
    for {id, host} <- [{"n1", "no_file"}, {"n2", "bare"}] do
      db = Map.put(db(c), :when, :host_has_server)
      assert {:ok, %{exit: 0}} = run(c, id, host: host, db: db, script: pg_env(c, id))
      assert seen(c, id) == "- - - - -"
      assert {:ok, %{state: "exited", clone: nil}} = Jobs.row(c.jobs, id)
    end

    refute File.exists?(Path.join(c.dir, "migrated"))
    assert templates(c) == []
    assert TestPostgres.databases(c.pg, "caf_#{c.inst}_") == []

    # The same database, not conditional, is refused there, as before.
    assert {:refused, {:db, :no_server}} = run(c, "n3", host: "no_file")
  end

  test "a database's when other than host_has_server is refused bad db before any row", c do
    for {id, w} <- [{"v1", :always}, {"v2", "host_has_server"}, {"v3", nil}] do
      assert {:refused, {:bad, :db}} = run(c, id, db: Map.put(db(c), :when, w))
      assert {:refused, {:no_job, ^id}} = Jobs.row(c.jobs, id)
    end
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
             await_cued(c.jobs, fn -> Jobs.cue(c.jobs, %{topic: :f408}) end, gone, 30_000)

    assert TestPostgres.databases(c.pg, job(c, "e3")) == []
  end

  test "ExtrasKeptWhileRunning: a run whose id hashes as a running one's is refused prefix_taken",
       c do
    # Two ids whose SHA-256 begin alike, c51deb06.
    assert Database.prefix(c.inst, "c17439") == Database.prefix(c.inst, "c24164")
    File.write!(Path.join(c.dir, "hold-c17439"), "")
    first = Task.async(fn -> run(c, "c17439", script: extras(c, "c17439")) end)
    assert {:ok, prefix} = await_seen(c, "c17439")

    assert {:refused, {:db, {:prefix_taken, "c17439"}}} = run(c, "c24164")
    assert {:ok, %{state: "refused", clone: nil}} = Jobs.row(c.jobs, "c24164")
    assert TestPostgres.databases(c.pg, prefix) == [prefix <> "a", prefix <> "b"]

    File.rm!(Path.join(c.dir, "hold-c17439"))
    assert {:ok, %{exit: 0}} = Task.await(first, 30_000)
    assert {:ok, []} = dropped(c, "c17439")
    assert TestPostgres.databases(c.pg, prefix) == []
  end

  # F-380: the job's PGUSER is the user `id -un` answers on the host. A host where it answers
  # nothing (here an `sh` whose PATH has no `id`) refuses the server, never a guessed user.
  test "a host that names no user refuses the server no_user", c do
    sh = Path.join(c.dir, "sh-without-id")
    File.write!(sh, "#!#{program!(:sh)}\nPATH=/nonexistent exec #{program!(:sh)} \"$@\"\n")
    File.chmod!(sh, 0o755)
    host = Host.local("bare-id", program!(:kill))
    {:ok, programs} = Programs.new(host, %{programs().paths | sh: sh})
    ctx = %{programs: programs}

    assert {:refused, {:db, :no_user}} = Database.server(ctx, c.pg.published, 10_000)
    assert {:ok, %{user: user}} = Database.server(%{programs: programs()}, c.pg.published, 10_000)
    assert user != ""
  end
end
