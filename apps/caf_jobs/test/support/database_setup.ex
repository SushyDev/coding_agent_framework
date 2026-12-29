defmodule CodingAgentFramework.Jobs.DatabaseSetup do
  @moduledoc """
  A run's own database (F-372, Clone.tla) on a pool host: a test sshd of this test's own
  (TestSshd), whose "remote host" is this machine, and a PostgreSQL server of this test's own
  in its directory as the host's (TestPostgres). Each test is named for the rule it checks.
  """
  import CodingAgentFramework.TestHost

  import ExUnit.Callbacks

  alias CodingAgentFramework.{Copies, Jobs, Programs, TestPostgres, TestSshd}

  @doc "The setup of each test: the host, its server and the `Jobs`, its start's sweep over."
  def database_host(_ctx) do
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
    # A test's databases come after its start's sweep.
    swept(jobs)
    inst = File.read!(Path.join([dir, "jobs", "instance"])) |> String.trim()
    %{dir: dir, wt: wt, pg: pg, opts: opts, jobs: jobs, inst: inst, copies: copies}
  end

  @doc """
  The app's migrate command: it counts its runs, waits while `hold` exists (bounded), and
  runs every migration of the copy, in name order, against the database it is handed.
  """
  def db(c) do
    script = """
    echo "$PGDATABASE" >> "#{c.dir}/migrated"
    #{shell_while_file("#{c.dir}/hold")}
    for f in migrations/*.sql; do #{program!(:psql)} -X -q -v ON_ERROR_STOP=1 -f "$f" || exit 1; done
    """

    %{template: ["migrations"], migrate: [program!(:sh), "-c", script]}
  end

  @doc """
  The job: what it sees of its database, written to `seen-<id>`.
  """
  def run(c, id, opts \\ []) do
    sql =
      "SELECT current_database() || ' ' || string_agg(tablename, ',' ORDER BY tablename) " <>
        "FROM pg_tables WHERE schemaname = 'public'"

    seen = ~s(#{program!(:psql)} -X -A -t -c "#{sql}" > "#{c.dir}/seen-#{id}")
    script = Keyword.get(opts, :script, seen)
    where = %{host: Keyword.get(opts, :host, "box"), project: "p", name: "w-" <> id}
    db = Keyword.get(opts, :db, db(c))
    opts = [timeout: scaled(30_000), db: db]
    Jobs.run(c.jobs, id, where, c.wt, [program!(:sh), "-c", script], opts)
  end

  @doc """
  A job that makes two databases of its own under its `CAF_DB_PREFIX`, writes the prefix to
  `seen-<id>`, then waits while `hold-<id>` exists (bounded).
  """
  def extras(c, id) do
    psql = "#{program!(:psql)} -X -q -v ON_ERROR_STOP=1"

    """
    #{psql} -c "CREATE DATABASE \\"${CAF_DB_PREFIX}a\\"" || exit 1
    #{psql} -c "CREATE DATABASE \\"${CAF_DB_PREFIX}b\\"" || exit 1
    echo "$CAF_DB_PREFIX" > "#{c.dir}/seen-#{id}"
    #{shell_while_file("#{c.dir}/hold-#{id}")}
    """
  end

  @doc """
  What job `id` wrote to its `seen` file.
  """
  def seen(c, id), do: String.trim(File.read!(Path.join(c.dir, "seen-#{id}")))

  @doc """
  The job's start waits on its copy's sync and its clone, so the wait is a run's.
  """
  def await_seen(c, id) do
    file = Path.join(c.dir, "seen-#{id}")
    await(fn -> if File.exists?(file), do: {:ok, seen(c, id)} end, scaled(30_000))
  end

  @doc """
  The name of job `id`'s database.
  """
  def job(c, id), do: "caf_#{c.inst}_job_" <> id

  @doc """
  The names of this instance's templates on the server.
  """
  def templates(c), do: TestPostgres.databases(c.pg, "caf_#{c.inst}_tpl_")

  @doc """
  Waits until the sweep of a start of `Jobs` is over.
  """
  def swept(jobs) do
    {:ok, _} = await(fn -> Jobs.host_work(jobs) end, &match?(%{swept: true}, &1))
  end

  @doc """
  A drop the host did not answer is tried again at the next settle, so the wait cues one. A
  row that still names its clone is not done: an `{:ok, row}` would end the wait.
  """
  def dropped(c, id) do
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
end
