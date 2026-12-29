defmodule CodingAgentFramework.Jobs.DatabaseTest do
  # A run's clone, its template and what it is refused for.
  # `CodingAgentFramework.Jobs.DatabaseSetup` says what is real and what a stand-in,
  # and how a test is named.
  use ExUnit.Case, async: true

  import CodingAgentFramework.Jobs.DatabaseSetup
  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Host, Jobs, Programs, TestPostgres}
  alias CodingAgentFramework.Jobs.Database

  setup {CodingAgentFramework.Jobs.DatabaseSetup, :database_host}

  doctest CodingAgentFramework.Jobs.Database

  defp migrated(c), do: c.dir |> Path.join("migrated") |> File.read!() |> String.split()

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
    assert {:ok, %{exit: 0}} = Task.await(first, scaled(40_000))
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
    assert {:ok, %{exit: 0}} = Task.await(first, scaled(40_000))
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
