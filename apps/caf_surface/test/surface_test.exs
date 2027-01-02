defmodule CodingAgentFramework.SurfaceTest do
  # The whole tree under this test's own framework home, with its own tmux server and ports,
  # and the headless stand-in for Claude Code. The test sends no cue: what moves the rows is the
  # tree's own wiring.
  use ExUnit.Case, async: true

  # A stop's exit press bound, the tree's `press:` (F-828b).
  @press 60_000

  doctest CodingAgentFramework.Config
  doctest CodingAgentFramework.Endpoint

  doctest CodingAgentFramework,
    only: [child_spec: 1, resources: 1, job_units: 3, program_launch: 2, handover_safe: 1]

  import CodingAgentFramework.TestHost
  @subject_restart_wait 100
  @subject_intake_shutdown 20_000
  @subject_mcp_shutdown 500

  alias CodingAgentFramework.{Accounts, ClaudeCLI, Cues, HeadlessStandIn, Jobs, Mailbox, MCP}
  alias CodingAgentFramework.{Mains, Services, ScopeStandIn, ScreenStandIn, Shell}
  alias CodingAgentFramework.{Delegates, Operator, Scheduler, Tmux, Tracker}
  alias CodingAgentFramework.Acts

  # The whole line a waiting wrapper prints once the drain answers it `retry`.
  @stopping ~r/^caf-run: not granted yet \(stopping\); asking again for up to \d+ s\n/m
  alias CodingAgentFramework.Config
  alias CodingAgentFramework.Intake.OwedCalls
  alias CodingAgentFramework.Sessions.{Agents, Table}
  alias CodingAgentFramework.Store

  test "the app reads the limits' history and the waits from the store's file" do
    home = test_dir()
    path = Path.join(home, "caf.db")
    {:ok, _} = CodingAgentFramework.Usage.Table.open(path)
    config = struct(Config, home: home)

    assert CodingAgentFramework.usage_history(config, []) == {:ok, %{rows: [], next: nil}}
    assert CodingAgentFramework.limit_waits(config, []) == {:ok, %{rows: [], next: nil}}
  end

  setup do
    dir = test_dir()
    repo = Path.join(dir, "repo")
    git = [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_NOSYSTEM", "1"}]
    {_, 0} = System.cmd(program!(:git), ["init", "-q", "-b", "main", repo], env: git)
    commit = ["-C", repo, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "i"]
    {_, 0} = System.cmd(program!(:git), commit ++ ["--allow-empty"], env: git)

    # The project's repository: Mains clones its checkout from it, under the home.
    # A delegate's start must see its first event within 30 s and `setup_timeout`, and the
    # stand-in's start is work a loaded host slows (F-701).
    project = %{origin: repo, trunk: "main", setup: [], setup_timeout: scaled(10_000)}
    project = Map.merge(project, %{env: %{"HOME" => dir}, branches: ~r/\Aunit\//, cap: 2})
    # A home with a space, as macOS's `~/Library/Application Support/<app>/framework` is
    # (F-169, F-175).
    home = Path.join([dir, "Application Support", "app", "framework"])

    instance = instance_name("surface")

    fields = [
      home: home,
      instance: instance,
      programs: programs().paths,
      accounts: ["work"],
      projects: %{"app" => project},
      mains: %{"app-main" => "app"},
      ports: %{intake: free_port(), mcp: free_port()},
      claude: HeadlessStandIn.write!(dir, :on_message),
      env: %{home: dir, path: "/nonexistent", term: "xterm-256color", lang: "C.UTF-8"},
      user: user(),
      interval: 200,
      undeclared_cues: :raise,
      # The host's own stall times would bar leases on a loaded host (F-331).
      pressure: calm_pressure(dir)
    ]

    {:ok, config} = Config.new(fields)

    # A new home: no account has a reading, and a start still picks one (F-147).
    File.mkdir_p!(home)
    {:ok, server} = CodingAgentFramework.server(config)
    on_exit(fn -> Tmux.kill_server(server) end)
    on_exit(fn -> end_recorded(dir) end)
    {:ok, sessions} = Table.open(Path.join(home, "caf.db"))
    %{config: config, i: instance, fields: fields, sessions: sessions, dir: dir, home: home}
  end

  defp start(config) do
    parts = CodingAgentFramework.parts(start_supervised!({CodingAgentFramework, config}))

    keys =
      ~w(home_keeper home reaper names let_go cues inlet usage stream intake intake_http sampler sessions acts)a

    keys =
      keys ++ ~w(watch recoveries tracker scheduler delegates mover mailbox hosts copies jobs)a

    keys =
      keys ++
        ~w(services follows logins intake_drain scheduler_drain runs_follow runs_drain runs_results)a

    keys =
      keys ++
        ~w(prompts prompts_reader mains absent_mains limits stuck_backgrounds hooks_silent)a ++
        ~w(interventions records mcp mcp_http ends refusals pane_watch feed_agents reconnects)a ++
        ~w(login_events backgrounds waits settings)a

    # A part per records repo the config declares (F-492).
    keys = keys ++ for(name <- Map.keys(config.repo_acts), do: {:repo_acts, name})

    assert Enum.sort(Map.keys(parts)) ==
             Enum.sort(keys ++ [:registry, :transcripts])

    assert Enum.all?(Map.values(parts), &(is_pid(&1) and Process.alive?(&1)))

    # The project's checkout, cloned at the start, before a delegate's worktree is made from it.
    ready = fn ->
      with {:ok, %{state: state}} = r when state != "ready" <- Mains.checkout(parts.mains, "app"),
           do: {:not_ready, r}
    end

    assert {:ok, _} = await(ready, scaled(20_000))
    # The tree's rows are read after its start (F-866).
    assert {:ok, _} = await(fn -> Tracker.agents(parts.tracker) end, scaled(20_000))
    parts
  end

  # The tree as `agents()` answers it, once both delegates have given their reports.
  defp settled(parts, ctx) do
    await(
      fn ->
        {:ok, tree} = MCP.operate(parts.mcp, "agents", %{"full" => true})
        delegates = Enum.filter(tree.agents, &(&1.kind == "delegate"))
        rows = for d <- delegates, do: Table.get(ctx.sessions, "ws", d.name)

        if length(delegates) == 2 and Enum.all?(delegates, &(&1.state == "idle")) and
             Enum.all?(rows, &(&1.status == "running")),
           do: {:ok, tree}
      end,
      scaled(20_000)
    )
  end

  # F-219, from F-200's new-4: `caf_mcp` does not use `caf_cli`, so the surface, which has both,
  # hands it the one list, and this is where the two are checked as one.
  test "the MCP tools offer ClaudeCLI's efforts as the enum of their effort", ctx do
    parts = start(ctx.config)

    efforts =
      for %{name: name, inputSchema: %{properties: %{effort: effort}}} <-
            MCP.tools(parts.mcp, "app-main"),
          do: {name, effort}

    assert Enum.map(efforts, &elem(&1, 0)) == ~w(start_delegate run_delegate start_main)

    for {_name, effort} <- efforts do
      assert %{type: "string", enum: enum} = effort
      assert enum == ClaudeCLI.efforts()
    end
  end

  # F-923: without them a copy that changes worktrees keeps nothing, and no copy is above a number.
  test "what a project says of its copies reaches Copies", ctx do
    keep = %{own: ["_build", "deps"]}
    says = &Map.merge(&1, %{copy_keep: keep, copies: 3})
    {:ok, config} = Config.new(update_in(ctx.fields, [:projects, "app"], says))

    assert %{keeps: %{"app" => ^keep}, numbers: %{"app" => 3}} =
             state_of(start(config).copies)
  end

  # F-915, F-1054: each part that gives Claude Code a model has the config's list and its map.
  test "refused_models and replaced_models reach every part that launches or switches", ctx do
    replaced = %{"claude-opus-5-5" => "claude-opus-5-6"}
    parts = start(%{ctx.config | refused_models: ["fable"], replaced_models: replaced})

    for part <- ~w(sessions mailbox delegates mains mover)a do
      assert %{refused_models: ["fable"], replaced_models: ^replaced} = state_of(parts[part])
    end

    refused = {:refused, {:model_refused, "claude-fable-5-2"}}
    args = %{"project" => "app", "name" => "app-two", "brief" => "Go."}
    args = Map.put(args, "model", "claude-fable-5-2")
    assert MCP.call(parts.mcp, "app-main", "start_main", args) == refused

    args = Map.put(args, "model", "claude-opus-5-5")
    refused = {:refused, {:model_replaced, "claude-opus-5-5", "claude-opus-5-6"}}
    assert MCP.call(parts.mcp, "app-main", "start_main", args) == refused
  end

  test "a declared main session starts its first delegate through MCP; a restart settles",
       ctx do
    parts = start(ctx.config)

    # The main session is a root of the tree before it has any delegate.
    for branch <- ~w(unit/one unit/two) do
      assert {:ok, %{delegate: "app-" <> _}} =
               MCP.call(parts.mcp, "app-main", "start_delegate", args(branch))
    end

    {:ok, tree} = settled(parts, ctx)

    assert [
             %{name: "app-main", kind: "main", parent: nil},
             %{name: "app-unit-one", parent: "app-main", account: "work"},
             %{name: "app-unit-two", parent: "app-main", account: "work"}
           ] = tree.agents

    # Each delegate's launch names its own MCP config after the account's, and its token
    # calls as that delegate.
    for name <- ~w(app-unit-one app-unit-two) do
      argv = HeadlessStandIn.argv(ctx.dir, Table.get(ctx.sessions, "ws", name).session_id)
      own = Path.join([ctx.home, "parts/mcp/agents", name <> ".json"])

      assert [_account, ^own, "--strict-mcp-config" | _] =
               Enum.drop_while(argv, &(&1 != "--mcp-config")) |> tl()

      %{"mcpServers" => %{"caf" => %{"headers" => %{"x-caf-token" => token}}}} =
        JSON.decode!(File.read!(own))

      assert MCP.who(parts.mcp, token) == {:ok, name}
    end

    {:ok, pids} = pids(ctx)
    secret = hook_secret(ctx.home)
    assert secret == File.read!(Path.join(ctx.home, "intake.secret"))

    # A restart on the same home: the parts read their tables again, `Sessions` adopts the
    # held delegates, which ran on, and the tree comes back the same. The hooks' secret is the
    # home's, so the held delegates' hooks are still taken.
    :ok = stop_supervised({CodingAgentFramework, ctx.i})
    parts = start(ctx.config)
    {:ok, again} = settled(parts, ctx)
    assert Enum.map(again.agents, & &1.name) == Enum.map(tree.agents, & &1.name)
    assert pids(ctx) == {:ok, pids}
    assert hook_secret(ctx.home) == secret

    # The rows came back with the start: a third delegate is past the parent's cap of two. Their
    # reports are taken but never delivered to the declared main session, which runs no
    # process, so each is still busy and holds its slot (F-437).
    {:ok, ddb} = Delegates.Table.open(Path.join(ctx.home, "caf.db"))

    {:ok, rows} =
      await(fn ->
        rows = Delegates.Table.rows(ddb, "ws")
        if length(rows) == 2 and Enum.all?(rows, &(&1.report == "taken")), do: {:ok, rows}
      end)

    # F-505: the refusal names each holder and why, and the tool's JSON text carries them.
    assert {:refused, {:cap, 2, holders}} =
             refusal = MCP.call(parts.mcp, "app-main", "start_delegate", args("unit/three"))

    names = rows |> Enum.map(& &1.name) |> Enum.sort()
    assert holders |> Enum.map(& &1.name) |> Enum.sort() == names
    assert Enum.all?(holders, &(&1.why == :busy_after_report))

    assert %{"refused" => ["cap", 2, [%{"why" => "busy_after_report"}, _]]} =
             JSON.decode!(JSON.encode!(MCP.json(refusal)))
  end

  # F-433: every session starts with the shared settings, under the framework's own.
  test "a delegate's launch reads the shared Claude Code settings; a config's own value wins",
       ctx do
    parts = start(ctx.config)

    name =
      started!(MCP.call(parts.mcp, "app-main", "start_delegate", args("unit/settings")))

    {:ok, argv} =
      await(fn ->
        with %{session_id: sid} <- Table.get(ctx.sessions, "ws", name),
             do: ok(HeadlessStandIn.argv(ctx.dir, sid))
      end)

    [file | _] = Enum.drop_while(argv, &(&1 != "--settings")) |> tl()
    launched = JSON.decode!(File.read!(file))

    assert Map.take(launched, Map.keys(Config.claude_settings())) == %{
             "autoCompactWindow" => 300_000,
             "cleanupPeriodDays" => 3650,
             "feedbackSurveyRate" => 0
           }

    # F-895: the live ones are in the account's own settings, which running sessions read again.
    live = %{"workflowKeywordTriggerEnabled" => false, "awaySummaryEnabled" => false}
    user = Path.join([ctx.home, "accounts", "work", "claude", "settings.json"])
    assert Map.take(JSON.decode!(File.read!(user)), Map.keys(live)) == live
    # F-1053: this one is in both, for a session that has no launch file.
    assert %{"cleanupPeriodDays" => 3650} = JSON.decode!(File.read!(user))

    # The framework's own keys are there beside them.
    assert %{"autoContinueAtUsageLimit" => true, "remoteControlAtStartup" => false} = launched
    assert %{"hooks" => %{"Stop" => _}, "includeGitInstructions" => false} = launched

    # F-895: the start declared its config. An act the config never has comes meanwhile.
    at = %{db: Path.join(ctx.home, "caf.db"), host: "ws"}
    act = %{"theme" => "dark", "awaySummaryEnabled" => true}
    assert {:ok, 2} = CodingAgentFramework.apply_settings(ctx.i, act, by: "operator")

    # The running tree writes it: the live key into the account's file, the rest for a start.
    {:ok, _} =
      await(fn ->
        case JSON.decode!(File.read!(user)) do
          %{"awaySummaryEnabled" => true, "cleanupPeriodDays" => 3650} = held -> {:ok, held}
          held -> {:not_yet, held}
        end
      end)

    # The delegate that runs, by the config or the instance's name.
    for instance <- [ctx.config, ctx.i] do
      assert {:ok, %{declared: %{rev: 2, by: "operator"}, agents: %{^name => state}}} =
               CodingAgentFramework.settings_state(instance)

      assert %{account: "work", state: _, old: _} = state
    end

    assert CodingAgentFramework.settings_state("no-such") == {:refused, :no_instance}
    parent = Path.join([Path.dirname(user), "framework", "parent.settings.json"])
    assert %{"theme" => "dark", "hooks" => %{"Stop" => _}} = JSON.decode!(File.read!(parent))
    refused = {:refused, {:config_only, ["hooks"]}}
    assert CodingAgentFramework.apply_settings(ctx.i, %{"hooks" => %{}}, by: "a") == refused

    assert CodingAgentFramework.apply_settings(ctx.i, %{"autoCompactWindow" => 1}, by: "a") ==
             {:refused, {:bad, :claude_settings, {:autoCompactWindow, 1}}}

    # F-1055: how long chats are kept is the config's alone.
    assert CodingAgentFramework.apply_settings(ctx.i, %{"cleanupPeriodDays" => 4000}, by: "a") ==
             {:refused, {:config_only, ["cleanupPeriodDays"]}}

    # A person's own larger value.
    held = user |> File.read!() |> JSON.decode!() |> Map.put("cleanupPeriodDays", 4000)
    File.write!(user, JSON.encode!(held))

    # A start with a config of its own: the account's files carry its value, and the defaults it
    # does not name.
    :ok = stop_supervised({CodingAgentFramework, ctx.i})
    own = %{"autoCompactWindow" => 450_000, "feedbackSurveyRate" => nil}
    # It names an account more, which this start prepares for the first time.
    fields = Keyword.merge(ctx.fields, claude_settings: own, accounts: ["work", "later"])
    {:ok, config} = Config.new(fields)
    start(config)
    later = Path.join([ctx.home, "accounts", "later", "claude", "settings.json"])
    assert %{"cleanupPeriodDays" => 3650} = JSON.decode!(File.read!(later))
    # A larger value is never lowered.
    assert %{"cleanupPeriodDays" => 4000} = JSON.decode!(File.read!(user))
    {:ok, accounts} = Accounts.new(ctx.home, ["work"])
    {:ok, dir} = Accounts.config_dir(accounts, "work")

    for which <- ~w(parent delegate) do
      account = JSON.decode!(File.read!(Path.join([dir, "framework", which <> ".settings.json"])))

      assert %{
               "autoCompactWindow" => 450_000,
               "autoContinueAtUsageLimit" => true
             } = account

      refute Map.has_key?(account, "feedbackSurveyRate")
      refute Map.has_key?(account, "awaySummaryEnabled")
    end

    assert Map.take(JSON.decode!(File.read!(user)), Map.keys(live)) == live
    assert {:ok, %{replaced: :not_stored, by: "operator"}} = Accounts.Declared.get(at, 2)
    assert {:ok, %{rev: 3, settings: declared}} = Accounts.Declared.newest(at)
    assert declared["autoCompactWindow"] == 450_000
    refute Map.has_key?(declared, "theme")
  end

  # F-446: a kind's settings reach that kind's account file alone; a delegate's launch reads
  # its own kind's file.
  test "a main-only allow rule is in the main session's file, not a delegate's launch", ctx do
    stop = %{"permissions" => %{"allow" => ["mcp__caf__stop"]}}
    # A shared default turned off for delegates alone (F-446's new-1).
    off = %{"theme" => "light", "autoCompactWindow" => nil}
    kinds = %{main: stop, delegate: off}
    {:ok, config} = Config.new(Keyword.put(ctx.fields, :claude_settings_by_kind, kinds))
    parts = start(config)
    {:ok, accounts} = Accounts.new(ctx.home, ["work"])
    {:ok, dir} = Accounts.config_dir(accounts, "work")
    file = &JSON.decode!(File.read!(Path.join([dir, "framework", &1 <> ".settings.json"])))

    assert file.("parent")["permissions"]["allow"] == [
             "mcp__caf__stop",
             "Artifact",
             "mcp__caf__screen"
           ]

    refute Map.has_key?(file.("parent"), "theme")
    assert file.("delegate")["permissions"]["allow"] == ["Artifact", "mcp__caf__screen"]
    assert file.("delegate")["theme"] == "light"
    assert file.("parent")["autoCompactWindow"] == 300_000
    refute Map.has_key?(file.("delegate"), "autoCompactWindow")

    name = started!(MCP.call(parts.mcp, "app-main", "start_delegate", args("unit/kinds")))

    {:ok, argv} =
      await(fn ->
        with %{session_id: sid} <- Table.get(ctx.sessions, "ws", name),
             do: ok(HeadlessStandIn.argv(ctx.dir, sid))
      end)

    [launched | _] = Enum.drop_while(argv, &(&1 != "--settings")) |> tl()

    assert %{"theme" => "light", "permissions" => %{"allow" => allow}} =
             JSON.decode!(File.read!(launched))

    refute "mcp__caf__stop" in allow
    refute Map.has_key?(JSON.decode!(File.read!(launched)), "autoCompactWindow")
  end

  # F-447: a running main reads its own launch file, not the account's. A tree start rebuilds
  # that file as the main's launch would now, so one an old build wrote with no permissions
  # gets the framework's allow rules, keeps a key only it had, and has the launch's hooks alone.
  test "a tree start rebuilds a live agent's own settings file, keeping its other keys", ctx do
    start(ctx.config)
    :ok = stop_supervised({CodingAgentFramework, ctx.i})
    %{id: id} = Table.get(ctx.sessions, ctx.config.workstation, "app-main")
    :ok = Table.update(ctx.sessions, id, account: "work")
    {:ok, accounts} = Accounts.new(ctx.home, ["work"])
    {:ok, dir} = Accounts.config_dir(accounts, "work")
    path = Path.join([dir, "framework", "agents", "app-main.settings.json"])
    File.mkdir_p!(Path.dirname(path))
    stale = %{"hooks" => [%{"type" => "command", "command" => "stale"}]}
    old = %{"hooks" => %{"Stop" => [stale]}, "theme" => "old", "autoCompactWindow" => 1}
    # A live key an earlier build's launch wrote (F-895).
    old = Map.put(old, "awaySummaryEnabled", false)
    File.write!(path, JSON.encode!(old))

    start(ctx.config)
    rebuilt = JSON.decode!(File.read!(path))

    assert rebuilt["permissions"]["allow"] == ["Artifact", "mcp__caf__screen"]
    assert rebuilt["theme"] == "old"
    refute Map.has_key?(rebuilt, "awaySummaryEnabled")
    # A key the launch writes now is the launch's, and the main's kind is a main's.
    assert rebuilt["autoCompactWindow"] == 300_000
    assert rebuilt["remoteControlAtStartup"] == true
    # The account's hooks first, as a launch puts them, then this start's waiter hook; the old
    # file's hook is gone.
    refute stale in rebuilt["hooks"]["Stop"]
    assert %{"hooks" => [%{"command" => waiter}]} = List.last(rebuilt["hooks"]["Stop"])
    assert waiter =~ "/waiter"
    assert length(rebuilt["hooks"]["Stop"]) > 1
    assert File.ls!(Path.dirname(path)) == ["app-main.settings.json"]
  end

  # F-446: the config's `parts.tracker.open_work` reaches the tree's `Tracker`, so a listed
  # program's flag gives a background command its `until`.
  test "a config's tracker open_work gives a listed program's background command its until",
       ctx do
    open_work = [until_flags: [{"check", "--timeout"}]]
    fields = Keyword.put(ctx.fields, :parts, %{tracker: %{open_work: open_work}})
    {:ok, config} = Config.new(fields)
    parts = start(config)
    name = started!(MCP.call(parts.mcp, "app-main", "start_delegate", args("unit/open")))

    {:ok, sid} =
      await(fn ->
        with %{session_id: sid, status: "running"} when is_binary(sid) <-
               Table.get(ctx.sessions, "ws", name),
             do: {:ok, sid}
      end)

    # A background `bin/check --timeout 30` in the session's transcript, started at `at`, after
    # the session's own start: an item from before it belonged to an earlier process.
    at = System.os_time(:millisecond)
    stamp = at |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()
    input = %{"command" => "bin/check --timeout 30", "run_in_background" => true}
    call = %{"type" => "tool_use", "id" => "tu-1", "name" => "Bash", "input" => input}
    result = %{"type" => "tool_result", "tool_use_id" => "tu-1", "content" => "ok"}

    lines = [
      %{
        "type" => "assistant",
        "timestamp" => stamp,
        "message" => %{"id" => "m-1", "content" => [call]}
      },
      %{
        "type" => "user",
        "timestamp" => stamp,
        "toolUseResult" => %{"backgroundTaskId" => "b1"},
        "message" => %{"content" => [result]}
      }
    ]

    file = Path.join(ctx.dir, sid <> ".jsonl")
    File.write!(file, Enum.map_join(lines, &(JSON.encode!(&1) <> "\n")))
    {:ok, _} = CodingAgentFramework.Transcripts.read(parts.transcripts, [{"work", sid, file}])

    assert {:ok, [%{id: "b1", until: until}]} =
             await(
               fn ->
                 with {:ok, %{agents: agents}} <- Tracker.agents(parts.tracker),
                      %{background_open: [_ | _] = open} <- Enum.find(agents, &(&1.name == name)),
                      do: {:ok, open}
               end,
               scaled(20_000)
             )

    assert until == at + 30_000
  end

  # An app's landing runs through `Jobs` itself (F-171's new-3): no agent's tool runs a job.
  test "a job's late end is kept in its row, told, and cued on jobs", ctx do
    start(ctx.config)
    {:ok, %{ref: _}} = CodingAgentFramework.subscribe(ctx.i, ["jobs"])
    {:ok, jobs} = Jobs.Table.open(Path.join(ctx.home, "parts/jobs/jobs.db"))

    # A job whose call answered `{:unknown, :dropped}`, its end read since: `Jobs` owes it, and
    # on its interval hands it on, which the tree takes as stored in the row.
    row = %{id: "land-1", host: "ws", project: "app", name: "app-land", state: "exited"}
    :ok = Jobs.Table.put(jobs, Map.merge(row, %{code: 3, late: "owed"}))

    assert_receive {:caf_cue, %{topic: "jobs", ids: ["land-1"]}}, scaled(20_000)

    {:ok, _} =
      await(fn -> ok(match?(%{code: 3, late: "told"}, Jobs.Table.get(jobs, "land-1")) || nil) end)
  end

  test "an app's landing job takes its slot and its project's lock in one lease", ctx do
    parts = start(ctx.config)
    {:ok, units} = CodingAgentFramework.job_units(ctx.config, :landing, "app")
    {:ok, %{path: checkout}} = Mains.checkout(parts.mains, "app")
    where = %{host: "ws", project: "app", name: "app-land"}
    lease = %{class: :landing, module: "app", units: units}
    argv = [program!(:sh), "-c", "exit 0"]

    assert {:ok, %{exit: 0}} =
             Jobs.run(parts.jobs, "land-2", where, checkout, argv,
               timeout: scaled(10_000),
               lease: lease
             )

    # Schedule.tla: one lease of both, whose holder is the job's row, released by the monitor
    # once `Jobs` wrote the job's end.
    {:ok, lease} =
      await(fn ->
        case Enum.find(Scheduler.leases(parts.scheduler), &(&1.class == "landing")) do
          %{released_by: "monitor"} = lease -> {:ok, lease}
          _ -> nil
        end
      end)

    assert %{units: %{"slot" => 1, "land:app" => 1}, holder: {"job", "land-2"}} = lease
  end

  # F-195: an app that only leases its jobs runs the tree with no agent part. F-201: its config
  # has only the keys that tree reads, and its programs no gh, ssh or ssh-keygen, since it
  # makes no tool home.
  test "a tree with agents: false starts the lease parts alone, and a job takes its lease",
       ctx do
    programs = Map.drop(ctx.fields[:programs], [:gh, :ssh, :ssh_keygen])
    # Project `app`, whose checkout's folder names the tree its jobs run in (F-615).
    projects = [projects: ctx.fields[:projects]]

    fields = [
      home: ctx.home,
      instance: ctx.i,
      programs: programs,
      env: %{path: "/nonexistent"},
      user: user()
    ]

    {:ok, config} =
      Config.new(fields ++ [agents: false, pressure: ctx.fields[:pressure]] ++ projects)

    parts = CodingAgentFramework.parts(start_supervised!({CodingAgentFramework, config}))
    assert Enum.sort(Map.keys(parts)) == Enum.sort([:home_keeper, :home | Config.agentless()])

    {:ok, units} = CodingAgentFramework.job_units(config, :heavy, "app")
    where = %{host: "ws", project: "app", name: "app-heavy"}
    lease = %{class: :heavy, module: "app", units: units}
    argv = [program!(:sh), "-c", "exit 0"]
    # The project's own repository: no checkout is cloned, since `Mains` does not run.
    repo = Path.join(ctx.dir, "repo")

    assert {:ok, %{exit: 0}} =
             Jobs.run(parts.jobs, "heavy-1", where, repo, argv,
               timeout: scaled(10_000),
               lease: lease
             )

    {:ok, lease} =
      await(fn ->
        case Enum.find(Scheduler.leases(parts.scheduler), &(&1.holder == {"job", "heavy-1"})) do
          %{released_by: "monitor"} = lease -> {:ok, lease}
          _ -> nil
        end
      end)

    assert %{units: %{"slot" => 1}, holder: {"job", "heavy-1"}} = lease

    # Nothing an agent needs was made: no hooks' secret, no heavy commands' wrapper, no
    # account's settings, and the agent rows' reader answers none.
    for path <- ["intake.secret", "bin/caf-run", "accounts", "gh", "git", "ssh"],
        do: refute(File.exists?(Path.join(ctx.home, path)), path)

    assert CodingAgentFramework.agent_rows(config) == {:ok, %{agents: [], delegates: []}}
    # By the instance's name, as `subscribe/2` takes it (F-201).
    assert CodingAgentFramework.agent_rows(ctx.i) == {:ok, %{agents: [], delegates: []}}
    assert CodingAgentFramework.agent_rows("none") == {:refused, :no_instance}
  end

  # F-273: the tree's one `Scheduler`, which every lease asks, reads the app's `pressure:`.
  test "the tree's one Scheduler reads the config's pressure thresholds", ctx do
    programs = Map.drop(ctx.fields[:programs], [:gh, :ssh, :ssh_keygen])
    dir = Path.join(ctx.dir, "psi")
    File.mkdir_p!(dir)
    for f <- ~w(cpu memory io), do: File.write!(Path.join(dir, f), "some total=0\nfull total=0\n")
    meminfo = Path.join(dir, "meminfo")
    File.write!(meminfo, "MemTotal: 1000 kB\nMemAvailable: 900 kB\n")
    pressure = [source: :psi, dir: dir, meminfo: meminfo, full: 0.05]

    fields = [
      home: ctx.home,
      instance: ctx.i,
      programs: programs,
      env: %{path: "/nonexistent"},
      user: user()
    ]

    {:ok, config} = Config.new(fields ++ [agents: false, pressure: pressure])
    sup = start_supervised!({CodingAgentFramework, config})
    parts = CodingAgentFramework.parts(sup)

    schedulers =
      for {_, pid, _, _} <- Supervisor.which_children(sup),
          is_pid(pid),
          {:dictionary, d} = Process.info(pid, :dictionary),
          d[:"$initial_call"] == {Scheduler, :init, 1},
          do: pid

    assert schedulers == [parts.scheduler]
    assert %{source: :psi, psi: ^dir, pressure: %{opts: opts}} = state_of(parts.scheduler)
    assert opts[:full] == 0.05
    assert %{level: :ok, source: :psi} = Scheduler.pressure(parts.scheduler)

    # The panel's pressure carries the threshold the app set, once a span was read (F-300).
    {:ok, shares} =
      await(
        fn ->
          case CodingAgentFramework.holds(ctx.i) do
            {:ok, %{pressure: %{shares: [_ | _] = shares}}} -> {:ok, shares}
            other -> {:no, other}
          end
        end,
        scaled(20_000)
      )

    assert [%{file: :memory, line: :full, threshold: 0.05, asks: :severe} | _] = shares
  end

  # F-266: an app's panel of what holds the machine, read through the facade.
  test "holds reads two leases with their jobs, the copies and the pressure", ctx do
    programs = Map.drop(ctx.fields[:programs], [:gh, :ssh, :ssh_keygen])
    # Project `app`, whose checkout's folder names the tree its jobs run in (F-615).
    projects = [projects: ctx.fields[:projects]]

    fields = [
      home: ctx.home,
      instance: ctx.i,
      programs: programs,
      env: %{path: "/nonexistent"},
      user: user()
    ]

    {:ok, config} =
      Config.new(fields ++ [agents: false, pressure: ctx.fields[:pressure]] ++ projects)

    parts = CodingAgentFramework.parts(start_supervised!({CodingAgentFramework, config}))
    {:ok, units} = CodingAgentFramework.job_units(config, :heavy, "app")
    lease = %{class: :heavy, module: "app", units: units}
    repo = Path.join(ctx.dir, "repo")
    gate = Path.join(ctx.dir, "gate")
    # Each job says it started, then waits for the test's gate.
    script = "echo started $0; #{shell_until_file(gate)}"
    command = fn n -> [program!(:sh), "-c", script, n] end

    runs =
      for n <- ~w(one two) do
        where = %{host: "ws", project: "app", name: "app-" <> n}
        argv = command.(n)

        Task.async(fn ->
          Jobs.run(parts.jobs, n, where, repo, argv, timeout: scaled(20_000), lease: lease)
        end)
      end

    started = fn ->
      with {:ok, %{leases: [_, _] = leases} = holds} <- CodingAgentFramework.holds(ctx.i),
           true <- Enum.all?(leases, &match?(%{job: %{state: "running"}}, &1)),
           true <- Enum.all?(leases, &(File.read(&1.job.log) == {:ok, "started #{&1.job.id}\n"})) do
        {:ok, holds}
      else
        _ -> nil
      end
    end

    {:ok, holds} = await(started, scaled(20_000))
    ws = Path.join(ctx.home, "ws")

    for {%{job: job} = l, n} <- Enum.zip(Enum.sort_by(holds.leases, & &1.job.id), ~w(one two)) do
      assert %{class: "heavy", module: "app", released_at: nil, holder: {"job", ^n}} = l
      assert is_integer(l.since) and l.request == "job:" <> n
      assert job.argv == command.(n)
      assert job.dir == Path.join([ws, "copies", "app", "app-" <> n, "repo"])
      assert %{host: "ws", worktree: ^repo} = job
    end

    # Both slots are held and nothing waits (F-300); each resource has its queue's length.
    assert holds.resources["slot"] == %{capacity: 2, held: 2, waiting: 0}
    assert Enum.all?(holds.resources, &match?({_, %{waiting: 0}}, &1))
    assert %{level: _, source: _, unread: _, shares: _, hosts: %{}} = holds.pressure

    assert [%{host: "ws", project: "app", name: "app-one", path: path}, %{name: "app-two"}] =
             holds.copies

    assert File.dir?(path)

    write_pipe!(gate, "")
    assert [{:ok, %{exit: 0}}, {:ok, %{exit: 0}}] = Task.await_many(runs, scaled(20_000))

    # Each lease is released once its job's end is written: newest first, the last `ended:`.
    released = fn ->
      case CodingAgentFramework.holds(ctx.i, ended: 1) do
        {:ok, %{leases: [%{released_at: at}]} = h} when is_integer(at) -> {:ok, h}
        _ -> nil
      end
    end

    {:ok, %{leases: [last], resources: %{"slot" => %{held: 0}}}} = await(released, scaled(20_000))
    assert %{job: %{id: id, state: "exited", code: 0}, released_by: "monitor"} = last
    assert last.id == Enum.max(Enum.map(holds.leases, & &1.id)) and id in ~w(one two)

    assert {:refused, {:bad, :ended}} = CodingAgentFramework.holds(ctx.i, ended: 201)
    assert {:refused, :no_instance} = CodingAgentFramework.holds("none")
  end

  # F-199: the metrics are read from the store alone, once, whether the tree runs or not.
  test "the metrics read each part's rows from the store, and a table not made has none", ctx do
    db = Path.join(ctx.home, "caf.db")
    acts = start_supervised!({Acts, db: db, start_id: "s", host: "ws", instance: "t"})
    {:ok, delegates} = Delegates.Table.open(db)
    {:ok, mailbox} = Mailbox.Table.open(db)
    start = %{host: "ws", name: "app-unit-one", branch: "unit/one", model: "opus"}
    Delegates.Table.starting(delegates, Map.merge(start, %{brief_uuid: "b1", deadline: 0}))
    report = %{from: "app-unit-one", to: "app-main", text: "Done.", uuid: "r1", kind: "reply"}
    Mailbox.Table.store(mailbox, Map.put(report, :reply_to, "b1"))
    {:ok, _} = Acts.record(acts, "person", "app-main", :typed, :verified, [], state: "typed:ws:1")

    now = System.os_time(:millisecond)
    window = [since: now - 60_000, until: now + 60_000]

    # No `Watch` nor `Intake` table was made: they read as no rows.
    assert {:ok, [period]} = CodingAgentFramework.metrics(ctx.config, window)

    assert %{started: %{count: 1}, reported: %{count: 1}, prompts: %{opened: 0}} = period
    assert %{interventions: %{count: 1, by_kind: %{"typed" => 1}}} = period

    assert {:refused, {:bad, :by}} =
             CodingAgentFramework.metrics(ctx.config, window ++ [by: :month])
  end

  # F-195's finding: the parent's restart of a tree just killed came while the old tree's named
  # `Registry` still ended, and was refused, so the parent's budget ran out.
  test "a parent's restart of a killed tree waits for the old one and starts", ctx do
    child = %{
      id: :parent,
      start:
        {Supervisor, :start_link,
         [[{CodingAgentFramework, ctx.config}], [strategy: :one_for_one, max_restarts: 1]]},
      type: :supervisor
    }

    parent = start_supervised!(child)
    watch = Process.monitor(parent)
    [{_, tree, _, _}] = Supervisor.which_children(parent)
    {:ok, %{tree: ^tree}} = CodingAgentFramework.subscribe(ctx.i, ["sessions"])

    Process.exit(tree, :kill)

    {:ok, again} =
      await(
        fn ->
          case Supervisor.which_children(parent) do
            [{_, pid, _, _}] when is_pid(pid) and pid != tree -> {:ok, pid}
            other -> {:not_yet, other}
          end
        end,
        scaled(20_000)
      )

    refute_received {:DOWN, ^watch, _, _, _}
    assert {:ok, %{tree: ^again}} = CodingAgentFramework.subscribe(ctx.i, ["sessions"])

    # An instance that runs on is still refused, once the bound has passed.
    assert CodingAgentFramework.start_link(%{ctx.config | restart_wait: @subject_restart_wait}) ==
             {:refused, {:instance_running, ctx.i}}
  end

  test "a delegate's end ends its services, and hands a kept one to its parent", ctx do
    # The brief's turn waits on a permission, so the delegate runs until it is killed twice.
    File.write!(Path.join(ctx.dir, "hold"), "")
    parts = start(ctx.config)
    "app-unit-one" = started!(MCP.call(parts.mcp, "app-main", "start_delegate", args("unit/one")))
    {:ok, ddb} = Delegates.Table.open(Path.join(ctx.home, "caf.db"))
    svc = Path.join(ctx.dir, "svc")
    argv = [program!(:sh), "-c", echo_tail!(svc), Path.join(svc, "it")]

    # A service's socket is named by a key, not its name (F-205): the longest allowed name starts
    # in the tree's own home.
    long = String.duplicate("s", 64)

    for {name, keep} <- [{"plain", false}, {"kept", true}, {long, false}] do
      {:ok, %{state: "running"}} =
        MCP.call(parts.mcp, "app-unit-one", "service_start", %{
          "name" => name,
          "argv" => argv,
          "opts" => %{"keep" => keep}
        })
    end

    # A first kill is resumed; the second before its last reply fails the delegate, and its agent
    # row ends at once, which a `sessions:` cue shows.
    killed = kill_delegate(ctx, [], 1)
    {:ok, _} = row(ddb, &(&1.resumes == 1 and &1.status == "running"))
    kill_delegate(ctx, killed, 2)
    {:ok, _} = row(ddb, &(&1.status == "failed"))

    {:ok, rows} =
      await(
        fn ->
          rows = Map.new(Services.list(parts.services), &{&1.name, &1})

          if rows["plain"].state == "ended" and rows[long].state == "ended" and
               rows["kept"].owner == "app-main",
             do: {:ok, rows}
        end,
        scaled(20_000)
      )

    assert %{state: "running"} = rows["kept"]
    {:ok, _} = Services.stop(parts.services, "app-main", "kept", [])

    # Schedule.tla: the start's one lease, held through the resume, is released by the monitor
    # once the delegate's work ended, and the Tracker shows it.
    {:ok, lease} =
      await(
        fn ->
          case Scheduler.leases(parts.scheduler) do
            [%{released_by: "monitor"} = lease] -> {:ok, lease}
            _ -> nil
          end
        end,
        scaled(20_000)
      )

    assert %{outcome: "granted", class: "delegate", holder: {"delegate", "ws:" <> _}} = lease

    {:ok, _} =
      await(fn ->
        with {:ok, view} = read <- Tracker.view(parts.tracker),
             do: if(match?(%{{"ws", "leases"} => %{leases: [_ | _]}}, view), do: read)
      end)

    # F-126's new-1: the start, `Delegates`' own resume and `Sessions`' resume are rows of
    # `Acts`, each settled by its answer; the resume claimed the state it resumed, once. Each
    # kill `Delegates` saw is a row before it decided (F-202): the first before the resume, the
    # second before the failure. The permission request each turn waited on is an open
    # `Prompts` recorded, a row of its own.
    {:ok, acts} =
      await(fn ->
        actors = ["sessions:ws", "delegates:ws"]
        {:ok, rows} = Acts.rows(parts.acts, target: "app-unit-one", actor: actors)
        if Enum.count(rows, &(&1.status == "settled")) == 5, do: {:ok, rows}
      end)

    assert {:ok, [_, _ | _] = opened} =
             Acts.rows(parts.acts, target: "app-unit-one", act: "opened")

    assert Enum.all?(opened, &String.starts_with?(&1.state, "opened:ws:permission:stream:"))

    assert [
             %{actor: "sessions:ws", act: "start", outcome: "verified"},
             %{actor: "delegates:ws", act: "killed", state: "killed:ws:" <> first},
             %{actor: "delegates:ws", act: "resume", outcome: "verified", state: state},
             %{actor: "sessions:ws", act: "resume", outcome: "verified"},
             %{actor: "delegates:ws", act: "killed", state: "killed:ws:" <> second}
           ] = acts

    assert state =~ ~s("resumes":0)
    assert [_id, "0"] = String.split(first, ":")
    assert [_id, "1"] = String.split(second, ":")
  end

  # F-126's new-1: a raised error the app records is a part's crash, a row of `Acts`.
  test "a part's crash is a raised error in Acts", ctx do
    parts = start(ctx.config)
    Process.exit(parts.ends, :kill)

    {:ok, [row]} =
      await(fn ->
        {:ok, rows} = Acts.rows(parts.acts, act: "error")
        if rows != [], do: {:ok, rows}
      end)

    assert %{actor: "app", target: "part:ends", outcome: "failed", reason: reason} = row
    assert reason =~ "killed"
  end

  test "a delegate stopped after its report is `ended`, and its services end", ctx do
    parts = start(ctx.config)

    "app-unit-one" = started!(MCP.call(parts.mcp, "app-main", "start_delegate", args("unit/one")))

    {:ok, ddb} = Delegates.Table.open(Path.join(ctx.home, "caf.db"))
    {:ok, %{id: id}} = row(ddb, &(&1.name == "app-unit-one"))
    svc = Path.join(ctx.dir, "svc")
    argv = [program!(:sh), "-c", echo_tail!(svc), Path.join(svc, "it")]

    {:ok, %{state: "running"}} =
      MCP.call(parts.mcp, "app-unit-one", "service_start", %{"name" => "plain", "argv" => argv})

    files = for e <- ~w(json header), do: "#{ctx.home}/parts/mcp/agents/app-unit-one.#{e}"
    assert Enum.all?(files, &File.exists?/1)

    # Its report, the reply to its brief, is taken and written to its agent, as `run_delegate`
    # does; then it is stopped.
    {:ok, %{brief_uuid: u}} = row(ddb, &(&1.id == id and &1.status == "finished"))
    assert {:ok, %{id: r}} = Mailbox.await(parts.mailbox, "app-main", u, 5_000)
    assert {:ok, :delivered} = Mailbox.told(parts.mailbox, r, :written)
    {:ok, state} = Delegates.fix_state(parts.delegates, "app-main", "app-unit-one")
    fix = Delegates.fix(parts.delegates, "app-main", "app-unit-one", :end, state)
    assert {:ok, :stopped} = fix

    # No cue from the test: the stop's own end makes the agent row `ended`, a `sessions:` cue
    # shows it, and the app ends the services the delegate owned.
    {:ok, sdb} = Table.open(Path.join(ctx.home, "caf.db"))

    {:ok, _} =
      await(fn -> ok(match?(%{status: "ended"}, Table.get(sdb, "ws", "app-unit-one")) || nil) end)

    # F-988: its token's files go too.
    {:ok, _} = await(fn -> ok(not Enum.any?(files, &File.exists?/1) || nil) end)

    {:ok, _} =
      await(
        fn ->
          plain = Enum.find(Services.list(parts.services), &(&1.name == "plain"))
          if plain && plain.state == "ended", do: {:ok, plain}
        end,
        scaled(20_000)
      )
  end

  # F-731: the config's `parts` set the Registry's follow. With a one-minute interval, only the
  # follow reads a turn's end, so the cue that shows it comes from the follow the tree was given.
  test "a tree started with a short registry follow reads a turn's end by it", ctx do
    fields = Keyword.merge(ctx.fields, interval: 60_000, parts: %{registry: %{follow: 50}})
    {:ok, config} = Config.new(fields)
    sessions = Path.join([ctx.home, "accounts", "work", "claude", "sessions"])
    File.mkdir_p!(sessions)
    me = System.pid()

    {out, 0} =
      System.cmd(program!(:ps), ["-o", "lstart=", "-p", me],
        env: [{"LC_ALL", "C"}, {"TZ", "UTC"}]
      )

    put = fn status ->
      row = %{pid: String.to_integer(me), sessionId: "s", procStart: String.trim(out)}
      tmp = Path.join(sessions, "1.json.tmp")
      File.write!(tmp, JSON.encode!(Map.put(row, :status, status)))
      File.rename!(tmp, Path.join(sessions, "1.json"))
    end

    put.("busy")
    parts = start(config)
    assert %{follow: 50, interval: 60_000} = state_of(parts.registry)
    {:ok, _} = CodingAgentFramework.subscribe(ctx.i, ["registry"])

    status = fn ->
      Enum.map(
        elem(CodingAgentFramework.Registry.rows(parts.registry, "work"), 1).rows,
        & &1.status
      )
    end

    # A read asked for here holds the busy file, whether the start's first read cued before the
    # subscribe or not.
    {:ok, _} = CodingAgentFramework.Registry.read(parts.registry)
    assert status.() == ["busy"]

    deadline = System.monotonic_time(:millisecond) + 10_000
    put.("idle")
    # Well within the interval; on a quiet host the follow's 50 ms and one read. A busy read's
    # cue may still come first, so cues are taken until the rows read idle.
    assert :idle = idle_cue(status, deadline)
  end

  defp idle_cue(status, deadline) do
    receive do
      {:caf_cue, %{topic: "registry:" <> _}} ->
        if status.() == ["idle"], do: :idle, else: idle_cue(status, deadline)
    after
      max(deadline - System.monotonic_time(:millisecond), 0) -> :no_idle_cue
    end
  end

  # F-710: the tree's wiring of a service that follows the trunk. Its fetch runs with the home's
  # tool environment, the poll the config's `parts` set wakes it after a commit lands, and its
  # swap reaches its owner as a notice.
  test "a service that follows the trunk moves to a new commit and tells its owner", ctx do
    {:ok, config} = Config.new(Keyword.put(ctx.fields, :parts, %{services: %{follow_poll: 300}}))
    parts = start(config)
    "app-unit-one" = started!(MCP.call(parts.mcp, "app-main", "start_delegate", args("unit/one")))
    svc = Path.join(ctx.dir, "svc")
    argv = [program!(:sh), "-c", echo_tail!(svc), Path.join(svc, "it")]
    start = %{"name" => "site", "argv" => argv, "opts" => %{"follow" => "main"}}

    {:ok, %{state: "running", served: first}} =
      MCP.call(parts.mcp, "app-unit-one", "service_start", start)

    repo = Path.join(ctx.dir, "repo")
    git = [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_NOSYSTEM", "1"}]
    commit = ["-C", repo, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "two"]
    {_, 0} = System.cmd(program!(:git), commit ++ ["--allow-empty"], env: git)
    {second, 0} = System.cmd(program!(:git), ["-C", repo, "rev-parse", "HEAD"], env: git)
    second = String.trim(second)
    assert second != first

    {:ok, mailbox} = Mailbox.Table.open_read(Path.join(ctx.home, "caf.db"))
    site = fn -> Enum.find(Services.list(parts.services), &(&1.name == "site")) end

    assert {:ok, %{served: ^second, slot: "b"}} =
             await(fn -> {:ok, site.()} end, &match?(%{served: ^second}, &1), scaled(20_000))

    # F-732: the swap's answer reaches the owner whatever it is: the new commit serves, or the
    # swap had no answer and its row is the settle's. The served row above is written before
    # the start, so it says only that the swap began. A notice the mailbox refused is an
    # `untold` act, which the failure shows beside every notice of the site.
    notices = fn ->
      {:ok, Enum.filter(Mailbox.Table.rows(mailbox), &(&1.text =~ "Service site"))}
    end

    swap = &(&1.text == "Service site now serves #{second}." or &1.text =~ "swap to #{second}")

    rows =
      case await_or_timeout(notices, &Enum.any?(&1, swap), scaled(20_000)) do
        {:ok, rows} ->
          rows

        other ->
          flunk(
            "no notice of the swap to #{second}: #{inspect(other)}\n" <>
              "row: #{inspect(site.())}\n" <>
              "acts on the site: #{inspect(Acts.rows(parts.acts, target: "service:site"))}"
          )
      end

    assert [%{to_agent: to, text: text}] = Enum.filter(rows, swap)
    assert to in ["app-unit-one", "app-main"]

    # A swap that answered has the row running there, and the notice went to its owner of now:
    # the delegate, or its parent once the delegate's end handed the service on. One with no
    # answer is settled by `Services`' settle: running, refused or ended.
    if text =~ "now serves" do
      assert %{state: "running", owner: ^to} = site.()
    else
      settled = &(&1.state in ~w(running refused ended))
      assert {:ok, _} = await(fn -> {:ok, site.()} end, settled, scaled(20_000))
    end
  end

  test "the operator starts a delegate, messages it and interrupts it, each in its name", ctx do
    parts = start(ctx.config)

    assert {:ok, %{delegate: "app-unit-one"}} =
             Operator.start_delegate(parts.mcp, "app-main", "app", "unit/one", "opus", "Go.")

    {:ok, ddb} = Delegates.Table.open(Path.join(ctx.home, "caf.db"))
    {:ok, _} = row(ddb, &(&1.status == "finished"))

    # A message that starts with `ask` waits on a permission, so its turn is there to interrupt.
    assert {:ok, {:queued, id}} = Operator.message(parts.mcp, "app-unit-one", "ask: again.")

    {:ok, _} =
      await(
        fn -> Delegates.fix_state(parts.delegates, "app-main", "app-unit-one") end,
        &match?(%{held: [_]}, &1),
        scaled(20_000)
      )

    # The row is marked from `Stream`'s replay, which may come after the request is read.
    {:ok, _} =
      await(
        fn -> Mailbox.status(parts.mailbox, id) end,
        &match?(%{from: "operator", to: "app-unit-one", status: "delivered"}, &1),
        scaled(20_000)
      )

    assert {:ok, %{claim: claim}} = Operator.interrupt(parts.mcp, "app-unit-one")

    assert {:ok, %{actor: "operator", target: "app-unit-one", act: "interrupt"}} =
             Acts.get(parts.acts, claim)

    assert "interrupt" in HeadlessStandIn.taken(ctx.dir)

    assert for(%{agent: "operator", tool: t} <- MCP.calls(parts.mcp), do: t) ==
             ~w(start_delegate message interrupt)

    # The interrupted turn's reply goes to the delegate's main session, as every reply does.
    {:ok, messages} = Mailbox.Table.open(Path.join(ctx.home, "caf.db"))
    from = &Enum.find(Mailbox.Table.open_rows(messages), fn m -> m.from_agent == &1 end)

    assert {:ok, %{to_agent: "app-main"}} =
             await(fn -> ok(from.("app-unit-one")) end, scaled(20_000))
  end

  # F-1104: the word is the app's, and no agent's.
  test "the app says that a running turn's report may wait, and takes it back", ctx do
    parts = start(ctx.config)

    assert {:ok, %{delegate: name}} =
             Operator.start_delegate(parts.mcp, "app-main", "app", "unit/one", "opus", "ask: Go.")

    {:ok, _} =
      await(
        fn -> Delegates.fix_state(parts.delegates, "app-main", name) end,
        &match?(%{held: [_]}, &1),
        scaled(20_000)
      )

    until = System.system_time(:millisecond) + 86_400_000
    assert {:ok, :waits} = CodingAgentFramework.report_waits(ctx.i, name, until: until)
    assert {:ok, :wakes} = CodingAgentFramework.report_wakes(ctx.i, name)
    assert {:refused, :no_word} = CodingAgentFramework.report_wakes(ctx.i, name)
    assert {:refused, {:bad, :until}} = CodingAgentFramework.report_waits(ctx.i, name, [])

    assert {:refused, {:no_delegate, "x"}} =
             CodingAgentFramework.report_waits(ctx.i, "x", until: until)

    assert {:refused, :no_instance} =
             CodingAgentFramework.report_waits("none", name, until: until)

    assert {:refused, :no_instance} = CodingAgentFramework.report_wakes("none", name)
    refute Enum.any?(MCP.tools(["low"]), &(&1.name =~ "report"))
  end

  # F-138: a delegate asks through its tool, which answers at once; the app reads the open ask
  # and answers it once; the answer goes to the delegate as a row it takes.
  test "a delegate asks a person; the app answers once, and the delegate takes it", ctx do
    parts = start(ctx.config)

    "app-unit-one" = started!(start_past_busy(parts.mcp, args("unit/one")))

    {:ok, ddb} = Delegates.Table.open(Path.join(ctx.home, "caf.db"))
    {:ok, _} = row(ddb, &(&1.status == "finished"))

    options = for l <- ~w(Rebase Merge), do: %{"label" => l, "description" => "by #{l}"}

    q = %{
      "header" => "Base",
      "question" => "Which?",
      "options" => options,
      "multiSelect" => false
    }

    assert {:ok, %{ask: id}} = MCP.call(parts.mcp, "app-unit-one", "ask", %{"questions" => [q]})

    assert {:ok, [%{id: ^id, from: "app-unit-one", questions: [^q]}]} =
             Mailbox.open_asks(parts.mailbox)

    answer = [%{"labels" => ["Rebase"], "text" => "then push"}]
    assert {:ok, {:queued, a}} = answered_past_busy(parts.mailbox, id, answer)
    assert {:refused, :settled} = Mailbox.answer(parts.mailbox, id, answer)

    {:ok, %{answer: %{id: ^a, text: "Ask " <> _}}} =
      await(
        fn -> Mailbox.asked(parts.mailbox, id) end,
        &match?(%{answer: %{status: "delivered"}}, &1),
        scaled(20_000)
      )

    {:ok, messages} = Mailbox.Table.open(Path.join(ctx.home, "caf.db"))
    %{uuid: u} = Mailbox.Table.get(messages, a)
    # The replay settles the row; the stand-in's own log of what it took may come just after.
    {:ok, _} = await(fn -> ok("message #{u}" in HeadlessStandIn.taken(ctx.dir) || nil) end)
  end

  # The app's tool hooks, named in the config as a module and its options (F-195).
  defmodule Hooks do
    @behaviour CodingAgentFramework.ToolHooks

    @impl true
    def pre_tool_use(%{tool_name: "WebFetch"}, opts, _part), do: {:deny, opts[:deny]}

    def pre_tool_use(%{tool_name: "Grep"}, _opts, part) do
      context = "Code is in src; mailbox #{is_pid(part.(:mailbox))}."
      {:allow, updated_input: %{"path" => "src"}, additional_context: context}
    end

    def pre_tool_use(_event, _opts, _part), do: :pass

    @impl true
    def post_tool_use(%{tool_name: "Grep"}, _opts, _part),
      do: {:replace, %{"stdout" => "src/a.ex", "stderr" => ""}}

    def post_tool_use(event, opts, part) do
      send(opts[:to], {:after, event, part.(:mailbox)})
      :pass
    end
  end

  test "the app's PreToolUse callback denies or corrects a call through the account's hook",
       ctx do
    # Options are data: the test is found by a name of its own, not by its pid.
    me = :"surface_hooks_#{System.unique_integer([:positive])}"
    Process.register(self(), me)
    more = [tool_hooks: {Hooks, deny: "No fetches.", to: me}, refused_models: ["fable"]]
    more = more ++ [replaced_models: %{"claude-opus-5-5" => "claude-opus-5-6"}]
    {:ok, config} = Config.new(ctx.fields ++ more)
    parts = start(config)

    # The hooks Claude Code would post, as the account's settings name them.
    {:ok, accounts} = Accounts.new(ctx.home, ["work"])
    {:ok, account} = Accounts.ready(accounts, "work")
    hooks = JSON.decode!(File.read!(account.settings[:delegate]))["hooks"]
    [%{"hooks" => [%{"url" => url, "headers" => headers}]}] = hooks["PreToolUse"]
    assert [%{"hooks" => [%{"url" => ^url}]}] = hooks["PostToolUse"]
    # A module without `session_start/3` has no SessionStart hook at all (F-236).
    refute Map.has_key?(hooks, "SessionStart")

    Mix.ensure_application!(:inets)
    {:ok, _} = Application.ensure_all_started(:inets)
    headers = for {k, v} <- headers, do: {to_charlist(k), to_charlist(v)}

    # A call's id is its tool's name, or the input's `id`, so a resent call is a call of its own.
    post_input = fn event, tool, input ->
      {id, input} = Map.pop(input, "id", tool)
      body = %{"hook_event_name" => event, "session_id" => "s1", "tool_use_id" => id}
      body = JSON.encode!(Map.merge(body, %{"tool_name" => tool, "tool_input" => input}))
      request = {to_charlist(url), headers, ~c"application/json", body}

      {:ok, {{_, 200, _}, _, answer}} =
        :httpc.request(:post, request, [timeout: scaled(10_000)], [])

      to_string(answer)
    end

    post = fn event, tool -> post_input.(event, tool, %{}) end

    assert %{"permissionDecision" => "deny", "permissionDecisionReason" => "No fetches" <> _} =
             JSON.decode!(post.("PreToolUse", "WebFetch"))["hookSpecificOutput"]

    assert %{"permissionDecision" => "allow", "updatedInput" => %{"path" => "src"}} =
             correction = JSON.decode!(post.("PreToolUse", "Grep"))["hookSpecificOutput"]

    assert correction["additionalContext"] == "Code is in src; mailbox true."

    # F-915: a subagent on a model the config refuses is denied by name; any other is the app's.
    refused = JSON.decode!(post_input.("PreToolUse", "Agent", %{"model" => "fable"}))

    assert %{"permissionDecision" => "deny", "permissionDecisionReason" => "The model fable" <> _} =
             refused["hookSpecificOutput"]

    old = %{"model" => "claude-opus-5-5", "id" => "old"}
    denied = JSON.decode!(post_input.("PreToolUse", "Agent", old))["hookSpecificOutput"]
    assert denied["permissionDecisionReason"] =~ "is replaced here by claude-opus-5-6"

    assert post_input.("PreToolUse", "Agent", %{"model" => "opus", "id" => "allowed"}) == ""
    assert post.("PreToolUse", "Read") == ""
    assert post.("PostToolUse", "Read") == ""

    # The app's replacement of a call's output goes out as `updatedToolOutput` (F-197).
    assert %{"updatedToolOutput" => %{"stdout" => "src/a.ex"}} =
             JSON.decode!(post.("PostToolUse", "Grep"))["hookSpecificOutput"]

    # A background command the app passes, its stdin not closed, is denied with the exact
    # command to send, never rewritten (F-180, F-512).
    background = %{"command" => "ls", "run_in_background" => true}
    answer = JSON.decode!(post_input.("PreToolUse", "Bash", background))["hookSpecificOutput"]
    assert answer["permissionDecision"] == "deny"

    assert answer["permissionDecisionReason"] =~
             "Send exactly this command: exec </dev/null; ls\n"

    refute Map.has_key?(answer, "updatedInput")
    closed = %{background | "command" => "exec </dev/null; ls"} |> Map.put("id", "resent")
    assert post_input.("PreToolUse", "Bash", closed) == ""
    # The hook reached the live `Mailbox` through its lookup.
    mailbox = parts.mailbox
    assert_receive {:after, %{tool_name: "Read", agent: nil}, ^mailbox}, scaled(5_000)
  end

  # F-1001: the tree tells `Intake` which input is the framework's own wrap of a heavy command.
  test "a heavy command allowed once is asked for in its wrapper", ctx do
    {:ok, config} = Config.new(ctx.fields ++ [heavy: [%{match: "^make", class: :heavy}]])
    parts = start(config)
    %{id: row} = Table.get(ctx.sessions, "ws", "app-main")
    :ok = Table.update(ctx.sessions, row, account: "work", session_id: "once")

    held = fn event, id ->
      call = %{"tool_name" => "Bash", "tool_input" => %{"command" => "make it"}}
      hook = %{"hook_event_name" => event, "session_id" => "once", "tool_use_id" => id}
      body = JSON.encode!(Map.merge(hook, call))

      {:ok, {:held, hold, ref, _wait}} =
        CodingAgentFramework.Intake.post(parts.intake, "work", body)

      {hold, ref}
    end

    decided = fn {hold, ref} ->
      assert_receive {^ref, {:decision, decision}}, scaled(10_000)
      CodingAgentFramework.Intake.written(parts.intake, hold, ref)
      JSON.decode!(decision)["hookSpecificOutput"]
    end

    {hold, _} = denied = held.("PermissionDenied", "t1")
    once = {:retry_once, scaled(60_000)}
    answer = Task.async(CodingAgentFramework.Intake, :answer, [parts.intake, hold, once])
    assert %{"retry" => true} = decided.(denied)
    assert {:ok, :sent} = Task.await(answer, scaled(10_000))

    assert %{"permissionDecision" => "ask", "updatedInput" => %{"command" => line}} =
             decided.(held.("PreToolUse", "t2"))

    assert line =~ "/bin/caf-run' heavy 't2' 'app-main' -- 'make it'"
  end

  # F-1065: the reason of a deny is a `now` message, so the turn that was denied reads it.
  test "a deny's reason reaches the running turn at its next tool call", ctx do
    {:ok, config} = Config.new(ctx.fields)
    parts = start(config)
    %{id: row} = Table.get(ctx.sessions, "ws", "app-main")
    pid = String.to_integer(System.pid())
    fields = [account: "work", session_id: "denied", status: "running", pid: pid]
    :ok = Table.update(ctx.sessions, row, fields)

    held = fn event, id ->
      call = %{"tool_name" => "Bash", "tool_input" => %{"command" => "make it"}}
      hook = %{"hook_event_name" => event, "session_id" => "denied", "tool_use_id" => id}
      body = JSON.encode!(Map.merge(hook, call))

      {:ok, {:held, hold, ref, _wait}} =
        CodingAgentFramework.Intake.post(parts.intake, "work", body)

      {hold, ref}
    end

    decided = fn {hold, ref} ->
      assert_receive {^ref, {:decision, decision}}, scaled(10_000)
      CodingAgentFramework.Intake.written(parts.intake, hold, ref)
      decision
    end

    {hold, _} = denied = held.("PermissionDenied", "t1")
    deny = {:deny, "Use the land tool instead."}
    refusals = parts.refusals

    answer =
      Task.async(CodingAgentFramework.Refusals, :decide_held, [
        refusals,
        "operator",
        "app-main",
        hold,
        deny
      ])

    decided.(denied)
    assert {:ok, :denied} = Task.await(answer, scaled(10_000))

    context = JSON.decode!(decided.(held.("PostToolUse", "t2")))["hookSpecificOutput"]
    assert context["additionalContext"] =~ "Use the land tool instead."
  end

  # A session's start through the app's hook (F-236).
  defmodule StartHooks do
    @behaviour CodingAgentFramework.ToolHooks

    @impl true
    def session_start(%{source: source}, opts, part),
      do: {:context, "#{opts[:rules]} (#{source}, mailbox #{is_pid(part.(:mailbox))})"}
  end

  test "the app's session_start callback answers the account's SessionStart command", ctx do
    {:ok, config} = Config.new(ctx.fields ++ [tool_hooks: {StartHooks, rules: "Land with land."}])
    start(config)

    {:ok, accounts} = Accounts.new(ctx.home, ["work"])
    {:ok, account} = Accounts.ready(accounts, "work")
    hooks = JSON.decode!(File.read!(account.settings[:parent]))["hooks"]
    [%{"hooks" => [%{"type" => "command", "command" => command}]}] = hooks["SessionStart"]

    input = Path.join(ctx.home, "start.json")
    body = %{"hook_event_name" => "SessionStart", "session_id" => "s1", "source" => "startup"}
    File.write!(input, JSON.encode!(body))

    assert {:ok, %{status: 0, output: out}} =
             Shell.run(host(), program!(:sh), ["-c", ~s(eval "$1" < "$2"), "sh", command, input],
               timeout: scaled(20_000)
             )

    assert JSON.decode!(out)["hookSpecificOutput"] == %{
             "hookEventName" => "SessionStart",
             "additionalContext" => "Land with land. (startup, mailbox true)"
           }
  end

  # F-1033: the waiter still waits, so a rerun asks nothing of it. The end wakes it.
  test "a run's rerun is news to its waiter, and its end wakes it", ctx do
    parts = start(ctx.config)
    %{tell: tell} = state_of(parts.runs_follow)
    run = %{run: "run-1", agent: "app-main"}
    assert :ok = tell.(Map.merge(run, %{what: :rerun, line: "rerun run-1-2"}))
    assert :ok = tell.(Map.merge(run, %{what: :ended, line: "ended unknown lost"}))
    {:ok, mailbox} = Mailbox.Table.open_read(Path.join(ctx.home, "caf.db"))

    wakes =
      for %{to_agent: "app-main"} = m <- Mailbox.Table.rows(mailbox), do: {m.reply_to, m.wake}

    assert {"key:run:run-1:rerun", 2} in wakes and {"key:run:run-1:ended", 1} in wakes
  end

  test "a heavy command's wrapper takes its lease from the tree's Scheduler on the intake's port",
       ctx do
    parts = start(%{ctx.config | heavy: [%{match: "^make", class: :heavy}]})
    wrapper = Path.join(ctx.home, "bin/caf-run")
    args = ["heavy", "toolu_t1", "app-main", "--", "echo ran; exit 4"]

    assert {:ok, %{status: 4, output: "ran\n"}} =
             Shell.run(host(), wrapper, args, timeout: scaled(20_000))

    assert {:ok, %{units: %{"slot" => 1}, holder: {"run", _}, module: "app-main"}} =
             await(
               fn ->
                 case Enum.find(
                        Scheduler.leases(parts.scheduler),
                        &(&1.request_id == "run:toolu_t1")
                      ) do
                   %{released_at: at} = lease when is_integer(at) -> {:ok, lease}
                   other -> {:held, other}
                 end
               end,
               scaled(20_000)
             )
  end

  # F-315: the landing class comes from the app's list, never from the asker alone, and a run no
  # agent asks for takes its project from its folder. `app-main` is the declared main's row.
  test "a landing wrapper is granted only for a listed command, its project from its row or folder",
       ctx do
    heavy = [%{match: "^make", class: :heavy}, %{match: "^: land-gate;", class: :landing}]
    parts = start(%{ctx.config | heavy: heavy})
    tree = Path.join([ctx.home, "worktrees", "app", "lander"])
    File.mkdir_p!(tree)
    marker = &Path.join(ctx.dir, &1)
    listed = &": land-gate; touch '#{marker.(&1)}'"

    # The app's lander, from a framework worktree of project `app`, with no agent row.
    assert {:ok, %{status: 0}} = land(ctx, "toolu_l1", "run-lander", listed.("l1"), tree)
    assert File.exists?(marker.("l1"))

    assert %{class: "landing", units: %{"slot" => 1, "land:app" => 1}, module: "run-lander"} =
             lease(parts, "run:toolu_l1")

    # From a worktree nested in that one, as Claude Code makes its own: granted, its project
    # from the folder that holds it (F-460).
    nested = Path.join(tree, ".claude/worktrees/w1")
    File.mkdir_p!(nested)
    File.write!(Path.join(nested, ".git"), "gitdir: #{tree}/.git/worktrees/w1\n")
    assert {:ok, %{status: 0}} = land(ctx, "toolu_l5", "run-lander", listed.("l5"), nested)
    assert File.exists?(marker.("l5"))

    assert %{class: "landing", units: %{"slot" => 1, "land:app" => 1}, module: "run-lander"} =
             lease(parts, "run:toolu_l5")

    # The same from a folder the framework does not know: the folder's reason, nothing ran.
    assert {:ok, %{status: 75, output: out}} =
             land(ctx, "toolu_l2", "run-lander", listed.("l2"), ctx.dir)

    assert out =~ "caf-run: not run (no_worktree)"
    refute File.exists?(marker.("l2"))

    # An agent's own `caf-run landing` for a command the list does not map to a landing.
    assert {:ok, %{status: 75, output: out}} =
             land(ctx, "toolu_l3", "app-main", "touch '#{marker.("l3")}'", tree)

    assert out ==
             "caf-run: not run (landing_unlisted)\n"

    refute File.exists?(marker.("l3"))

    # An agent's command the list maps to a landing keeps its class, the project its row's.
    assert {:ok, %{status: 0}} = land(ctx, "toolu_l4", "app-main", listed.("l4"), ctx.dir)
    assert File.exists?(marker.("l4"))
    assert %{class: "landing", units: %{"land:app" => 1}} = lease(parts, "run:toolu_l4")
    # The two refused before any request: no row of theirs in the `Scheduler`.
    refute lease(parts, "run:toolu_l2") || lease(parts, "run:toolu_l3")
  end

  defp land(ctx, id, agent, command, cwd) do
    q = &("'" <> String.replace(&1, "'", ~S('\'')) <> "'")
    wrapper = q.(Path.join(ctx.home, "bin/caf-run"))
    sh = "cd #{q.(cwd)} && exec #{wrapper} landing #{q.(id)} #{q.(agent)} -- #{q.(command)}"
    Shell.run(host(), program!(:sh), ["-c", sh], timeout: scaled(20_000))
  end

  defp lease(parts, request_id),
    do: Enum.find(Scheduler.leases(parts.scheduler), &(&1.request_id == request_id))

  # An app's extension, named in the config as a module and its options (F-188).
  defmodule Board do
    @behaviour CodingAgentFramework.Extension

    @impl true
    def bundle(opts, part) do
      tool = %{
        name: "board_cards",
        description: "The board's cards.",
        schema: %{"type" => "object"},
        call: fn caller, _args ->
          {:ok,
           %{"caller" => caller, "board" => opts[:board], "mailbox" => is_pid(part.(:mailbox))}}
        end
      }

      %{name: "board", scope: %{roles: [:main]}, tools: [tool]}
    end
  end

  # F-188: the tree reads the config's keys, and nothing else.
  test "the config's extensions, secret file and part options reach the tree", ctx do
    secret = Path.join(ctx.dir, "hooks.secret")
    repo = stand_in_repo(ctx.dir)

    {:ok, config} =
      Config.new(
        ctx.fields ++
          [
            extensions: [{Board, board: "web"}, {CodingAgentFramework.Records.Extension, []}],
            secret_file: secret,
            repo_acts: %{"kb" => repo},
            restarts: %{max_restarts: 1, max_seconds: 10},
            dialogs: %{trust: "Yes, I trust this folder"},
            parts: %{
              sampler: %{interval: 100},
              delegates: %{idle_bound: 600_000},
              records: %{prefixes: %{"app" => "CAT"}}
            }
          ]
      )

    parts = start(config)
    assert "board_cards" in Enum.map(MCP.tools(parts.mcp, "app-main"), & &1.name)

    assert {:ok, %{"caller" => "app-main", "board" => "web", "mailbox" => true}} =
             MCP.call(parts.mcp, "app-main", "board_cards", %{})

    # The verb the library ships (F-430), on the part the tree started, with the prefix given.
    create = %{"act" => "create", "kind" => "feature", "title" => "Dark mode", "project" => "app"}

    assert {:ok, "[[FEAT-1]] Dark mode (triage)"} =
             MCP.call(parts.mcp, "app-main", "records", create)

    assert {:ok, %{form: :prefixed}} =
             CodingAgentFramework.Records.lookup(parts.records, "CAT-FEAT-1")

    # A plan (F-883): the endpoint says who calls, and the refusal names the step, as JSON.
    edit = %{"act" => "edit", "key" => "FEAT-1", "title" => "Night mode", "reason" => "its name"}
    plan = %{"act" => "plan", "key" => "p", "project" => "app", "seen" => 1, "steps" => [edit]}
    twice = %{plan | "steps" => [edit, Map.put(edit, "by", "operator")]}

    refused = MCP.call(parts.mcp, "app-main", "records", twice)
    assert MCP.json(refused) == %{"refused" => ["step", 1, ["bad", "by"]]}
    claimed = Map.merge(plan, %{"by" => "operator", "role" => "operator"})

    assert {:ok, "applied; facts: 1; seen: 2"} =
             MCP.call(parts.mcp, "app-main", "records", claimed)

    assert {:ok, %{facts: [%{fact: "edited", by: "app-main"}]}} =
             CodingAgentFramework.Records.changes(parts.records, "app", since: 1)

    # A records repo the config declares (F-492): its own part, reached through the verb by a
    # main of its project.
    say = %{"act" => "repo", "repo" => "kb", "op" => "say", "args" => %{"words" => ["a", "hi"]}}
    assert is_pid(parts[{:repo_acts, "kb"}])
    assert MCP.call(parts.mcp, "app-main", "records", say) == {:ok, "hi"}

    next = %{
      "act" => "repo",
      "repo" => "kb",
      "op" => "next_number",
      "args" => %{"folder" => "facts", "prefix" => "K-"}
    }

    assert MCP.call(parts.mcp, "app-main", "records", next) == {:ok, "K-1"}

    assert MCP.call(parts.mcp, "app-main", "records", %{say | "repo" => "none"}) ==
             {:refused, {:no_repo, "none"}}

    assert MCP.call(parts.mcp, "app-main", "records", %{say | "args" => ["hi"]}) ==
             {:refused, {:bad, :args}}

    then = Map.put(say, "then", %{"op" => "say", "args" => ["hi"]})
    assert MCP.call(parts.mcp, "app-main", "records", then) == {:refused, {:bad, :then}}

    # The hooks post with the secret of the file the config names, and none is in the home.
    assert hook_secret(ctx.home) == File.read!(secret)
    refute File.exists?(Path.join(ctx.home, "intake.secret"))
  end

  # A records repo for `repo_acts` (F-492): a bare origin with one commit, its checkout, and a
  # stand-in for the app's script, whose act `say` prints its words a line each.
  defp stand_in_repo(dir) do
    git = program!(:git)
    origin = Path.join(dir, "kb-origin.git")
    checkout = Path.join(dir, "kb")
    {_, 0} = System.cmd(git, ["init", "-q", "--bare", "-b", "main", origin])
    {_, 0} = System.cmd(git, ["clone", "-q", origin, checkout], stderr_to_stdout: true)
    File.mkdir_p!(Path.join(checkout, "facts"))
    File.write!(Path.join(checkout, "facts/notes.md"), "notes")
    commit = ["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "first"]

    for args <- [["add", "-A"], commit, ["push", "-q", "origin", "HEAD:main"]],
        do: {_, 0} = System.cmd(git, args, cd: checkout, stderr_to_stdout: true)

    script = Path.join(dir, "kb.sh")
    File.write!(script, "#!#{program!(:sh)}\nfor word; do printf '%s\\n' \"$word\"; done\n")
    File.chmod!(script, 0o755)

    %{
      path: checkout,
      remote_branch: "main",
      timeout: scaled(10_000),
      wait: scaled(30_000),
      hold: 60_000,
      projects: ["app"],
      acts: %{"say" => %{argv: [script, {:arg, "words"}], args: %{"words" => {:list, :string}}}}
    }
  end

  # F-207: the app's `usable` beside the framework's check, an account's flag the app's own
  # state, read at each pick.
  defmodule Flagged do
    @behaviour CodingAgentFramework.Usable

    # The flags are found by a name in the options (data), so a test changes them while the
    # tree runs. The lookup of a part must be live, as a hook's is.
    @impl true
    def usable?(account, opts, part) do
      if account in Agent.get(opts[:flags], & &1) and is_pid(part.(:logins)),
        do: {false, "flagged #{account}"},
        else: true
    end
  end

  # F-1074: the app's answer is a file, so a test changes it while the tree runs.
  defmodule Keeps do
    @behaviour CodingAgentFramework.Usable
    @impl true
    def usable?(_account, _opts, _part), do: true
    @impl true
    def share?(opts, _part), do: File.exists?(opts[:shared])
  end

  test "of two instances only the one whose app says so keeps its mains' accounts, as they move",
       ctx do
    shared = Path.join(ctx.dir, "shared")
    fields = Keyword.merge(ctx.fields, accounts: ["work", "side"])
    {:ok, keeps} = Config.new(fields ++ [usable: {Keeps, shared: shared}])
    parts = start(keeps)

    home = Path.join(ctx.dir, "second")
    File.mkdir_p!(home)
    ports = %{intake: free_port(), mcp: free_port()}
    fields = Keyword.merge(fields, home: home, instance: instance_name("shares"), ports: ports)
    {:ok, shares} = Config.new(fields)
    {:ok, server} = CodingAgentFramework.server(shares)
    on_exit(fn -> Tmux.kill_server(server) end)
    second = start_supervised!(Supervisor.child_spec({CodingAgentFramework, shares}, id: :second))
    second = CodingAgentFramework.parts(second)
    {:ok, sessions} = Table.open(Path.join(home, "caf.db"))

    # A main on another host, on its way from one account to the other: it has both.
    main = [host: "far", name: "far-main", kind: "main", socket: "/none", status: "running"]
    main = main ++ [account: "work", move: "draining", move_from: "work", move_to: "side"]
    main = main ++ [started_at: 0, updated_at: 0]
    [[row]] = Store.insert(ctx.sessions, "agents", main, "RETURNING id")
    [[_]] = Store.insert(sessions, "agents", main, "RETURNING id")

    begin = &MCP.call(&1.mcp, "app-main", "start_delegate", args(&2))
    assert started!(begin.(second, "unit/one")) == "app-unit-one"

    assert {:ok, %{delegate: "app-unit-one", waiting: nil, reason: reason}} =
             begin.(parts, "unit/one")

    assert reason =~ "the main sessions' accounts are kept for them"
    assert Table.get(ctx.sessions, "ws", "app-unit-one") == nil

    # The move settled on `side`: the start goes to the account the main left.
    left = [account: "side", move: nil, move_from: nil, move_to: nil]
    Store.update(ctx.sessions, "agents", row, left)
    Delegates.cue(parts.delegates, %{topic: "usable", ids: []})

    on = fn name ->
      with %{account: a} when is_binary(a) <- Table.get(ctx.sessions, "ws", name), do: {:ok, a}
    end

    assert {:ok, "work"} = await(fn -> on.("app-unit-one") end, scaled(20_000))

    # The setting true again needs no reload.
    Store.update(ctx.sessions, "agents", row,
      move: "draining",
      move_from: "side",
      move_to: "work"
    )

    assert {:ok, %{waiting: nil}} = begin.(parts, "unit/two")
    File.write!(shared, "")
    Delegates.cue(parts.delegates, %{topic: "usable", ids: []})
    assert {:ok, _} = await(fn -> on.("app-unit-two") end, scaled(20_000))
  end

  test "the config's usable keeps a start off an account the app flags, in every part that picks",
       ctx do
    flags = :"surface_flags_#{System.unique_integer([:positive])}"

    start_supervised!(%{
      id: flags,
      start: {Agent, :start_link, [fn -> ["work"] end, [name: flags]]}
    })

    flag = fn accounts -> Agent.update(flags, fn _ -> accounts end) end

    # Room under the parent's cap for the four starts below and the refused fifth, which the
    # cap is checked before the account is picked for.
    projects = Map.update!(ctx.fields[:projects], "app", &Map.put(&1, :cap, 5))

    {:ok, config} =
      Config.new(
        Keyword.merge(ctx.fields,
          accounts: ["work", "side"],
          projects: projects,
          usable: {Flagged, flags: flags}
        )
      )

    parts = start(config)

    # The account a start picked, from the agent's row, once the start wrote it.
    account = fn name ->
      {:ok, %{account: account}} =
        await(
          fn ->
            case Table.get(ctx.sessions, "ws", name) do
              %{account: account} = row when is_binary(account) -> {:ok, row}
              _ -> nil
            end
          end,
          scaled(20_000)
        )

      account
    end

    by_parent = &MCP.call(parts.mcp, "app-main", "start_delegate", args(&1))
    by_operator = &Operator.start_delegate(parts.mcp, "app-main", "app", &1, "opus", "Go.")

    # With `work` flagged, a start picks `side` though `work` is first at equal room: a
    # delegate's start by its parent, which takes its lease from the `Scheduler` for the account
    # it picked, and the operator's.
    assert started!(by_parent.("unit/one")) == "app-unit-one"
    assert account.("app-unit-one") == "side"

    assert %{outcome: "granted", account: "side"} =
             Enum.find(Scheduler.leases(parts.scheduler), &match?({"delegate", _}, &1.holder))

    assert {:ok, %{delegate: "app-unit-two"}} = by_operator.("unit/two")
    assert account.("app-unit-two") == "side"

    # The flag lifted, each goes to `work`.
    flag.([])
    assert started!(by_parent.("unit/three")) == "app-unit-three"
    assert account.("app-unit-three") == "work"
    assert {:ok, %{delegate: "app-unit-four"}} = by_operator.("unit/four")
    assert account.("app-unit-four") == "work"

    # Every account flagged, none is picked, and each refusal reads with the app's reason beside
    # the framework's own answers, in a delegate's start and in a main session's. No row is
    # written for either. (A main session's start that is allowed is not run here: the headless
    # stand-in gives an interactive session no session file, which `Mains` waits for.)
    flag.(["work", "side"])

    both = %{
      "work" => {:refused, {:app, "flagged work"}},
      "side" => {:refused, {:app, "flagged side"}}
    }

    assert {:refused, {:none_usable, ^both}} = by_operator.("unit/five")

    assert {:refused, {:none_usable, ^both}} =
             Operator.start_main(parts.mcp, "app", "app-two", "Go.")

    assert Table.get(ctx.sessions, "ws", "app-unit-five") == nil
    assert Table.get(ctx.sessions, "ws", "app-two") == nil

    # A move's named account is read by `usable` before the move begins (F-190), after the
    # answer that carries the act (F-573): the act settles failed with the app's reason.
    {:ok, _} =
      await(
        fn ->
          case Table.get(ctx.sessions, "ws", "app-unit-four") do
            %{status: "running"} = row -> {:ok, row}
            _ -> nil
          end
        end,
        scaled(20_000)
      )

    assert {:ok, %{act: act}} = Operator.move(parts.mcp, "app-unit-four", "side")

    assert {:ok, %{outcome: "failed", reason: why}} =
             await(fn ->
               case Acts.get(parts.acts, act) do
                 {:ok, %{status: "settled"}} = settled -> settled
                 _ -> nil
               end
             end)

    assert why =~ "flagged side"
    assert %{move: nil} = Table.get(ctx.sessions, "ws", "app-unit-four")
    assert account.("app-unit-four") == "work"
  end

  # The checkout is the framework's own clone, and `start_main` goes through `MCP` to `Mains`:
  # a reserved name is refused for a main session and for the operator alike.
  test "the whole tree runs under a home whose path has a space (F-175)", ctx do
    assert ctx.home =~ "Application Support/app/framework"
    parts = start(ctx.config)
    checkout = ctx.config.projects["app"].repo
    assert checkout =~ "Application Support/app/framework/checkouts/"
    assert {:ok, %{path: ^checkout, clean: "true"}} = Mains.checkout(parts.mains, "app")

    assert started!(MCP.call(parts.mcp, "app-main", "start_delegate", args("unit/one"))) ==
             "app-unit-one"

    # The stand-in answers its brief at once: the delegate's report is taken, and its session
    # row exists, never refused.
    {:ok, ddb} = Delegates.Table.open(Path.join(ctx.home, "caf.db"))
    {:ok, %{report: "taken"}} = row(ddb, &(&1.report == "taken"))
    assert %{session_id: id} = Table.get(ctx.sessions, "ws", "app-unit-one")
    assert is_binary(id)

    # The declared main session is the delegate's parent in the tree.
    {:ok, tree} = MCP.operate(parts.mcp, "agents", %{"full" => true})

    assert [%{name: "app-main", kind: "main"}, %{name: "app-unit-one", parent: "app-main"}] =
             tree.agents
  end

  test "build_node asks the tree's builder, which knows only the hosts a node is to run on",
       ctx do
    commit = String.duplicate("a", 40)
    times = %{timeout: scaled(60_000), sync: 60_000, lease_wait: scaled(60_000)}
    build = Map.merge(times, %{project: "app", command: ["make"], out: "rel", cores: 2})
    mac = CodingAgentFramework.Host.ssh("mac", "/nonexistent/ssh", "caf@mac", program!(:kill))
    home = "/var/lib/caf/node"
    hosts = %{"mac" => %{host: mac, dir: "/var/lib/caf/fw", pool: true, node: %{home: home}}}
    more = [node_build: build, hosts: hosts, pool: %{revision: "abc"}, commit: commit]
    {:ok, config} = Config.new(Keyword.merge(ctx.fields, more))
    parts = CodingAgentFramework.parts(start_supervised!({CodingAgentFramework, config}))

    assert CodingAgentFramework.build_node(ctx.i, "box", commit) ==
             {:refused, {:not_a_node, "box"}}

    # A host with a node is known, and its release goes to the node's home, not to the pool's folder.
    # No ssh is there, so the build gets no further than the reach of the host.
    assert {:ok, %{homes: %{"mac" => ^home}}} = GenServer.call(parts.node_build, :setup)
    assert {no, why} = CodingAgentFramework.build_node(ctx.i, "mac", commit)
    assert no in [:refused, :unknown] and not match?({:not_a_node, _}, why)
  end

  test "build_node in a tree with no node_build is refused", ctx do
    start(ctx.config)
    commit = String.duplicate("a", 40)
    assert CodingAgentFramework.build_node(ctx.i, "box", commit) == {:refused, :no_node_build}
  end

  test "Mains holds the project's checkout and serves start_main", ctx do
    parts = start(ctx.config)
    checkout = ctx.config.projects["app"].repo

    assert {:ok, %{path: ^checkout, branch: "main", clean: "true"}} =
             Mains.checkout(parts.mains, "app")

    args = %{"project" => "app", "name" => "framework", "brief" => "Go."}

    assert {:refused, {:running, "framework"}} =
             MCP.call(parts.mcp, "app-main", "start_main", args)

    assert {:refused, {:running, "operator"}} =
             Operator.start_main(parts.mcp, "app", "operator", "Go.")

    assert {:refused, {:unknown_project, "web"}} =
             Operator.start_main(parts.mcp, "web", "web-main", "Go.")

    # A name past the room the home leaves for its socket (F-169's new-2, F-172) is refused
    # before any row: a main session's, and a delegate's from its branch.
    room = Config.name_room(ctx.config).agent
    long = "app-" <> String.duplicate("m", room)

    assert {:refused, {:bad, :name, {:longer_than, ^room}}} =
             Operator.start_main(parts.mcp, "app", long, "Go.")

    assert {:refused, {:bad, :name, {:longer_than, ^room}}} =
             MCP.call(
               parts.mcp,
               "app-main",
               "start_delegate",
               args("unit/" <> String.duplicate("b", room))
             )

    # A main's effort goes through the tool and the operator's start to `Mains`, which checks
    # its level before any row (F-361).
    bad = Map.merge(args, %{"name" => "app-two", "effort" => "extreme"})
    assert {:refused, {:bad, :effort}} = MCP.call(parts.mcp, "app-main", "start_main", bad)

    assert {:refused, {:bad, :effort}} =
             Operator.start_main(parts.mcp, "app", "app-two", "Go.", nil, effort: "extreme")

    {:ok, ddb} = Delegates.Table.open(Path.join(ctx.home, "caf.db"))
    assert Delegates.Table.rows(ddb, "ws") == []
    {:ok, starts} = Mains.Starts.open(Path.join(ctx.home, "caf.db"))
    assert Mains.Starts.rows(starts, "ws") == []

    # The operator's resume of a main session (F-143's new-1) claims its state and goes to
    # `Mains`, which resumes only one whose process ended: a declared one has none. That is
    # checked on the state before the claim (F-149), so no claim is taken and a second resume
    # is refused the same way. An answer's request is checked against the state's held before
    # any claim too (F-148): a declared one holds none.
    assert {:refused, {:not_stopped, "declared"}} = Operator.resume(parts.mcp, "app-main")
    assert {:refused, {:not_stopped, "declared"}} = Operator.resume(parts.mcp, "app-main")
    assert {:refused, {:not_held, "1"}} = Operator.answer(parts.mcp, "app-main", "1", "allow")
    assert {:ok, []} = Acts.rows(parts.acts, target: "app-main")

    # The operator's interrupt of a main session goes to `Mains` (F-258): a declared one has no
    # process, which is checked on the state before the claim, so it takes none. No main session
    # interrupts itself through the tool.
    assert {:refused, :gone} = Operator.interrupt(parts.mcp, "app-main")
    assert {:ok, []} = Acts.rows(parts.acts, target: "app-main")

    assert {:refused, :no_self_fix} =
             MCP.call(parts.mcp, "app-main", "interrupt", %{"agent" => "app-main"})

    # A main session's end (F-143) is the operator's: a declared one with no delegate ends at
    # once, and its name never starts again.
    assert {:refused, :operator_only} =
             MCP.call(parts.mcp, "app-main", "end", %{"agent" => "app-main"})

    assert {:ok, :ended} = Operator.end(parts.mcp, "app-main")

    # The operator's answer of a main session's held permission request goes to `Mains`, and
    # through `Intake` (F-146's new-5), on a state of its own: an ended one holds none, and the
    # refusal takes no claim, so the same answer is refused the same way again.
    assert {:refused, {:not_held, "1"}} = Operator.answer(parts.mcp, "app-main", "1", "allow")
    assert {:refused, {:not_held, "1"}} = Operator.answer(parts.mcp, "app-main", "1", "allow")

    assert {:refused, {:running, "app-main"}} =
             Operator.start_main(parts.mcp, "app", "app-main", "Go.")
  end

  # The topics the parts write, as they declare them, each word they fill in as `x`.
  defp written do
    for {_key, shapes} <- CodingAgentFramework.writes(),
        shape <- shapes,
        do: String.replace(shape, "*", "x")
  end

  # What each part must be handed to settle (`docs/design.md`, "The parts"): beside the
  # `Tracker`, which reads every topic.
  @needs %{
    # A held wait on a service is read at each change of its row (F-888).
    "services" => [:waits],
    # A row waiting on a busy agent goes once its session file reads idle (F-835).
    # The handover queue judges an agent by its process and its acts (F-788).
    # A delegate whose session file moved is walked again (F-877).
    "registry" => [:sessions, :mover, :mailbox, :handover, :delegates],
    # A headless session's windows and limit are Usage's (F-181); its held request is a
    # permission prompt (F-190).
    "stream" => [
      :sessions,
      # A node carries out the instance's orders by what its rows say (F-891).
      :orders,
      # And tells it what its agents ask of a person.
      :node_prompts,
      :delegates,
      :mailbox,
      :mover,
      :usage,
      :stuck_backgrounds,
      :limits,
      :prompts
    ],
    "tmux" => [:sessions, :recoveries],
    "sessions" => [
      :orders,
      :node_ends,
      :delegates,
      :mailbox,
      :ends,
      :mover,
      :scheduler,
      :mains,
      :prompts,
      :absent_mains,
      :limits,
      :refusals,
      :handover,
      # The feed of agents reads both tables at their writers' cues (F-755).
      :feed_agents,
      # A session that began to run is judged (F-895).
      :settings,
      :reconnects
    ],
    # A start that waits at a usage limit is a limit prompt (F-196), and a waited resume's end
    # settles its healer's claim (F-203).
    "mains" => [:scheduler, :prompts, :absent_mains],
    # A transcript's limit line is the account's record (F-185).
    # A refused call is a row the operator sees (F-381).
    "transcripts" => [
      :delegates,
      :mailbox,
      :hooks_silent,
      :usage,
      :limits,
      :interventions,
      :refusals
    ],
    # A start tied to a feature moves it (F-431).
    "delegates" => [:mailbox, :scheduler, :prompts, :records, :feed_agents],
    # A remedy answered `act` stays in the inbox until its act's row ends (F-196).
    "acts" => [:prompts, :handover],
    # A session judged again is one whose main may need a restart (F-895).
    "settings" => [:handover],
    # An account's record marks and moves its delegates (F-416b), and starts a delegate's start
    # waiting at a usage limit once it reads room (F-503b).
    "usage" => [:scheduler, :limits, :delegates],
    # A run's or a job's end is a held wait's (F-888), and a node's build waits for its job (F-891).
    "jobs" => [:scheduler, :waits, :node_build],
    "runs" => [:runs_results, :waits],
    # A lease's end takes back the weight of its run (F-1004).
    "scheduler" => [:host_moves, :runs_weights],
    # An allow once message's delivery starts its grant's window (F-691).
    "mailbox" => [:delegates, :mover, :prompts, :refusals],
    # The inbox reads every hook row's cue: a held request opens a prompt (F-179).
    # A StopFailure or a quota_auto_resume_* is the limit's screen to read again (F-186).
    # An allow waits on its session's ConfigChange; an ended agent's rules go (sessions; F-385).
    # A StopFailure or a Stop marks or clears a lost login (F-857).
    # A background call, a stop and a subagent's stop make its command's record (F-888).
    # A delegate whose session had an event is walked again (F-877).
    "intake" => [
      :settings,
      :prompts,
      :hooks_silent,
      :limits,
      :interventions,
      :refusals,
      :login_events,
      :backgrounds,
      :once_ends,
      :delegates
    ],
    # A link that is stuck is a symptom (F-925). A run waits for its own host's link to be heard (F-891).
    "links" => [:stuck_links, :scheduler],
    # An idle turn's waiter is the moment `/mcp reconnect all` can be typed (F-720b).
    "waiters" => [
      # Its pattern takes them in, and it reads no row for them (F-895).
      :settings,
      :mailbox,
      :prompts,
      :hooks_silent,
      :limits,
      :interventions,
      :refusals,
      :reconnects,
      :login_events,
      :backgrounds,
      :once_ends,
      :delegates
    ],
    # A row owes an end, which only the healer makes (F-953).
    "owed" => [:recoveries],
    # A symptom the healer asks about is a remedy prompt (F-182); its answer is the healers'
    # clear (F-183).
    "watch" => [:prompts, :recoveries, :absent_mains, :stuck_backgrounds, :limits],
    # A login a check refused is a login prompt (F-181); a mark cleared lets rows held at a
    # logged-out screen go in (F-582). A node tells its instance each change (F-891). A resume that
    # waits for its main's own account goes on once that one is logged in again (F-1093).
    "logins" => [:prompts, :mains, :mailbox, :login_facts],
    # A run on another host takes a message, and its word settles the row (F-929).
    # A give-up takes the agent's request out of the inbox. An agent that ended there gives back what it held.
    "host_agents" => [:ends, :host_caller, :host_reports, :mailbox, :prompts],
    # A call of an agent there came, or its answer did not reach it (F-891).
    "host_calls" => [:host_caller],
    # A run of an agent there came, or its process is gone, which frees its lease (F-891).
    "host_runs" => [:scheduler, :host_asker],
    # What an agent there asks of a person is a prompt, and the inbox alone shows it (F-891).
    "host_prompts" => [:prompts]
  }

  test "an app that wires only the parts' declarations hands each part every cue it needs" do
    cues = start_supervised!({Cues, parts: CodingAgentFramework.reads()})

    # A stand-in for each part: it keeps whatever the part's own `cue` sends it.
    stand_ins =
      for {key, _} <- CodingAgentFramework.reads(), into: %{}, do: {key, spawn_link(&keep/0)}

    for {key, pid} <- stand_ins, do: Cues.started(cues, key, pid)

    # Each topic a part reads, some part writes.
    for {key, %{topics: patterns}} <- CodingAgentFramework.reads(),
        patterns != :all,
        pattern <- patterns do
      reader = [{key, %{topics: [pattern], cue: nil}}]
      assert Enum.any?(written(), &(Cues.routes(reader, &1) == [key])), pattern
    end

    for topic <- written() do
      Cues.cue(cues, %{topic: topic, ids: []})
      # Once Cues has handled the cue, each stand-in has it in its queue, before the ask.
      state_of(cues)
      got = for {key, pid} <- stand_ins, kept(pid) != [], do: key

      kind =
        if String.ends_with?(topic, ":waiters"), do: "waiters", else: hd(String.split(topic, ":"))

      assert Enum.sort(got) == Enum.sort([:tracker | Map.get(@needs, kind, [])]), topic
    end
  end

  defp keep(kept \\ []) do
    receive do
      {:kept, from} ->
        send(from, {:kept, self(), Enum.reverse(kept)})
        keep([])

      message ->
        keep([message | kept])
    end
  end

  defp kept(pid) do
    send(pid, {:kept, self()})
    assert_receive {:kept, ^pid, kept}
    kept
  end

  # Kills the delegate's current process, once the stand-in has taken `n` messages.
  defp kill_delegate(ctx, killed, n) do
    pids = Path.join(ctx.dir, "pids")

    {:ok, pid} =
      await(
        fn ->
          if length(HeadlessStandIn.taken(ctx.dir)) >= n,
            do: ok(List.first(File.ls!(pids) -- killed))
        end,
        scaled(20_000)
      )

    kill(pid)
    [pid | killed]
  end

  defp row(ddb, ok?) do
    await(
      fn ->
        row = List.last(Delegates.Table.rows(ddb, "ws"))
        if row && ok?.(row), do: {:ok, row}, else: row
      end,
      scaled(20_000)
    )
  end

  # The inbox on the whole tree (F-179): a delegate's held permission request is a prompt, cued
  # on `prompts` to the app's subscriber, its parent told once through `Mailbox`, and answered
  # once through `answer/4`; the operator's `answer_startup` goes through the same inbox.
  test "a delegate's held request is in the inbox, cued, told to its parent, answered once",
       ctx do
    parts = start(ctx.config)
    {:ok, %{ref: _}} = CodingAgentFramework.subscribe(ctx.i, ["prompts"])

    name = started!(MCP.call(parts.mcp, "app-main", "start_delegate", args("unit/one")))

    {:ok, sid} =
      await(fn -> ok(Table.get(ctx.sessions, "ws", name).session_id) end, scaled(20_000))

    tool = %{"tool_use_id" => "t1", "tool_name" => "Bash", "tool_input" => %{"command" => "ls"}}
    hook = %{"hook_event_name" => "PermissionRequest", "session_id" => sid}
    body = JSON.encode!(Map.merge(hook, tool))

    holder =
      Task.async(fn ->
        {:ok, {:held, id, ref, _wait}} =
          CodingAgentFramework.Intake.post(parts.intake, "work", body)

        receive do
          {^ref, {:decision, decision}} ->
            CodingAgentFramework.Intake.written(parts.intake, id, ref)
            decision
        after
          20_000 -> :timeout
        end
      end)

    assert_receive {:caf_cue, %{topic: "prompts", ids: [id]}}, scaled(20_000)
    assert {:ok, [p]} = CodingAgentFramework.prompts(ctx.i, subtree: "app-main")
    assert %{id: ^id, kind: "permission", agent: ^name, parent: "app-main", project: "app"} = p
    assert {:ok, []} = CodingAgentFramework.prompts(ctx.i, kind: "dialog")

    {:ok, mtable} = Mailbox.Table.open(Path.join(ctx.home, "caf.db"))

    # The inbox tells the parent after its cue, and a read no longer waits on the inbox (F-785).
    {:ok, told} =
      await(fn ->
        rows = Mailbox.Table.open_rows(mtable)
        told = for %{kind: "prompt", to_agent: "app-main"} = m <- rows, do: m
        if told == [], do: {:not_yet, told}, else: {:ok, told}
      end)

    assert [%{from_agent: ^name, text: "waiting on permission: Bash. " <> input}] = told
    assert input =~ "\ncommand: ls\n``` (prompt "

    assert {:ok, :sent} = CodingAgentFramework.answer(ctx.i, id, "allow", "sam")
    assert Task.await(holder, scaled(25_000)) =~ ~s("behavior":"allow")
    assert {:refused, :settled} = CodingAgentFramework.answer(ctx.i, id, "deny", "sam")
    assert_receive {:caf_cue, %{topic: "prompts", ids: [^id]}}, scaled(20_000)
    assert {:refused, :no_instance} = CodingAgentFramework.prompts("nope")

    # The operator's answer of a dialog the agent never showed: the inbox has none.
    assert {:refused, :settled} =
             CodingAgentFramework.Operator.answer_startup(parts.mcp, name, "trust", "Yes")
  end

  # F-310: a main whose delegate waits on a startup dialog sees it, to tell the person what to
  # answer: `agents` gives the inbox's prompt for it, and `look` answers the dialog while there
  # is no session. Who answers is unchanged: an agent's answer of it is refused, and the
  # operator's, by the id the main read, settles it. The trust and imports dialogs before it are
  # the operator's rule's, in the delegate's worktree (F-286, F-313); it waits on a start's menu.
  test "a main sees the startup dialog its delegate waits on; only the operator answers it",
       ctx do
    claude =
      ScreenStandIn.write!(ctx.dir, "2.1.322", stand_in_idle(),
        dialogs: [:trust, :imports, :menu]
      )

    {:ok, config} = Config.new(Keyword.put(ctx.fields, :claude, claude))
    parts = start(config)
    start = Map.put(args("unit/one"), "interactive", true)
    assert {:unknown, _} = MCP.call(parts.mcp, "app-main", "start_delegate", start)

    {:ok, [p]} =
      await(
        fn ->
          case CodingAgentFramework.prompts(ctx.i, kind: "dialog") do
            {:ok, [_] = ps} -> {:ok, ps}
            _ -> nil
          end
        end,
        scaled(20_000)
      )

    name = p.agent
    assert String.starts_with?(p.id, "dialog:#{name}:")
    assert String.ends_with?(p.id, ":start_menu")

    {:ok, tree} = MCP.operate(parts.mcp, "agents", %{"full" => true})
    assert %{state: "dialog", dialog: dialog} = Enum.find(tree.agents, &(&1.name == name))

    assert dialog == %{
             id: p.id,
             kind: "start_menu",
             status: "open",
             text: p.text,
             options: p.options
           }

    assert [_, _ | _] = dialog.options
    refute Map.has_key?(Enum.find(tree.agents, &(&1.name == "app-main")), :dialog)

    assert {:ok, %{state: "dialog", requests: _, dialog: ^dialog} = looked} =
             MCP.call(parts.mcp, "app-main", "look", %{"agent" => name})

    refute Map.has_key?(looked, :events)

    # An agent's answer of it is refused as before: the `answer` tool holds no dialog, and
    # `answer_startup` is the operator's.
    allow = Enum.find(dialog.options, &(&1 =~ ~r/\AYes/))
    answer = %{"agent" => name, "request" => dialog.id, "label" => "allow"}
    id = dialog.id
    assert {:refused, {:not_held, ^id}} = MCP.call(parts.mcp, "app-main", "answer", answer)
    startup = %{"agent" => name, "kind" => "start_menu", "label" => allow}

    assert {:refused, :operator_only} =
             MCP.call(parts.mcp, "app-main", "answer_startup", startup)

    assert {:ok, _} = CodingAgentFramework.answer(ctx.i, dialog.id, allow, config.operator)

    assert File.read!(Path.join(ctx.dir, "imports")) == "yes"

    {:ok, _} =
      await(fn -> if ScreenStandIn.menu_answers(ctx.dir) == [allow], do: {:ok, allow} end)

    assert {:refused, :settled} = CodingAgentFramework.answer(ctx.i, dialog.id, allow, "sam")
  end

  # F-994: the menu that a hook's `ask` draws has one card, the one `Screen` reads. Its `PermissionRequest`
  # carries no `tool_use_id` and is not held, so it opens no second one. The card goes with the menu, whoever
  # answers: a press of the card, or a key in the terminal.
  for {release, by} <- [{"2.1.322", :card}, {"2.1.354", :card}, {"2.1.354", :terminal}] do
    test "a permission menu on #{release} has one card, which goes when the #{by} answers", ctx do
      claude =
        ScreenStandIn.write!(ctx.dir, unquote(release), stand_in_idle(), permission: true)

      {:ok, config} = Config.new(Keyword.put(ctx.fields, :claude, claude))
      parts = start(config)
      start = Map.put(args("unit/one"), "interactive", true)
      name = started!(MCP.call(parts.mcp, "app-main", "start_delegate", start))

      # A read of the inbox as it is, so a second card shows as two.
      cards = fn wanted ->
        await(
          fn ->
            {:ok, ps} = CodingAgentFramework.prompts(ctx.i, agent: name)
            if length(ps) == wanted, do: {:ok, ps}, else: {:not_yet, ps}
          end,
          scaled(20_000)
        )
      end

      {:ok, [%{id: id} = card]} = cards.(1)
      assert %{kind: "dialog", status: "open", options: ["Yes", "No", "esc"]} = card
      assert String.starts_with?(id, "dialog:#{name}:") and String.ends_with?(id, ":menu")
      assert card.text =~ "touch ran"

      body =
        JSON.encode!(%{
          "hook_event_name" => "PermissionRequest",
          "session_id" => Table.get(ctx.sessions, "ws", name).session_id,
          "tool_name" => "Bash",
          "tool_input" => %{"command" => "touch ran", "description" => "Touch a file"}
        })

      posted = CodingAgentFramework.Intake.post(parts.intake, "work", body)
      refute match?({:ok, {:held, _, _, _}}, posted)
      assert {:ok, [%{id: ^id}]} = CodingAgentFramework.prompts(ctx.i, agent: name)

      case unquote(by) do
        :card ->
          assert {:ok, :sent} = CodingAgentFramework.answer(ctx.i, id, "Yes", "sam")

        :terminal ->
          {:ok, server} = CodingAgentFramework.server(config)
          {:ok, panes} = Tmux.list_panes(server)
          pane = Enum.find_value(panes, &(&1.tag == name && &1.pane))
          assert {:ok, :sent} = Tmux.write(server, pane, name, {:keys, ["Enter"]})
      end

      {:ok, []} = cards.(0)
      assert ScreenStandIn.menu_answers(ctx.dir) == ["Yes"]

      # Every prompt the inbox ever listed for the agent: no second card came and went.
      assert {:ok, %{prompts: [%{id: ^id}]}} = CodingAgentFramework.answered(ctx.i, agent: name)
      assert {:refused, :settled} = CodingAgentFramework.answer(ctx.i, id, "Yes", "sam")
    end
  end

  # The Watch on the whole tree (F-182): a symptom the healer asks about is cued on `watch`,
  # read by `symptoms/2`, and is a remedy prompt; the list is the config's, widened only by
  # the operator.
  test "the Watch's symptoms and allow-list are the app's to read, and its prompt answered",
       ctx do
    parts = start(ctx.config)
    {:ok, _} = CodingAgentFramework.subscribe(ctx.i, ["watch", "prompts"])

    assert {:ok, %{"lost_viewer" => %{remedy: "reopen", cap: 10, allowed: true}}} =
             CodingAgentFramework.remedies(ctx.i, :list)

    assert {:refused, {:bad, :request}} =
             CodingAgentFramework.remedies(ctx.i, {:drop, "lost_viewer", :why})

    assert {:ok, false} = CodingAgentFramework.remedies(ctx.i, {:revoke, "end_owed", "sam"})

    sym = %{kind: "end_owed", target: "app-main", state: "k1", source: "healer", since: 1}
    {:ok, %{id: sid}} = CodingAgentFramework.Watch.record(parts.watch, sym)
    {:ok, ^sid} = CodingAgentFramework.Watch.ask(parts.watch, sym, :not_on_list)
    assert_receive {:caf_cue, %{topic: "watch", ids: [^sid]}}, scaled(20_000)

    assert {:ok, [%{id: ^sid, status: "asked"}]} =
             CodingAgentFramework.symptoms(ctx.i, kind: "end_owed")

    assert_receive {:caf_cue, %{topic: "prompts", ids: ["remedy:" <> _ = id]}}, scaled(20_000)
    assert {:ok, :answered} = CodingAgentFramework.answer(ctx.i, id, "approve", "sam")
    assert {:ok, %{"end_owed" => %{allowed: true}}} = CodingAgentFramework.remedies(ctx.i, :list)
    assert {:refused, :no_instance} = CodingAgentFramework.symptoms("nope")
  end

  # F-888: a background call's row, as `Intake` keeps it, is a command the app reads and is cued
  # of, the part wired by the declarations.
  test "a background call's row is a command the app reads, cued once", ctx do
    parts = start(ctx.config)
    {:ok, _} = CodingAgentFramework.subscribe(ctx.i, ["backgrounds"])
    db = Path.join(ctx.config.home, "caf.db")
    {:ok, table} = Table.open(db)
    row = %{host: "ws", name: "app-bg", socket: "app-bg", account: "work"}
    row = Map.merge(row, %{cwd: ctx.dir, role: "parent", resume: nil})
    Table.update(table, Table.starting(table, row), session_id: "s-bg")

    {:ok, intake} = CodingAgentFramework.Intake.Table.open(db)
    kept = %{"task" => "b1", "kind" => "monitor", "command" => "sleep 9"}
    data = JSON.encode!(%{"agent_id" => "a1", "background" => kept})
    event = %{key: "bg", event: "PostToolUse", session_id: "s-bg", data: data}
    event = Map.merge(event, %{problem: nil, hold: nil})
    at = System.os_time(:millisecond)
    {:new, _} = CodingAgentFramework.Intake.Table.insert(intake, row.host, "work", event, at)
    :ok = CodingAgentFramework.Backgrounds.cue(parts.backgrounds)

    assert_receive {:caf_cue, %{topic: "backgrounds", ids: [_]}}, scaled(20_000)

    assert {:ok, [%{agent: "app-bg", task: "b1", owner: "a1"}]} =
             CodingAgentFramework.background_commands(ctx.i, "app-bg")

    # The `Mover`, which starts before the part, reads the same rows for a move's blockers.
    assert {:ok, [%{task: "b1", owner: "a1"}]} =
             state_of(parts.mover).commands.("app-bg")

    assert {:refused, :no_instance} = CodingAgentFramework.background_commands("nope")

    # Its stop reaches the part through the tool; a `Monitor` has no process to end.
    assert {:refused, {:no_pid, %{unread: "monitor", works: :task_stop, by: "app-bg"}}} =
             CodingAgentFramework.Operator.stop_background(parts.mcp, "app-bg", "b1")
  end

  # F-381: a call Claude Code's check refused, in a transcript the tree's `Transcripts` reads,
  # is cued on `refusals:<host>` and read by `refusals/2`, the part wired by the declarations.
  test "a refused call in a transcript is a row the app reads, cued once", ctx do
    parts = start(ctx.config)
    {:ok, _} = CodingAgentFramework.subscribe(ctx.i, ["refusals"])
    file = Path.join(ctx.dir, "s9.jsonl")
    id = ScreenStandIn.refuse(file, :rule, session: "s9")
    {:ok, _} = CodingAgentFramework.Transcripts.read(parts.transcripts, [{"work", "s9", file}])

    refusal = "refusal:work:s9:#{id}"
    assert_receive {:caf_cue, %{topic: "refusals:" <> _, ids: [^refusal]}}, scaled(20_000)

    assert {:ok, [%{refusal_id: ^refusal, kind: "permission-rule", tool_name: "Bash"}]} =
             CodingAgentFramework.refusals(ctx.i, limit: 10)

    assert {:refused, {:bad, :limit}} = CodingAgentFramework.refusals(ctx.i, limit: 500)
    assert {:refused, :no_instance} = CodingAgentFramework.refusals("nope")
  end

  # F-265: an app reads its agents' rows by session id or by a meta key, each with the turn the
  # tree reads. The stand-in's `bg` brief keeps its delegate in a turn while its background
  # command runs (no line is written to the FIFO here), and a stopped delegate ends for good.
  test "an app reads agent rows by session id or by a meta key, with their turn", ctx do
    parts = start(ctx.config)
    {_, 0} = System.cmd(program!(:mkfifo), [Path.join(ctx.dir, "bg.fifo")])

    assert started!(MCP.call(parts.mcp, "app-main", "start_delegate", args("unit/one"))) ==
             "app-unit-one"

    bg = Map.put(args("unit/two"), "brief", "bg go")

    assert started!(MCP.call(parts.mcp, "app-main", "start_delegate", bg)) == "app-unit-two"

    for name <- ~w(app-unit-one app-unit-two),
        do:
          {:ok, _} = CodingAgentFramework.Sessions.put_meta(parts.sessions, name, %{"epic" => 7})

    turns = fn by ->
      with {:ok, rows} <- CodingAgentFramework.agent_rows(ctx.i, by),
           do: {:ok, Enum.map(rows, &{&1.name, &1.turn})}
    end

    # By a meta key: both rows, one idle after its report and one in a turn.
    {:ok, _} =
      await(
        fn ->
          want = {:ok, [{"app-unit-one", "idle"}, {"app-unit-two", "working"}]}
          if turns.(meta: {"epic", 7}) == want, do: want
        end,
        scaled(20_000)
      )

    # By session id: the one row, as `agent_rows/1` gives it, with its turn.
    two = Table.get(ctx.sessions, "ws", "app-unit-two")
    {:ok, %{agents: all}} = CodingAgentFramework.agent_rows(ctx.i)
    listed = Enum.find(all, &(&1.name == "app-unit-two"))

    assert {:ok, [row]} = CodingAgentFramework.agent_rows(ctx.i, session_id: two.session_id)

    assert Enum.sort(Map.keys(row)) ==
             Enum.sort([:turn, :lost_login, :subagents, :owing | Map.keys(listed)])

    assert {row.lost_login, row.subagents, row.owing} == {nil, [], []}
    assert {row.id, row.name, row.turn} == {listed.id, "app-unit-two", "working"}

    # A tree whose agents are not loaded hides no row: only the tree's fields are unknown (F-866).
    :sys.replace_state(
      parts.tracker,
      fn s ->
        fold = Tracker.Fold.loading(s.fold, "sessions:ws")
        %{s | fold: elem(Tracker.Fold.read(fold, "sessions:ws", :all, {:unknown, :test}), 0)}
      end,
      scaled(5_000)
    )

    assert {:ok, [unread]} = CodingAgentFramework.agent_rows(ctx.i, session_id: two.session_id)
    assert {unread.turn, unread.owing} == {"unread", ["sessions:ws"]}
    assert {unread.id, unread.name, unread.status} == {row.id, row.name, row.status}

    # That call started a load, and the turn is read again.
    want = {:ok, [{"app-unit-two", "working"}]}

    {:ok, _} =
      await(fn -> if turns.(session_id: two.session_id) == want, do: want end, scaled(20_000))

    # Ended: stopped once idle, then ended for good.
    {:ok, :stopped} =
      CodingAgentFramework.Sessions.stop(parts.sessions, "app-unit-one", press: @press)

    {:ok, :ended} = CodingAgentFramework.Sessions.ended(parts.sessions, "app-unit-one")
    one = Table.get(ctx.sessions, "ws", "app-unit-one")

    {:ok, _} =
      await(fn ->
        want = {:ok, [{"app-unit-one", "ended"}]}
        if turns.(session_id: one.session_id) == want, do: want
      end)

    # No match, a key of no read, a value out of shape, and no instance of that name.
    assert {:ok, []} = CodingAgentFramework.agent_rows(ctx.i, meta: {"epic", 8})
    assert {:ok, []} = CodingAgentFramework.agent_rows(ctx.i, session_id: "no-such-session")
    assert {:refused, {:bad, :ticket}} = CodingAgentFramework.agent_rows(ctx.i, ticket: 41)
    assert {:refused, {:bad, :meta}} = CodingAgentFramework.agent_rows(ctx.i, meta: {"epic", 7.5})
    assert {:refused, {:bad, :by}} = CodingAgentFramework.agent_rows(ctx.i, [])

    assert {:refused, {:bad, :by}} =
             CodingAgentFramework.agent_rows(ctx.i, session_id: "a", meta: {"epic", 7})

    assert {:refused, :no_instance} = CodingAgentFramework.agent_rows("nope", session_id: "a")
  end

  # F-589, the reads a panel takes: a headless delegate whose turn ended on a lost login reads
  # `logged_out`, not `idle`, with its reason; once the delegate ended, its row keeps the
  # reason. The stand-in's process stays after the lost turn (F-570's new-2, either shape).
  test "an app reads a lost login as the turn logged_out, and its reason once the row ended",
       ctx do
    parts = start(ctx.config)
    File.write!(Path.join(ctx.dir, "logged_out"), "logged_out stays")

    assert started!(MCP.call(parts.mcp, "app-main", "start_delegate", args("unit/one"))) ==
             "app-unit-one"

    sid = Table.get(ctx.sessions, "ws", "app-unit-one").session_id

    read = fn ->
      with {:ok, [row]} <- CodingAgentFramework.agent_rows(ctx.i, session_id: sid),
           do: {row.turn, row.lost_login}
    end

    want = {"logged_out", "logged_out"}
    assert {:ok, ^want} = await(fn -> if read.() == want, do: {:ok, want} end, scaled(20_000))

    failed = fn ->
      case rows(ctx) do
        {:ok, %{delegates: [%{status: "failed", reason: reason}]}} -> ok(reason)
        _not_yet -> nil
      end
    end

    assert {:ok, ~s(["logged_out","logged_out"])} = await(failed, scaled(20_000))

    # The parent's end of the failed delegate: its process stopped, and its row done for good.
    assert {:ok, _} =
             CodingAgentFramework.Sessions.stop(parts.sessions, "app-unit-one",
               press: @press,
               force: true
             )

    free = fn -> Agents.free?(Table.get(ctx.sessions, "ws", "app-unit-one")) || nil end
    assert {:ok, _} = await(fn -> ok(free.()) end, scaled(20_000))
    assert {:ok, :ended} = CodingAgentFramework.Sessions.ended(parts.sessions, "app-unit-one")

    want = {"ended", "logged_out"}
    assert {:ok, ^want} = await(fn -> if read.() == want, do: {:ok, want} end, scaled(20_000))
  end

  defp rows(ctx), do: CodingAgentFramework.agent_rows(ctx.config)

  defp ok(nil), do: nil
  defp ok(value), do: {:ok, value}

  # A start that holds the call for its outcome (F-708): the lines after it read its row.
  defp args(branch) do
    %{"project" => "app", "branch" => branch, "model" => "opus", "brief" => "Go.", "wait" => true}
  end

  # F-930, F-932: under load the logins store can be busy, so no account could be checked, and
  # the start answers `{:unknown, {:none_usable, _}}`. Its text tells an agent to ask again, so
  # the test does, on exactly that answer and within one bound; any other answer ends the wait.
  defp start_past_busy(mcp, args) do
    {:ok, {:answer, answer}} =
      await(
        fn ->
          case MCP.call(mcp, "app-main", "start_delegate", args) do
            {:unknown, {:none_usable, _}} = unknown -> {:not_yet, unknown}
            answer -> {:ok, {:answer, answer}}
          end
        end,
        scaled(20_000)
      )

    answer
  end

  # F-987: under load the mailbox's store can be busy, and the answer is `{:unknown, :store_busy}`.
  # An ask takes one answer, so each round first reads whether an earlier one was stored, and
  # answers only when none was. Any other outcome ends the wait.
  defp answered_past_busy(mailbox, id, answer) do
    {:ok, {:outcome, outcome}} =
      await(
        fn ->
          outcome =
            case Mailbox.asked(mailbox, id) do
              {:ok, %{answer: nil}} -> Mailbox.answer(mailbox, id, answer)
              {:ok, %{answer: %{id: a}}} -> {:ok, {:queued, a}}
              other -> other
            end

          case outcome do
            {:unknown, :store_busy} = busy -> {:not_yet, busy}
            outcome -> {:ok, {:outcome, outcome}}
          end
        end,
        scaled(20_000)
      )

    outcome
  end

  # The delegate's name from a start the next lines rely on (F-331). A start whose lease queued,
  # or that waits at a usage limit, answers `{:ok, _}` before its Sessions row exists, so it
  # fails here, at the start, rather than at a later read of the row.
  defp started!(answer) do
    assert {:ok, %{delegate: name} = started} = answer

    assert Map.take(started, [:queued, :waiting]) == %{},
           "the start answered before its session row: #{inspect(answer)}"

    name
  end

  defp pids(ctx),
    do: {:ok, for(n <- ~w(app-unit-one app-unit-two), do: Table.get(ctx.sessions, "ws", n).pid)}

  # F-314, F-335: a hook held open on the intake's port at a stop is answered with a pass before
  # the listener goes (`Intake.Drain`): the request reads 200 with an empty body, its row says
  # `passed` right after the stop and after the next start, and the port takes no new
  # connection. With no request open, the listener does not wait out its bound.
  test "a tree stopped with a held hook open answers it with a pass, and the row says passed",
       ctx do
    parts = %{
      intake_http: %{shutdown_timeout: @subject_intake_shutdown},
      mcp_http: %{shutdown_timeout: @subject_mcp_shutdown}
    }

    config = %{ctx.config | parts: parts}
    sup = start_supervised!({CodingAgentFramework, config})

    # The start order `rest_for_one` stops in reverse: the drain right after the listener, and
    # the listener right after `Intake`. `which_children/1` lists the newest first.
    order = sup |> Supervisor.which_children() |> Enum.map(&elem(&1, 0)) |> Enum.reverse()
    at = Enum.find_index(order, &(&1 == :intake))
    assert Enum.slice(order, at, 3) == [:intake, :intake_http, :intake_drain]
    {:ok, _} = CodingAgentFramework.subscribe(ctx.i, ["intake"])

    hook = %{"hook_event_name" => "PermissionRequest", "session_id" => "f314"}
    tool = %{"tool_use_id" => "t1", "tool_name" => "Bash", "tool_input" => %{"command" => "ls"}}
    body = JSON.encode!(Map.merge(hook, tool))
    port = config.ports.intake
    {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])

    request =
      "POST /hooks/work HTTP/1.1\r\nhost: 127.0.0.1\r\ncontent-type: application/json\r\n" <>
        "x-caf-secret: #{hook_secret(ctx.home)}\r\ncontent-length: #{byte_size(body)}\r\n\r\n" <>
        body

    :ok = :gen_tcp.send(socket, request)
    {:ok, intake} = CodingAgentFramework.Intake.Table.open(Path.join(ctx.home, "caf.db"))
    [%{id: id, hold: "held"}] = held(intake)

    began = System.monotonic_time(:millisecond)
    :ok = stop_supervised(CodingAgentFramework.child_spec(config).id)
    took = System.monotonic_time(:millisecond) - began

    assert {:ok, "HTTP/1.1 200 OK\r\n" <> rest} = :gen_tcp.recv(socket, 0, 1_000)
    assert rest =~ ~r/content-length: 0\r\n/i
    assert {:error, :econnrefused} = :gen_tcp.connect(~c"127.0.0.1", port, [])

    assert [%{hold: "passed"}] = CodingAgentFramework.Intake.Table.rows_by_id(intake, [id])
    assert took < 20_000, "the stop took #{took} ms: the listener waited out its bound"
    start_supervised!({CodingAgentFramework, config})
    assert [%{hold: "passed"}] = CodingAgentFramework.Intake.Table.rows_by_id(intake, [id])
  end

  # F-1031: the tree tells `Intake` which sessions have an agent that may run. An entry whose answer
  # is not known stays, so this one goes only as the tree gave that answer.
  test "a lost call of an ended agent's session is forgotten as the tree starts", ctx do
    id = Table.declare(ctx.sessions, "ws", "app-old", "app")
    ended = [status: "stopped", account: "work", session_id: "s-old"]
    :ok = Table.update(ctx.sessions, id, ended)
    row = %{event: "PreToolUse", session_id: "s-old", key: "PreToolUse:s-old:t", prompt_id: "p"}
    file = OwedCalls.path(Path.join(ctx.home, "caf.db"), "ws")
    :ok = OwedCalls.write(file, [OwedCalls.entry("work", row, 1, 0)])

    start_supervised!({CodingAgentFramework, ctx.config})
    assert {:ok, []} = OwedCalls.read(file)
  end

  # F-1011: `Sessions` tells `Intake` which call a press refused.
  test "the tree's Sessions has its Intake to tell", ctx do
    parts = CodingAgentFramework.parts(start_supervised!({CodingAgentFramework, ctx.config}))
    told = GenServer.whereis(state_of(parts.sessions).intake)
    assert is_pid(told) and told == GenServer.whereis(parts.intake)
  end

  # F-335, F-340: a stop with no hook held and no wrapper queued drains nothing and changes no
  # intake row and no lease row.
  test "a tree stopped with no held hook settles no row", ctx do
    config = %{ctx.config | parts: %{intake_http: %{shutdown_timeout: @subject_intake_shutdown}}}
    parts = CodingAgentFramework.parts(start_supervised!({CodingAgentFramework, config}))
    {:ok, intake} = CodingAgentFramework.Intake.Table.open(Path.join(ctx.home, "caf.db"))
    {:ok, %{rows: before}} = CodingAgentFramework.Intake.Table.rows(intake, "ws", "work")
    leases = Scheduler.leases(parts.scheduler)

    :ok = stop_supervised(CodingAgentFramework.child_spec(config).id)

    assert {:error, :econnrefused} = :gen_tcp.connect(~c"127.0.0.1", config.ports.intake, [])
    assert {:ok, %{rows: ^before}} = CodingAgentFramework.Intake.Table.rows(intake, "ws", "work")
    {:ok, db} = Scheduler.Table.open(Path.join(ctx.home, "caf.db"))
    assert Scheduler.Table.all(db) == leases
  end

  # F-1004: the part is started with the tree's own `Scheduler`, whose store has no lease 7.
  test "a tree with a weight lowers a raised scope that has no lease", ctx do
    File.write!(ScopeStandIn.raised(ctx.dir), "Id=caf-x-a.run-7.scope\nCPUWeight=200\n")
    programs = Map.put(ScopeStandIn.programs(ctx.dir).paths, :busctl, "/nonexistent/busctl")
    more = [scope: :systemd_user, programs: programs, weight: %{heavy: 200}]
    {:ok, config} = Config.new(Keyword.merge(ctx.fields, more))
    parts = CodingAgentFramework.parts(start_supervised!({CodingAgentFramework, config}))

    state_of(parts.runs_weights)
    lowered = "--user set-property --runtime -- caf-x-a.run-7.scope CPUWeight=100"
    assert lowered in ScopeStandIn.sets(ctx.dir)
    assert {:refused, {:no_lease, 7}} = Scheduler.lease(parts.scheduler, 7)
  end

  test "a tree with a weight on a host that has none says so, and starts no part for it", ctx do
    {:ok, config} = Config.new([weight: %{heavy: 200}] ++ ctx.fields)

    log =
      CodingAgentFramework.TestLog.capture_log(fn ->
        parts = CodingAgentFramework.parts(start_supervised!({CodingAgentFramework, config}))
        refute is_map_key(parts, :runs_weights)
      end)

    assert log =~ "caf: `weight` does nothing on this host: its `scope` is :none"
  end

  # F-340, F-412: a heavy command's wrapper queued on the intake's port at a stop is told
  # `retry` by `Scheduler.Drain` before the listener goes, so the stop does not wait out the
  # listener's bound. The wrapper is not ended: it asks again under its id, and after the next
  # start it is granted once and runs once.
  test "a tree stopped with a wrapper queued tells it to retry, and grants it once after",
       ctx do
    parts = %{
      intake_http: %{shutdown_timeout: @subject_intake_shutdown},
      mcp_http: %{shutdown_timeout: @subject_mcp_shutdown}
    }

    heavy = [%{match: "^make", class: :heavy}]
    # One slot, so the second wrapper queues behind the first.
    resources = %{"seat" => 4, "slot" => 1}
    config = %{ctx.config | parts: parts, heavy: heavy, resources: resources}
    sup = start_supervised!({CodingAgentFramework, config})
    order = sup |> Supervisor.which_children() |> Enum.map(&elem(&1, 0)) |> Enum.reverse()
    at = Enum.find_index(order, &(&1 == :scheduler))
    assert Enum.slice(order, at, 2) == [:scheduler, :scheduler_drain]
    assert Enum.find_index(order, &(&1 == :intake_http)) < at
    # F-354, F-456: the remote runs' follow and drain right after `Jobs`, so a stop ends them
    # before `Jobs` too.
    jobs = Enum.find_index(order, &(&1 == :jobs))
    assert Enum.slice(order, jobs, 3) == [:jobs, :runs_follow, :runs_drain]

    wrapper = Path.join(ctx.home, "bin/caf-run")
    sh = fn cmd -> Shell.run(host(), program!(:sh), ["-c", cmd], timeout: scaled(40_000)) end
    gate = Path.join(ctx.dir, "gate")
    {:ok, _} = Shell.run(host(), program!(:mkfifo), [gate], timeout: scaled(5_000))

    # The one slot, held by a run until the test opens its gate.
    held = ~s(echo held > '#{gate}.ran'; exec cat '#{gate}')
    first = Task.async(fn -> sh.(~s('#{wrapper}' heavy toolu_h app-main -- "#{held}")) end)
    {:ok, _} = read_when(gate <> ".ran", "held")

    err = Path.join(ctx.dir, "queued.err")
    queued = ~s('#{wrapper}' heavy toolu_q app-main -- 'echo ran' 2> '#{err}')
    second = Task.async(fn -> sh.(queued) end)
    assert {:ok, _} = read_when(err, "caf-run: queued (position 1)\n")

    began = System.monotonic_time(:millisecond)
    :ok = stop_supervised(CodingAgentFramework.child_spec(config).id)
    took = System.monotonic_time(:millisecond) - began

    assert {:ok, _} = read_when(err, @stopping)
    assert took < 20_000, "the stop took #{took} ms: the listener waited out its bound"

    parts = CodingAgentFramework.parts(start_supervised!({CodingAgentFramework, config}))

    # The wrapper asked the new tree again: its request waits behind the held run.
    {:ok, _} =
      await(
        fn ->
          case Scheduler.waiting(parts.scheduler) do
            %{"slot" => 1} -> {:ok, :queued}
            other -> {:none, other}
          end
        end,
        scaled(20_000)
      )

    write_pipe!(gate, "go\n")
    assert {:ok, %{status: 0, output: "go\n"}} = Task.await(first, scaled(40_000))
    assert {:ok, %{status: 0, output: "ran\n"}} = Task.await(second, scaled(40_000))

    assert File.read!(err) =~
             ~r/\Acaf-run: queued \(position 1\)\ncaf-run: not granted yet \(stopping\); asking again for up to \d+ s\n\z/

    # The held run's lease is released by the reclaimer; the asked-again request has one grant.
    {:ok, _} =
      await(
        fn ->
          case lease(parts, "run:toolu_h") do
            %{released_at: at} when is_integer(at) -> {:ok, at}
            other -> {:held, other}
          end
        end,
        scaled(20_000)
      )

    assert [%{outcome: "refused", reason: "stopping"}, %{outcome: "granted"}] =
             Enum.filter(Scheduler.leases(parts.scheduler), &(&1.request_id == "run:toolu_q"))
  end

  # F-456: the tree follows each run on another host through its restart. Its wrapper, cut by
  # the stop, reads its run's row from the new tree, which adopts the job's end from its host.
  test "a tree restarted while a sent job runs ends that run with the job's exit", ctx do
    sshd = CodingAgentFramework.TestSshd.start(Path.join(ctx.dir, "sshd"))
    # The host's programs on the PATH its entry names, as an embedding app declares it (F-303).
    bin = Path.join(ctx.dir, "box-bin")
    File.mkdir_p!(bin)
    local = CodingAgentFramework.Host.local("x", program!(:kill))

    for name <- CodingAgentFramework.Hosts.needs(local),
        do: File.ln_s!(program!(name), Path.join(bin, Atom.to_string(name)))

    File.ln_s!(Path.join(Path.dirname(program!(:kill)), "uname"), Path.join(bin, "uname"))
    entry = %{host: sshd.host, dir: Path.join(ctx.dir, "box"), env: [{"PATH", bin}]}
    hosts = %{"box" => entry}
    heavy = [%{match: "^: mix test", class: :heavy, host: "box"}]
    resources = %{"seat" => 4, "slot" => 1, {"slot", "box"} => 1}

    parts = %{
      intake_http: %{shutdown_timeout: @subject_intake_shutdown},
      mcp_http: %{shutdown_timeout: @subject_mcp_shutdown}
    }

    fields = Keyword.merge(ctx.fields, hosts: hosts, heavy: heavy, resources: resources)
    {:ok, config} = Config.new(Keyword.put(fields, :parts, parts))

    # A worktree under the home: the place of a run no agent asks for (F-304).
    wt = Path.join([ctx.home, "worktrees", "app", "fix-1"])
    git = [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_NOSYSTEM", "1"}]
    File.mkdir_p!(wt)
    {_, 0} = System.cmd(program!(:git), ["-C", wt, "init", "-q"], env: git)
    File.write!(Path.join(wt, "a.txt"), "one\n")

    start_supervised!({CodingAgentFramework, config})
    gate = Path.join(ctx.dir, "gate")
    {:ok, _} = Shell.run(host(), program!(:mkfifo), [gate], timeout: scaled(5_000))
    err = Path.join(ctx.dir, "follow.err")
    wrapper = Path.join(ctx.home, "bin/caf-run")

    command =
      ~s(: mix test; echo held > '#{gate}.ran'; read -r x < '#{gate}'; echo result > out.txt; exit 3)

    line =
      ~s(cd '#{wt}' && '#{wrapper}' --host box --fetch out.txt heavy toolu_s nobody -- ) <>
        ~s("#{command}" 2> '#{err}')

    run =
      Task.async(fn ->
        Shell.run(host(), program!(:sh), ["-c", line], timeout: scaled(90_000))
      end)

    {:ok, _} = read_when(gate <> ".ran", "held\n", scaled(30_000))
    started = "caf-run: started on box (job run-toolu_s)\n"
    {:ok, _} = read_when(err, started, scaled(10_000))

    :ok = stop_supervised(CodingAgentFramework.child_spec(config).id)
    following = "caf-run: following run-toolu_s on box to its end\n"
    {:ok, _} = read_when(err, started <> following, scaled(10_000))
    start_supervised!({CodingAgentFramework, config})
    write_pipe!(gate, "go\n")

    assert {:ok, %{status: 3, output: ""}} = Task.await(run, scaled(90_000))
    assert File.read!(Path.join(wt, "out.txt")) == "result\n"
    assert File.read!(err) == started <> following <> "caf-run: fetch done\n"
  end

  # The test's held row, once a cue of `intake` names it.
  defp held(intake) do
    assert_receive {:caf_cue, %{topic: "intake:ws:work"}}, scaled(20_000)

    case for(
           %{session_id: "f314"} = r <- CodingAgentFramework.Intake.Table.waiting(intake, "ws"),
           do: r
         ) do
      [] -> held(intake)
      rows -> rows
    end
  end

  # F-413: the app's own sockets, as socket activation passes them, are the listeners'. Each is
  # held open by this test as the app's node would be, so the fd outlives the listener on it.
  test "the listeners serve on the app's sockets, and a restarted one serves on the same fd",
       ctx do
    {intake, port} = loopback_socket()
    {mcp, mcp_port} = loopback_socket()
    {:ok, fd} = :inet.getfd(intake)
    {:ok, mcp_fd} = :inet.getfd(mcp)
    parts = %{intake_http: %{fd: fd}, mcp_http: %{fd: mcp_fd}}
    config = %{ctx.config | ports: %{intake: port, mcp: mcp_port}, parts: parts}
    sup = start_supervised!({CodingAgentFramework, config})

    assert {:ok, "HTTP/1.1 401 " <> _} = no_secret_hook(port)
    assert {:ok, "HTTP/1.1 " <> _} = no_secret_hook(mcp_port)

    # A request sent while the listener is down waits in the socket's backlog, and the listener
    # its supervisor starts again takes the same fd and answers it.
    :ok = Supervisor.terminate_child(sup, :intake_http)
    {:ok, waiting} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])

    :ok =
      :gen_tcp.send(waiting, "POST /hooks/work HTTP/1.1\r\nhost: x\r\ncontent-length: 0\r\n\r\n")

    assert {:ok, _} = Supervisor.restart_child(sup, :intake_http)
    assert {:ok, "HTTP/1.1 401 " <> _} = :gen_tcp.recv(waiting, 0, 5_000)
    assert {:ok, "HTTP/1.1 401 " <> _} = no_secret_hook(port)

    # The listeners close their sockets before this test closes its own, as an app's node
    # never holds a second port on the fd: two ports in one node on one fd take its polling
    # from each other.
    :ok = stop_supervised(CodingAgentFramework.child_spec(config).id)
  end

  # F-413: the framework does not choose an inherited socket's address, so it reads it, and
  # refuses a start whose socket is not 127.0.0.1 on the advertised port, or is no socket.
  test "a listener's fd that is not loopback on its port, or not usable, refuses the start",
       ctx do
    {:ok, any} = :gen_tcp.listen(0, ip: {0, 0, 0, 0}, active: false)
    on_exit(fn -> :gen_tcp.close(any) end)
    {:ok, any_port} = :inet.port(any)
    {:ok, any_fd} = :inet.getfd(any)
    {local, local_port} = loopback_socket()
    {:ok, local_fd} = :inet.getfd(local)

    with_fd = fn ports, parts ->
      %{ctx.config | ports: Map.merge(ctx.config.ports, ports), parts: parts}
    end

    config = with_fd.(%{intake: any_port}, %{intake_http: %{fd: any_fd}})

    assert CodingAgentFramework.start_link(config) ==
             {:refused, {:fd_not_loopback, :intake_http, {{0, 0, 0, 0}, any_port}}}

    # Loopback, but not the port the MCP config points at.
    config = with_fd.(%{}, %{mcp_http: %{fd: local_fd}})

    assert CodingAgentFramework.start_link(config) ==
             {:refused, {:fd_not_loopback, :mcp_http, {{127, 0, 0, 1}, local_port}}}

    config = with_fd.(%{}, %{intake_http: %{fd: 1_000_000}})

    assert CodingAgentFramework.start_link(config) ==
             {:refused, {:fd_unusable, :intake_http, :ebadf}}

    for bad <- [-1, "3", 1.5] do
      fields = Keyword.put(ctx.fields, :parts, %{intake_http: %{fd: bad}})
      assert Config.new(fields) == {:refused, {:bad, :parts, {:intake_http, :fd}}}
    end

    # The refused starts started nothing and left the home free.
    start_supervised!({CodingAgentFramework, ctx.config})
  end

  # F-626: both listeners serve HTTP/1 only. A connection that opens with the HTTP/2 preface
  # ("prior knowledge" on plain TCP) is closed with no answer, so no HPACK decoder reads it.
  test "the listeners close an HTTP/2 preface unanswered and still serve HTTP/1.1", ctx do
    start_supervised!({CodingAgentFramework, ctx.config})
    %{intake: intake, mcp: mcp} = ctx.config.ports

    for {name, port, status} <- [{"intake", intake, "401"}, {"mcp", mcp, "404"}] do
      {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])
      :ok = :gen_tcp.send(socket, "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n")
      # With HTTP/2 on, Bandit answers the preface with its SETTINGS frame here.
      assert :gen_tcp.recv(socket, 0, 5_000) == {:error, :closed}
      api_example(name, "HTTP/2 preface", "closed, no bytes")

      assert {:ok, "HTTP/1.1 " <> ^status <> " " <> _} = no_secret_hook(port)
      api_example(name, "POST /hooks/work HTTP/1.1", "HTTP/1.1 #{status}")
    end
  end

  # One exchange as a line the proof's reader finds in the run's log.
  defp api_example(listener, request, answer) do
    exchange = %{
      "name" => "#{listener}: #{request}",
      "request" => "#{request} to the #{listener} listener",
      "response" => %{"body" => answer},
      "at" => "apps/caf_surface/test/surface_test.exs"
    }

    IO.puts("api_example: " <> JSON.encode!(exchange))
  end

  # A listening socket on 127.0.0.1 that this test holds open, and its port.
  defp loopback_socket do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1}, active: false)
    on_exit(fn -> :gen_tcp.close(socket) end)
    {:ok, port} = :inet.port(socket)
    {socket, port}
  end

  # A hook posted with no secret: the intake's plug answers it 401.
  defp no_secret_hook(port) do
    {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])

    :ok =
      :gen_tcp.send(socket, "POST /hooks/work HTTP/1.1\r\nhost: x\r\ncontent-length: 0\r\n\r\n")

    :gen_tcp.recv(socket, 0, 5_000)
  end

  # The secret the account's hooks post with, as the start wrote them.
  defp hook_secret(home) do
    {:ok, accounts} = Accounts.new(home, ["work"])
    {:ok, dir} = Accounts.config_dir(accounts, "work")
    settings = JSON.decode!(File.read!(Path.join([dir, "framework", "delegate.settings.json"])))
    [%{"hooks" => [hook]}] = settings["hooks"]["Stop"]
    hook["headers"]["x-caf-secret"]
  end
end
