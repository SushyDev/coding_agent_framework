defmodule CodingAgentFramework.Jobs.PoolSetup do
  @moduledoc """
  F-387: a job that asks the pool (`RemotePlace.tla`'s `PoolSpec`). Two pool hosts, each a
  test sshd of this test's own (TestSshd) whose "host" is this machine, found by a `Hosts` of
  the test's own over ssh, with their programs on a directory of links. The beats the
  `Scheduler` grants from, and its clock, are stand-ins the test sets. Each test is named
  for the step or rule of the model it checks.
  """
  import CodingAgentFramework.TestHost
  import ExUnit.Assertions
  import ExUnit.Callbacks

  alias CodingAgentFramework.{Copies, Host, Hosts, Jobs, Scheduler, TestPostgres, TestSshd}

  @gb 1_000_000_000

  @doc "The setup of each test: the two pool hosts, their `Scheduler` and the `Jobs`."
  def pool_hosts(ctx) do
    dir = test_dir()
    on_exit(fn -> end_recorded(dir) end)
    wt = Path.join(dir, "wt")
    env = [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_NOSYSTEM", "1"}]
    File.mkdir_p!(Path.join(wt, "migrations"))
    {_, 0} = System.cmd(program!(:git), ["-C", wt, "init", "-q"], env: env)
    File.write!(Path.join(wt, "migrations/001.sql"), "CREATE TABLE one (n int);\n")

    bin = Path.join(dir, "bin")
    File.mkdir_p!(bin)

    for name <- Hosts.needs(Host.local("x", "/bin/kill")),
        do: File.ln_s!(program!(name), Path.join(bin, Atom.to_string(name)))

    # `Programs.find/3` names the kernel with `uname -s`, which coreutils has beside kill.
    File.ln_s!(Path.join(Path.dirname(program!(:kill)), "uname"), Path.join(bin, "uname"))

    sshd = %{
      "a" => TestSshd.start(Path.join(dir, "sshd-a"), name: "a"),
      "b" => TestSshd.start(Path.join(dir, "sshd-b"), name: "b")
    }

    # Host b's entry names this test's own server, which runs only for a test tagged `:postgres`:
    # the others make no database, and a new server takes about a second.
    pg = Path.join(dir, "pg")
    if ctx[:postgres], do: TestPostgres.start(pg)
    published = Path.join(pg, "published")

    decl = fn name ->
      %{host: sshd[name].host, dir: Path.join(dir, name), env: [{"PATH", bin}], pool: true}
    end

    # Host b's entry names this test's server; a's names none, so it is the host module's.
    decls = %{"a" => decl.("a"), "b" => Map.put(decl.("b"), :postgres, published)}
    pool = %{revision: "r1"}
    hosts = start_supervised!({Hosts, hosts: decls, dir: Path.join(dir, "hosts"), pool: pool})

    now = System.os_time(:millisecond)
    {:ok, world} = Agent.start_link(fn -> %{beats: %{}, links: [], now: now} end)
    {:ok, work} = Jobs.Work.open(Path.join(dir, "jobs"))

    scheduler =
      start_supervised!(
        {Scheduler,
         db: Path.join(dir, "leases.db"),
         host: "test",
         resources: %{"slot" => 1},
         holders: %{
           "job" => &Jobs.Work.states(work, &1),
           "host_run" => each_key(fn _key -> :live end)
         },
         clock: fn -> Agent.get(world, & &1.now) end,
         interval: 100,
         pool: [
           hosts: ["a", "b"],
           beats: fn -> Agent.get(world, &Map.values(&1.beats)) end,
           links: fn -> Agent.get(world, & &1.links) end,
           lost: 600_000
         ]}
      )

    copies =
      start_supervised!(
        {Copies,
         dir: Path.join(dir, "copies"),
         programs: programs(),
         checkouts: %{"p" => "/src/app_alpha"}}
      )

    on = %{
      "a" => %{hosts: hosts, dir: Path.join(dir, "a")},
      "b" => %{hosts: hosts, dir: Path.join(dir, "b")},
      "test" => %{programs: programs(), dir: Path.join(dir, "ws")}
    }

    jobs =
      start_supervised!(
        {Jobs,
         dir: Path.join(dir, "jobs"),
         copies: copies,
         hosts: on,
         on_late_end: fn _ -> :ok end,
         scheduler: scheduler,
         notify: &Scheduler.cue(scheduler, &1),
         pool_lost: 600_000}
      )

    c = %{dir: dir, wt: wt, sshd: sshd, world: world, scheduler: scheduler, jobs: jobs}
    c = Map.merge(c, %{copies: copies, on: on})
    for name <- ["a", "b"], do: beat(c, name)
    c
  end

  @doc """
  A fresh beat of `host` at the world's now: a Linux host of 4 free cores, or `more`.
  """
  def beat(c, host, more \\ []) do
    Agent.update(c.world, fn w ->
      row = %{
        host: host,
        os: :linux,
        cores: 4,
        memory: 16 * @gb,
        free_cores: 4,
        free_memory: 16 * @gb,
        veto: [],
        beat_at: w.now,
        late_at: w.now + 60_000,
        expires_at: w.now + 120_000
      }

      put_in(w.beats[host], Map.merge(row, Map.new(more)))
    end)
  end

  @doc """
  The options of a job that asks the pool, with `more`.
  """
  def pool(more \\ []) do
    lease = %{where: :pool, needs: %{}, key: nil, class: :heavy, module: "p", units: %{}}
    # A job that waits for the test ends at this too, so it grows, below the pool's `lost`.
    Keyword.merge([lease: lease, timeout: min(scaled(30_000), 500_000)], more)
  end

  @doc """
  The options of run `run` of one agent, alone in the agent's one copy (F-400), with `more`.
  """
  def agent(run, more \\ []),
    do: pool([where: %{project: "p", name: "agent"}, alone: true, run: run] ++ more)

  @doc """
  Runs job `id` with `opts`. It prints its copy's directory, then, as `wait-*`, waits (bounded) for the
  test's `go`; its mark says it ran.
  """
  def run(c, id, opts) do
    script = """
    echo "$PWD"
    case $1 in wait*) #{shell_until_file("#{c.dir}/go")} ;; esac
    : > "#{c.dir}/ran-$1"
    """

    {where, opts} = Keyword.pop(opts, :where, %{project: "p", name: "w-" <> id})
    Jobs.run(c.jobs, id, where, c.wt, [program!(:sh), "-c", script, "caf-test", id], opts)
  end

  @doc """
  Whether job `id` ran its command.
  """
  def ran?(c, id), do: File.exists?(Path.join(c.dir, "ran-" <> id))

  @doc """
  The row of job `id`, which must have one.
  """
  def row(c, id) do
    {:ok, row} = Jobs.row(c.jobs, id)
    row
  end

  @doc """
  The lease that job `id` asked for, or `nil`.
  """
  def lease_of(c, id),
    do: Enum.find(Scheduler.leases(c.scheduler), &(&1.request_id == "job:" <> id))

  @doc """
  The lease of job `id`, once it is released.
  """
  def released(c, id),
    do: await(fn -> if lease_of(c, id).released_at, do: {:ok, lease_of(c, id)} end, scaled(5_000))

  @doc """
  Waits until job `id` runs.
  """
  def running(c, id),
    do:
      await(
        fn ->
          if match?({:ok, %{state: "running"}}, Jobs.row(c.jobs, id)), do: {:ok, :running}
        end,
        scaled(5_000)
      )

  @doc """
  The caller's side of `PoolSpec`'s Refuse (F-388's plug): a refused placement asks again as
  the next job of the run, at most `left` more times.
  F-728: a placement refusal's settle is `Jobs`' host work, so the ask again waits for it.
  """
  def ask(c, run, n, left, opts) do
    case {run(c, "#{run}-#{n}", opts), left} do
      {{:refused, {:placement, _}}, left} when left > 0 ->
        {:ok, _} = await(fn -> Jobs.host_work(c.jobs) end, &match?(%{work: nil, queued: []}, &1))
        ask(c, run, n + 1, left - 1, opts)

      {answer, _} ->
        {answer, n}
    end
  end

  @doc """
  The ids of the jobs on `host` whose rows name `run` as their run.
  """
  def of_run(c, host, run),
    do: for(%{id: id, host: ^host, run: ^run} <- Jobs.rows(c.jobs), do: id)

  @doc """
  The ids of the jobs of `run` whose rows name `host`.
  """
  def rows_on(c, host, run) do
    for %{id: id, host: ^host} <- Jobs.rows(c.jobs), String.starts_with?(id, run <> "-"), do: id
  end

  @doc """
  STOP keeps the host's sshd listening while it answers nothing: a host gone quiet that comes
  back at CONT. Only this test's own sshd, by the pid file it wrote.
  """
  def signal(c, host, sig) do
    pid = c.dir |> Path.join("sshd-#{host}/sshd.pid") |> File.read!() |> String.trim()
    {_, 0} = System.cmd(program!(:kill), ["-#{sig}", pid])
    :ok
  end

  @doc """
  F-399: run `cb`'s first job, alone in its copy, runs on a until its host stops answering and
  its lease is lost; the host then answers and beats again, its job still running there.
  """
  def lost_on_a(c, opts) do
    me = self()
    Agent.update(c.world, &%{&1 | beats: Map.delete(&1.beats, "b")})
    spawn_link(fn -> send(me, {:old, run(c, "wait-cb-1", opts.(lease_read: 300))}) end)
    {:ok, _} = running(c, "wait-cb-1")
    %{lease: fence} = row(c, "wait-cb-1")
    signal(c, "a", "STOP")
    Agent.update(c.world, &%{&1 | now: &1.now + 200_000})
    assert_receive {:old, {:unknown, {:lost, ^fence}}}, scaled(10_000)
    signal(c, "a", "CONT")
    beat(c, "a")
  end

  # F-913, `LostJob.tla`: a run's lost job whose host is back while the newer job is not sent.
  # Its job on b waits in the template's migration for the test's `go-migrate`: granted, its
  # host written on its row, and nothing sent.
  defp gated(c) do
    gate = Path.join(c.dir, "go-migrate")

    migrate =
      ~s|: > "#{c.dir}/migrating"; #{shell_until_file(gate)}; | <>
        "for f in migrations/*.sql; do #{program!(:psql)} -X -q -f \"$f\" || exit 1; done"

    %{template: ["migrations"], migrate: [program!(:sh), "-c", migrate]}
  end

  @doc """
  The run `cb` with its first job lost on a, back and running, and its second granted on b, not sent.
  """
  def granted_on_b(c) do
    cb = fn more ->
      pool([where: %{project: "p", name: "cb"}, alone: true, run: "cb"] ++ more)
    end

    lost_on_a(c, cb)
    beat(c, "b", free_cores: 1)
    me = self()
    spawn_link(fn -> send(me, {:new, run(c, "cb-2", cb.(db: gated(c)))}) end)
    migrating = Path.join(c.dir, "migrating")
    {:ok, _} = await(fn -> if File.exists?(migrating), do: {:ok, :granted} end, scaled(10_000))
    assert %{state: "asked", host: "b", lease: lease} = row(c, "cb-2")
    assert is_integer(lease)
  end

  @doc """
  The row of job `id`, once it no longer runs.
  """
  def settled(c, id) do
    ended = fn ->
      Jobs.cue(c.jobs, %{topic: "jobs"})
      with %{state: state} = row when state != "running" <- row(c, id), do: {:ok, row}
    end

    {:ok, row} = await(ended, scaled(5_000))
    row
  end

  @doc """
  The older job dies with no exit while the newer one is not sent, and its host says so.
  """
  def dies_on_a(c) do
    granted_on_b(c)
    record = Path.join([c.dir, "a", "jobs", "wait-cb-1.pid"])
    [wrapper | _] = record |> File.read!() |> String.split()
    {_, 0} = System.cmd(program!(:kill), ["-KILL", "--", "-" <> wrapper])
    assert %{state: "lost", late: "owed", stale: nil} = settled(c, "wait-cb-1")
    assert {:ok, _} = released(c, "wait-cb-1")
    assert {:ok, :none} = Jobs.result(c.jobs, "cb")
  end
end
