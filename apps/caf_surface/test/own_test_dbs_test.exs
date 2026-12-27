defmodule CodingAgentFramework.OwnTestDbsTest do
  # F-705: the tree wires `kill_own` and `test_db_reset` into `MCP`, and an agent of a project
  # with `test_dbs` launches with its own `CAF_DB_PREFIX`. The whole tree under this test's own
  # home, tmux server and ports, the headless stand-in for Claude Code, and a stand-in `psql`.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Config, HeadlessStandIn, Mains, MCP, Operator, TestDbs, Tmux}
  alias CodingAgentFramework.{Tracker, Waits}
  alias CodingAgentFramework.Sessions.Table

  setup do
    dir = test_dir()
    git = [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_NOSYSTEM", "1"}]

    repo = fn name ->
      repo = Path.join(dir, name)
      {_, 0} = System.cmd(program!(:git), ["init", "-q", "-b", "main", repo], env: git)
      commit = ["-C", repo, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "i"]
      {_, 0} = System.cmd(program!(:git), commit ++ ["--allow-empty"], env: git)
      repo
    end

    psql = psql!(dir)
    project = %{trunk: "main", setup: [], setup_timeout: scaled(10_000), env: %{"HOME" => dir}}
    project = Map.merge(project, %{branches: ~r/\Aunit\//, cap: 2})
    dbs = %{psql: psql, socket: dir, port: "5432", timeout: scaled(10_000)}

    projects = %{
      "app" => Map.merge(project, %{origin: repo.("app"), test_dbs: dbs}),
      "web" => Map.put(project, :origin, repo.("web"))
    }

    home = Path.join(dir, "home")
    instance = instance_name("own-dbs")

    fields = [
      home: home,
      instance: instance,
      programs: programs().paths,
      accounts: ["work"],
      projects: projects,
      mains: %{"app-main" => "app", "web-main" => "web"},
      ports: %{intake: free_port(), mcp: free_port()},
      claude: HeadlessStandIn.write!(dir, :on_message),
      env: %{home: dir, path: "/nonexistent", term: "xterm-256color", lang: "C.UTF-8"},
      user: user(),
      interval: 200,
      undeclared_cues: :raise,
      pressure: calm_pressure(dir)
    ]

    {:ok, config} = Config.new(fields)
    File.mkdir_p!(home)
    {:ok, server} = CodingAgentFramework.server(config)
    on_exit(fn -> Tmux.kill_server(server) end)
    on_exit(fn -> end_recorded(dir) end)
    {:ok, sessions} = Table.open(Path.join(home, "caf.db"))
    %{config: config, dir: dir, home: home, sessions: sessions, fields: fields}
  end

  # Plays the server's `psql`: it logs each run's arguments, lists one database under the
  # prefix the listing's SQL names, and counts no other session on it.
  defp psql!(dir) do
    path = Path.join(dir, "psql")

    File.write!(path, """
    #!#{program!(:sh)}
    for a do last=$a; done
    printf '%s\\n' "$*" >> '#{dir}/psql.log'
    case $last in
      "SELECT datname"*) p=${last#*= \\'}; p=${p%%\\'*}; printf '%sapp_test|UTF8|C|C\\n' "$p" ;;
      "SELECT count"*) echo 0 ;;
    esac
    """)

    File.chmod!(path, 0o755)
    path
  end

  defp start(config) do
    parts = CodingAgentFramework.parts(start_supervised!({CodingAgentFramework, config}))

    for project <- ~w(app web) do
      ready = fn ->
        with {:ok, %{state: s}} = r when s != "ready" <- Mains.checkout(parts.mains, project),
             do: {:not_ready, r}
      end

      assert {:ok, _} = await(ready, scaled(20_000))
    end

    parts
  end

  defp instance(ctx), do: String.trim(File.read!(Path.join(ctx.home, "parts/jobs/instance")))

  test "kill_own reaches Own through the surface", ctx do
    parts = start(ctx.config)
    # A run id no job has is refused by `Own`'s proof, not `:no_own`: the checker is wired.
    assert MCP.call(parts.mcp, "app-main", "kill_own", %{"run_id" => "run-none"}) ==
             {:refused, {:no_run, "run-none"}}
  end

  # F-983: `Delegates` reads the open tool calls of an agent from the tree's own `MCP`.
  test "a tool call whose outcome comes later is open work to Delegates", ctx do
    parts = start(ctx.config)
    {:ok, db} = MCP.Table.open(Path.join(ctx.home, "parts/mcp/mcp.db"))
    id = MCP.Table.called(db, "app-main", "records", "{}")
    ends = state_of(parts.delegates).run_ends
    assert ends.("app-main", scaled(5_000)) == {:ok, []}
    :ok = MCP.Table.later(db, id, "{}", nil)
    assert ends.("app-main", scaled(5_000)) == {:ok, ["call:#{id}"]}
  end

  # F-888: the tree starts `Waits`, whose kinds read its own `Jobs`, `Runs.Follow` and `ps`.
  test "a held wait ends with its process and wakes its agent; the operator cancels one", ctx do
    parts = start(ctx.config)
    instance = ctx.config.instance
    {:ok, _} = CodingAgentFramework.subscribe(instance, ["waits"])
    hold = &MCP.call(parts.mcp, "app-main", "hold_wait", %{"on" => &1, "timeout" => 3_600_000})
    assert hold.(%{"run" => "run-none"}) == {:refused, {:no_run, "run-none"}}
    assert hold.(%{"job" => "job-none"}) == {:refused, {:no_job, "job-none"}}
    service = %{"service" => "none", "until" => "exit"}
    assert hold.(service) == {:refused, {:no_service, "none"}}

    # It ends once the port that holds its input closes.
    port = Port.open({:spawn_executable, program!(:sh)}, args: ["-c", "read x"])
    {:os_pid, pid} = Port.info(port, :os_pid)
    assert {:ok, %{held: %{id: id}}} = hold.(%{"pid" => pid})
    assert_receive {:caf_cue, %{topic: "waits", ids: [^id]}}, scaled(5_000)

    assert {:ok, [%{id: ^id, agent: "app-main", on: %{"pid" => ^pid}}]} =
             CodingAgentFramework.waits(instance)

    # The tree shows it from the same row, and no longer once it ended.
    in_tree = fn wanted ->
      fn ->
        with {:ok, %{agents: agents}} <- Tracker.agents(parts.tracker, all: true),
             %{held_waits: held} <- Enum.find(agents, &(&1.name == "app-main")),
             ^wanted <- Enum.map(held, &{&1.id, &1.on}),
             do: {:ok, held},
             else: (other -> {:not_ready, other})
      end
    end

    assert {:ok, _} = await(in_tree.([{id, %{"pid" => pid}}]), scaled(20_000))
    Port.close(port)

    told = fn ->
      send(parts.waits, :look)
      row = Waits.Table.row(ctx.sessions, ctx.config.workstation, id)
      if row.told, do: {:ok, row}, else: {:not_ready, row}
    end

    assert {:ok, %{state: "ended", told: "told"}} = await(told, scaled(20_000))
    assert CodingAgentFramework.waits(instance, "app-main") == {:ok, []}
    assert {:ok, []} = await(in_tree.([]), scaled(20_000))

    assert {:ok, %{held: %{id: id}}} = hold.(%{"pid" => String.to_integer(System.pid())})
    assert Operator.cancel_wait(parts.mcp, id) == {:ok, {:canceled, id}}
    assert CodingAgentFramework.waits("nope") == {:refused, :no_instance}
  end

  defmodule AppStart do
    @moduledoc false
    # The app's start, as a file holds it.
    @behaviour CodingAgentFramework.Waits.Kind

    @impl true
    def needs, do: ["since"]

    @impl true
    def take(%{"app-start" => "app", "since" => since}, opts) do
      case says(since, opts) do
        :open -> {:ok, since}
        ended -> ended
      end
    end

    @impl true
    def read(marks, opts), do: Map.new(marks, fn {since, _} -> {since, says(since, opts)} end)

    defp says(since, opts) do
      case File.read!(opts[:file]) do
        ^since -> :open
        now -> {:ended, "The app runs since #{now}."}
      end
    end
  end

  # F-888: a kind of the app's own, from the config to the wake.
  test "an agent waits for the app's next start, past the start it names", ctx do
    file = Path.join(ctx.dir, "started")
    File.write!(file, "s1")
    kinds = %{"app-start" => {AppStart, file: file}}
    {:ok, config} = Config.new(ctx.fields ++ [wait_kinds: kinds])
    parts = start(config)
    hold = &MCP.call(parts.mcp, "app-main", "hold_wait", %{"on" => &1, "timeout" => 3_600_000})
    on = %{"app-start" => "app"}

    assert hold.(%{"x" => 1}) == {:refused, {:no_kind, ~w(app-start job line pid run service)}}
    assert hold.(%{"line" => "^ready"}) == {:refused, {:needs, ~w(file from)}}
    # A read alone cannot tell the new start from the one that runs.
    assert hold.(on) == {:refused, {:needs, ["since"]}}

    assert {:ok, %{ended: %{text: "The app runs since s1."}}} =
             hold.(Map.put(on, "since", "s0"))

    assert {:ok, %{held: %{id: id}}} = hold.(Map.put(on, "since", "s1"))
    File.write!(file, "s2")

    told = fn ->
      send(parts.waits, :look)
      row = Waits.Table.row(ctx.sessions, config.workstation, id)
      if row.told, do: {:ok, row}, else: {:not_ready, row}
    end

    assert {:ok, %{state: "ended", text: text}} = await(told, scaled(20_000))
    assert text == "ended. The app runs since s2."
  end

  test "only an agent that ended for good loses its waits", ctx do
    parts = start(ctx.config)
    ended = state_of(parts.waits).ended
    row = Table.get(ctx.sessions, ctx.config.workstation, "app-main")

    for status <- ~w(running stopped refused) do
      Table.update(ctx.sessions, row.id, status: status)
      assert {status, ended.(["app-main", "no-row"])} == {status, {:ok, []}}
    end

    Table.update(ctx.sessions, row.id, status: "ended")
    assert ended.(["app-main", "no-row"]) == {:ok, ["app-main"]}
  end

  test "test_db_reset is offered and resets the caller's own databases; another project's " <>
         "agent is refused",
       ctx do
    parts = start(ctx.config)
    assert "test_db_reset" in Enum.map(MCP.tools(parts.mcp, "app-main"), & &1.name)

    prefix = TestDbs.prefix(instance(ctx), "app-main")
    name = prefix <> "app_test"

    assert MCP.call(parts.mcp, "app-main", "test_db_reset", %{"all_own" => true}) ==
             {:ok, %{prefix: prefix, reset: [name]}}

    log = File.read!(Path.join(ctx.dir, "psql.log"))
    assert log =~ ~s(-h #{ctx.dir} -p 5432 -d postgres)
    assert log =~ ~s(DROP DATABASE "#{name}")

    # `web` declares no server: its agent reaches none, and nothing ran for it.
    assert MCP.call(parts.mcp, "web-main", "test_db_reset", %{"all_own" => true}) ==
             {:refused, :no_test_dbs}

    assert File.read!(Path.join(ctx.dir, "psql.log")) == log
  end

  test "a project with no test_dbs offers no test_db_reset", ctx do
    projects = Map.new(ctx.config.projects, fn {n, p} -> {n, Map.delete(p, :test_dbs)} end)
    parts = start(%{ctx.config | projects: projects})
    refute "test_db_reset" in Enum.map(MCP.tools(parts.mcp, "app-main"), & &1.name)

    assert MCP.call(parts.mcp, "app-main", "test_db_reset", %{"all_own" => true}) ==
             {:refused, :no_test_dbs}
  end

  test "a project's test_dbs out of shape is refused, naming the project and the key", ctx do
    good = ctx.config.projects["app"].test_dbs

    for {dbs, why} <- [
          {Map.put(good, :psql, "psql"), :psql},
          {Map.put(good, :socket, "run/pg"), :socket},
          {Map.put(good, :port, 5432), :port},
          {Map.put(good, :timeout, 0), :timeout},
          {Map.delete(good, :timeout), :timeout},
          {Map.put(good, :user, "caf"), {:unknown, :user}},
          {[psql: "/bin/psql"], :not_a_map}
        ] do
      projects = put_in(ctx.fields[:projects], ["app", :test_dbs], dbs)

      assert Config.new(Keyword.put(ctx.fields, :projects, projects)) ==
               {:refused, {:bad, :test_dbs, {"app", why}}}
    end
  end

  # The environment is read from `/proc/<pid>/environ`, which a macOS host has not.
  @tag :linux_proc
  test "an agent of a project with test_dbs launches with its CAF_DB_PREFIX; one without, none",
       ctx do
    parts = start(ctx.config)

    app = launched_env(ctx, parts, "app-main", "app")
    web = launched_env(ctx, parts, "web-main", "web")

    {:ok, %{delegate: delegate}} = app.started
    assert app.env["CAF_DB_PREFIX"] == TestDbs.prefix(instance(ctx), delegate)
    refute Map.has_key?(web.env, "CAF_DB_PREFIX")
    # The launch's own variables are still there.
    assert web.env["HOME"] == ctx.dir and app.env["HOME"] == ctx.dir
  end

  # Starts one delegate of `project` under `main`, and reads the environment its stand-in was
  # started with, from `/proc`, by a pid it recorded: the stand-in and its subshells, which
  # share it.
  defp launched_env(ctx, parts, main, project) do
    pids = Path.join(ctx.dir, "pids")
    before = MapSet.new(File.ls!(pids))
    args = %{"project" => project, "branch" => "unit/one", "model" => "opus", "brief" => "Go."}
    started = MCP.call(parts.mcp, main, "start_delegate", args)
    assert {:ok, %{delegate: _}} = started

    {:ok, environ} =
      await(
        fn ->
          new = MapSet.difference(MapSet.new(File.ls!(pids)), before)

          Enum.find_value(new, fn pid ->
            case File.read("/proc/#{pid}/environ") do
              {:ok, environ} -> {:ok, environ}
              {:error, _} -> nil
            end
          end)
        end,
        scaled(20_000)
      )

    env =
      for pair <- String.split(environ, <<0>>, trim: true),
          [k, v] <- [String.split(pair, "=", parts: 2)],
          into: %{},
          do: {k, v}

    %{started: started, env: env}
  end
end
