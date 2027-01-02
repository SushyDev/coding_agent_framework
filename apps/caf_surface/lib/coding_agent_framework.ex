defmodule CodingAgentFramework do
  @moduledoc """
  Runs and supervises Claude Code agents across Claude accounts and machines: the app's
  surface ("The app's surface" in `docs/design.md`, B3's start, F-169). One config in, checked
  whole (`CodingAgentFramework.Config.new/1`, each refusal naming its key, the app's extensions
  and tool callbacks among them), and one supervisor that starts every built part on the
  workstation in order and wires each part's cues and callbacks. The other apps are libraries
  that start nothing; this supervisor is where they are started, and the embedding app wires
  nothing else.

      {:ok, config} = CodingAgentFramework.Config.new(home: "/srv/caf", instance: "a", ...)
      children = [{CodingAgentFramework, config}]
      Supervisor.start_link(children, strategy: :one_for_one)

  or `CodingAgentFramework.start_link(config)`, and then `parts(sup).mcp` for the operator's
  calls. The protocols the parts follow are written and checked first, as TLA+ specs in
  `model/tla/` (`bin/check-model`). Two instances, each with its own home, ports and instance
  name, run in one app: nothing in it is named globally.

  **Order.** The tree is `:rest_for_one`. Its first child is the home's holder
  (`CodingAgentFramework.Home.Lock`), so it stops last, and the tree ends when it does. The
  host's `Shell.Reaper` comes next, so every process that runs commands with it starts after it
  and is restarted with it (the reaper's death ends every group it held). Each part starts after the parts it is given. The
  two HTTP endpoints start after the part they serve, on 127.0.0.1. `Intake.Drain` starts right
  after the hooks' listener, so a stop ends it first: it answers each held hook with a pass and
  settles its row `passed` before the listener goes (F-335). `Scheduler.Drain` starts right
  after the `Scheduler`, which starts after that listener, so a stop ends it before both: it
  refuses each queued lease request `stopping`, and a heavy command's wrapper queued on the
  listener reads `refused stopping -` before the listener goes (F-340). `Runs.Follow` starts
  right after `Jobs`, and `Runs.Drain` right after it, so a stop ends both before `Jobs` and the
  listener. The drain ends each run on another host's stream `follow`, the job left running as
  a restart leaves it (F-354), and the wrapper reads its run's row from the next tree, whose
  follow ends the row from the job's status file on its host (F-456). A stop so ends, in order,
  `stuck_links`, `links`, `reconnects`, `feed_agents`, `runs_weights`, `node_build`, `handover`, `pane_watch`, `ends`, `mcp_http`, `mcp`,
  `follows`, `services`, `runs_results`, `runs_drain`, `runs_follow`, `jobs`, …, `scheduler_drain`,
  `scheduler`, …,
  `intake_drain`, `intake_http`.

  **Cues.** It routes no cue itself. One `CodingAgentFramework.Cues` starts after the reaper,
  with each reading part's own declaration (`reads/0`) and the topics each writing part
  declares (`writes/0`), and every part's `notify:` goes to it (`Cues.notify/3`, with the
  config's `undeclared_cues`).
  Each part is named to `Cues` as it starts, so a part a restart replaced gets the cues from
  then on, and one not started yet misses nothing: every part reads its whole table when it
  starts. `Stream`, `Jobs` and `Services` read on the config's `interval` as the other readers
  do; no ticker sends a made-up topic. The app's own processes get the cues too, by
  `subscribe/2`: the instance is found by its name in its own `Registry`, never a global name.

  **The operator.** The app's own acts on agents, from a view say, go through
  `CodingAgentFramework.Operator` with `parts(sup).mcp`, under the config's `operator` name,
  which every part's `Grants` knows: the same checks, claims and call log as an agent's tools.

  **The inbox** (F-179, `CodingAgentFramework.Prompts`). Everything that waits on a person is a
  prompt: a held permission request, a startup dialog, an agent's ask, a `Stop` held at Claude
  Code's cap. The app reads them with `prompts/2`, re-reads on the `prompts` cue, and answers
  each once with `answer/4`, which hands the choice to the part that owns it. An ask a person
  dismisses is withdrawn by `answer/4` with `{:withdraw, reason}`: the agent reads the reason in
  the answer's place, and the first of the two settles the ask (F-172). A delegate's parent is
  told once that its delegate waits.

  **Refusals** (F-381, `CodingAgentFramework.Refusals`). A tool call Claude Code's permission
  check refused (a `deny` rule, a mode that refuses, the auto mode's classifier) waits on no
  one, so it is no prompt: it is a row the app reads with `refusals/2` and re-reads on the
  `refusals:<host>` cue. The framework's own deny (a `PreToolUse` callback's, a permission
  answered deny) is never one.

  **The tree.** It opens no part's table: the tree `Grants` reads, an agent's worktree, the
  agent a hook names and whether an agent has ended are `Sessions.Agents`' functions over the
  agent rows. `Mains` declares the main sessions the config names, holds each project's
  checkout and its pull, and starts a main session (`start_main`): the app calls
  `Mains.landed/2` when something landed in a project's trunk.

  **Once per start.** `start_link/1` makes `Acts`' `start_id`, reads the hooks' secret from the
  config's `secret_file` (`Intake.secret/1`, `<home>/intake.secret` by default, made at the
  first start), and writes each account's files with that secret, before any part starts. A
  session held across a restart keeps its hooks: its settings name the same secret. After the
  secret was replaced, the config's `previous_secret` keeps the old one accepted until its end
  (`Intake.secrets/3`, F-878); `replace_secret/1` gives the steps.

  **The config's keys** (F-188). The tree reads nothing but the config: each part's own
  options in its `parts` go over the tree's wiring (`Config.options/3`), the holder's too; a
  startup dialog is answered by its `dialogs` (`Config.dialog/3`); the extensions are made
  from their modules when `MCP` starts (`Config.extensions/2`), and one that refuses then
  fails the start with its refusal; and the tree's restart budget is its `restarts`.

  **The platform tools** (F-705). `MCP` gets `unit_git:`, `deps_bump:`, `own:` and `test_dbs:`
  from the tree. `own:` is always wired, over the agents' holder and `Jobs`: `Own.new/2` never
  refuses, and a host with no systemd user scope refuses each pid `unsupported` at the call.
  `test_dbs:` is `{TestDbs.Projects, t}` when a project's config declares `test_dbs`, each
  project's server on the workstation; with none, `test_db_reset` is not listed. Every agent of
  such a project launches with `CAF_DB_PREFIX`, its own prefix (`Sessions`' `launch_env:`).

  Nothing it starts acts outside the framework home but its own tmux server (whose socket is in
  the home) and its two ports.
  """

  use Supervisor

  alias CodingAgentFramework.{AbsentMains, AccountCheck, Accounts, Acts, AgentModel, AppWidgets}
  alias CodingAgentFramework.ClaudeCLI
  alias CodingAgentFramework.Copies
  alias CodingAgentFramework.{Delegates, Feeds, Grants, Handover}
  alias CodingAgentFramework.Deploy
  alias CodingAgentFramework.Deploy.Builder

  alias CodingAgentFramework.{
    Holder,
    HooksSilent,
    Home,
    Host,
    HostGit,
    HostSeats,
    HostStarts,
    Hosts,
    Inlet,
    Interventions,
    Limits
  }

  alias CodingAgentFramework.{
    Backgrounds,
    HostActs,
    HostLinks,
    Link,
    LoginEvents,
    Logins,
    PaneWatch,
    Waits
  }

  alias CodingAgentFramework.{Records, RepoActs, StuckLinks}

  alias CodingAgentFramework.{
    Cues,
    DepsBump,
    HostAgentsSource,
    HostInterrupts,
    HostReads,
    HostRules,
    Intake,
    Jobs,
    Mailbox,
    Mains,
    MCP,
    Merge,
    Mover,
    NodeRules,
    Programs,
    Prompts,
    Recoveries,
    Refusals,
    Registry,
    Services,
    Settings,
    Watch
  }

  alias CodingAgentFramework.{Runs, Scheduler, Sessions, Shell, Store, Stream, StuckBackgrounds}
  alias CodingAgentFramework.Store.Places
  alias CodingAgentFramework.{Tmux, TmuxSampler, UnitGit}
  alias CodingAgentFramework.{Own, TestDbs, Tracker}
  alias CodingAgentFramework.Sessions.Compaction
  alias CodingAgentFramework.{ToolHome, ToolHooks, Transcripts, TurnCosts, Usable, Usage}
  alias CodingAgentFramework.{Config, Endpoint, Ends, Reconnects}

  require Logger

  @local {127, 0, 0, 1}
  # The two HTTP listeners, their default bound to end open connections at a stop, and how far
  # the child's own bound sits above it (F-314).
  @listeners [:intake_http, :mcp_http]
  @listener_timeout 5_000
  @listener_margin 1_000
  # How long a stop's drain waits for the plug's writes of its passes, by default (F-335); the
  # child's own bound sits `@listener_margin` above it.
  @drain_timeout 2_000
  # How often a following service is woken by the poll, by default (F-710): one git fetch each.
  @follow_poll 120_000

  # F-888: how long the app has to write a cut run's results, and how its job's log is copied for it.
  @results 300_000
  @log_piece 1_048_576
  @log_read 60_000
  @names "Elixir.CodingAgentFramework.Instance."
  # F-891: said once at a node's start, for the person who reads its log.
  @not_proven "caf: this host has no scope for each agent (`scope: :none`), so the agent that a heavy " <>
                "command names is not proven. Agents of more than one project need a host with scopes."

  @doc """
  The tree as one child of the app's own supervisor, by the instance's name, so two instances
  are two children. A start that `start_link/1` refuses or cannot settle fails the app's start
  with `{:refused, reason}` or `{:unknown, reason}` as its error.

      iex> {:ok, c} = CodingAgentFramework.Config.new(home: "/srv/caf", instance: "a",
      ...>   programs: %{}, accounts: [], ports: %{intake: 1, mcp: 2}, claude: "/bin/claude",
      ...>   env: %{path: "/bin"}, user: "me")
      iex> %{id: id, type: :supervisor} = CodingAgentFramework.child_spec(c)
      iex> id
      {CodingAgentFramework, "a"}
  """
  @spec child_spec(Config.t()) :: Supervisor.child_spec()
  def child_spec(%Config{} = c) do
    %{id: {__MODULE__, c.instance}, start: {__MODULE__, :start_child, [c]}, type: :supervisor}
  end

  @doc false
  # A supervisor takes `{:ok, pid}` or `{:error, reason}`; the explicit outcomes become the
  # error, unchanged.
  def start_child(c) do
    case start_link(c) do
      {:ok, pid} -> {:ok, pid}
      {:error, _} = error -> error
      other -> {:error, other}
    end
  end

  @doc """
  Starts the tree from a config `Config.new/1` checked. Answers `{:ok, pid}`, `{:refused,
  reason}` when the config's programs, accounts or home cannot be used, another tree holds its
  home (`{:home_held, holder}`), or an instance of its name already runs in this app
  (`{:instance_running, name}`), or `{:unknown,
  reason}` when a write under the home fails.

  **A restart at once.** An instance of the same name that is still exiting (a tree its
  parent just killed, whose named `Registry` still ends) is waited for: the start monitors
  that `Registry` and goes on at its `:DOWN`, up to the config's `restart_wait` (5 s by
  default), so the parent's restart is not refused and its restart budget is not spent on it.
  Past the bound the start is refused `{:instance_running, name}`, as it is for an instance
  that runs on; so a second start of a running name answers only after `restart_wait`.

  **No agents.** With the config's `agents: false` the tree starts only the parts a lease
  needs, `Config.agentless/0`'s: no tmux server, no account's settings, no hooks' secret, no
  endpoint and no tool home (so no `gh` or `ssh-keygen` is needed, F-201). `parts/1` then
  names only those.

  **A home keeps its kind** (F-214, `CodingAgentFramework.Home`). The first start on a home
  records whether its tree runs agents, in the home's own database and before any part starts;
  every later start reads it, and a tree of the other kind is refused `{:refused, {:home_kind,
  recorded}}` (`:agents` or `:agentless`), having written nothing. A home that ran before the
  mark and holds agent or delegate rows is marked `:agents`. `home_kind/1` reads the kind
  without starting a tree.

  **A home belongs to one tree at a time** (F-215, `CodingAgentFramework.Home.Lock`). The start
  takes the home first, before the mark is read or anything is opened under the home, and the
  tree holds it until it stops. A start on a home another tree holds, in this VM or another, is
  refused `{:refused, {:home_held, holder}}` at once, `holder` the holder's record (its
  instance, OS pid, node and `taken_at`) or `:unknown`, having started and written nothing. A
  start that took the home and is then refused gives it back. A start of the same name waits
  for that instance's old holder and its keeper to end, as for its `Registry`, within
  `restart_wait`. A tree that ended in a VM that lives on, whatever of it was killed, has given
  its home back by the time its end is announced, so another start made then takes the home
  (F-423).

  **A tree runs as its declared user** (F-467, `CodingAgentFramework.Home.Owner`). Before the
  home is taken, the start reads the user it runs as, with the config's `programs`' `id`, and
  the owner of the home. Unless both are the config's `user` (a home not made yet has no owner,
  and is made as that user), the start is refused `{:refused, {:not_caf_user, %{running_as:
  name, expected: user, home_owner: owner}}}`, having made and written nothing. There is no
  fallback to the user that started the VM, so a config with no `user` is refused the same way.
  A home that is a symbolic link, or a missing one under a parent others can write, is refused
  too. Once the lock has made the home, the start checks its owner again and gives the home
  back on a refusal.

  A node with `scope: :none` that is started in its host's service is refused `{:bad, :scope,
  {:in_service, unit}}` (`CodingAgentFramework.Deploy.Service`), since its agents would end with it.
  """
  @spec start_link(Config.t()) :: Supervisor.on_start() | {:refused, term} | {:unknown, term}
  def start_link(%Config{} = c) do
    with :ok <- unique(c),
         # Its agents would end with the node's service (F-891).
         :ok <- if(c.role == :node, do: Deploy.Service.agents_leave(c.scope), else: :ok),
         # Before the home is made or written, so a start as another user leaves nothing (F-467).
         {:ok, who} <- Home.Owner.check(c),
         # Before anything is opened or written under the home (F-215).
         {:ok, lock} <- Home.Lock.take(c) do
      case start_made(c, lock, who) do
        {:ok, sup} ->
          if c.role == :node and c.scope == :none, do: Logger.warning(@not_proven)
          {:ok, sup}

        other ->
          Home.Lock.release(lock)
          other
      end
    end
  end

  # The lock made the home if it was missing: its owner is checked again before the tree writes,
  # for the user the first check read (F-1002: one `id` run per start).
  defp start_made(c, lock, who) do
    with :ok <- Home.Owner.check_made(c, who), do: start_tree(c, lock)
  end

  # The store and the hooks' listener are open, and the keeper that started this node waits to read so.
  defp opened(c) do
    case Deploy.Folder.opened(c.home) do
      {:refused, {:open, why}} -> Logger.error("caf: the keeper is not told: #{inspect(why)}")
      _told_or_no_keeper -> :ok
    end
  end

  # The instance answered this node's hello, so its release is good. A node that no keeper started has none.
  defp heard(c) do
    case Deploy.Folder.heard(c.home, c.commit) do
      {:refused, {file, why}} when file in [:good, :failed] ->
        Logger.error("caf: the release is not marked good: #{file}: #{inspect(why)}")

      _marked_or_no_release ->
        :ok
    end
  end

  # A node (F-891) opens the hooks' listener alone, and keeps all it stores in its one file. Of the folders of
  # an instance's parts it makes one, for the name of its agents' test databases.
  defp start_tree(%Config{role: :node} = c, lock) do
    db = Config.path(c, Places.node_db())

    # Before anything is written under the home, as below.
    with :ok <- listener_fds(c),
         :ok <- Home.mark(c),
         {:ok, programs} <- programs(c),
         {:ok, c} <- tools(c, programs),
         {:ok, tmux} <- server(c),
         :ok <- mkdirs(c, ["d", Places.part(:jobs)]),
         {:ok, accounts} <- Accounts.new(c.home, c.accounts),
         {:ok, holder} <- holder(c, programs),
         {:ok, secrets} <- Intake.secrets(c.secret_file, nil),
         {:ok, declared} <- declare(c),
         secret = Intake.Secrets.current(secrets),
         :ok <- prepare(c, accounts, programs, secret, declared),
         {:ok, agents} <- Sessions.Agents.open(db, c.workstation),
         # No waiter: a node's agents are delegates, and only an interactive session has one.
         {:ok, _} <- Sessions.rebuild_settings(agents, accounts, programs, nil),
         {:ok, _} <- Sessions.remove_settings(agents, accounts),
         {:ok, runs} <- Runs.new(c.home, programs, c.heavy),
         wrapper = [nice: Config.nices(c), tell: true],
         :ok <- Runs.prepare(runs, programs, c.ports.intake, secret, wrapper),
         {:ok, test_dbs} <- test_dbs(c, programs, agents) do
      w = %{c: c, programs: programs, accounts: accounts, start_id: token(), lock: lock, db: db}
      w = Map.merge(w, %{tmux: tmux, holder: holder, agents: agents, runs: runs})
      w = Map.put(w, :test_dbs, test_dbs)
      check = Intake.Secrets.checker(secrets)

      with {:ok, sup} <- Supervisor.start_link(__MODULE__, Map.put(w, :secret_check, check)) do
        opened(c)
        {:ok, sup}
      end
    end
  end

  defp start_tree(c, lock) do
    with :ok <- listener_fds(c),
         :ok <- mkdirs(c, ["d", Places.part(:jobs), "parts/copies", "ws"]),
         # Before anything else is written under the home, a refused kind included.
         :ok <- Home.mark(c),
         {:ok, programs} <- programs(c),
         {:ok, c} <- tools(c, programs),
         {:ok, jobs_work} <- Jobs.Work.open(Config.path(c, Places.part(:jobs))),
         {:ok, beats} <- pool_beats(c),
         {:ok, w} <- agents_wiring(c, programs) do
      w = Map.merge(w, %{c: c, programs: programs, jobs_work: jobs_work, start_id: token()})
      w = Map.put(w, :beats, beats)
      w = Map.merge(w, %{db: Config.path(c, Places.caf_db()), lock: lock})
      Supervisor.start_link(__MODULE__, w)
    end
  end

  # What only the parts that run or read an agent take; a tree with `agents: false` makes none
  # of it, so it writes no account's settings and opens no agent's table (F-195).
  defp agents_wiring(%Config{agents: false}, _programs), do: {:ok, %{}}

  defp agents_wiring(c, programs) do
    db = Config.path(c, Places.caf_db())

    with {:ok, tmux} <- server(c),
         {:ok, accounts} <- Accounts.new(c.home, c.accounts),
         {:ok, holder} <- holder(c, programs),
         {:ok, agents} <- Sessions.Agents.open(db, c.workstation),
         # `PaneWatch`'s own, read by each pane read, four a second for each agent watched.
         {:ok, pane_agents} <- Sessions.Agents.open(db, c.workstation),
         {:ok, work} <- Delegates.Work.open(db, db, c.workstation),
         # Mailbox's own, read in its process: a finished delegate's seat (F-301).
         {:ok, seats} <- Delegates.Work.open(db, db, c.workstation),
         {:ok, logins} <- Logins.Table.open(db),
         :ok <- Logins.Hosts.keep(logins, HostLinks.hosts(c.hosts)),
         # Its tables, before a host's link writes to them.
         {:ok, host_agents} <- Sessions.Hosts.open(db),
         {:ok, _} <- MCP.HostCalls.open(db),
         {:ok, host_runs} <- Runs.HostRuns.open(db),
         {:ok, _} <- Prompts.Hosts.open(db),
         {:ok, host_seats} <- host_seats(c, db),
         {:ok, allowance} <- Usage.Allowance.open(db),
         {:ok, mains_allowance} <- Usage.Allowance.open(db),
         {:ok, mains_work} <- Mains.Work.open(db, db, c.workstation),
         {:ok, secrets} <- Intake.secrets(c.secret_file, c.previous_secret),
         secret = Intake.Secrets.current(secrets),
         {:ok, declared} <- declare(c),
         :ok <- prepare(c, accounts, programs, secret, declared),
         # F-447: every live agent's own file, rebuilt as its launch would build it now.
         waiter = %{port: c.ports.intake, secret_file: c.secret_file},
         {:ok, _} <- Sessions.rebuild_settings(agents, accounts, programs, waiter),
         {:ok, _} <- Sessions.remove_settings(agents, accounts),
         {:ok, runs} <- Runs.new(c.home, programs, c.heavy),
         wrapper = [nice: Config.nices(c), weight: weight(c), scopes: Holder.unit(holder, "")],
         :ok <- Runs.prepare(runs, programs, c.ports.intake, secret, wrapper),
         {:ok, test_dbs} <- test_dbs(c, programs, agents) do
      say_weight(c)
      # The supervisor keeps `w`, so it holds the check, never a secret (F-878).
      check = Intake.Secrets.checker(secrets)
      w = %{tmux: tmux, accounts: accounts, holder: holder, agents: agents, secret_check: check}
      w = Map.merge(w, %{work: work, seats: seats, allowance: allowance, test_dbs: test_dbs})
      w = Map.merge(w, %{mains_allowance: mains_allowance, pane_agents: pane_agents})
      w = Map.merge(w, %{previous: previous(c, secrets, agents), host_agents: host_agents})
      w = Map.put(w, :host_seats, host_seats)
      {:ok, Map.merge(w, %{mains_work: mains_work, runs: runs, host_runs: host_runs})}
    end
  end

  # Where the starts on other hosts are read, or nil: no host has a node and none ever had an agent, so the
  # tree is read as before F-891. A host that left the config keeps its agents' edges.
  defp host_seats(c, db) do
    with [] <- HostLinks.hosts(c.hosts),
         {:ok, false} <- Store.snapshot(db, fn _db, tables -> "host_seats" in tables end) do
      {:ok, nil}
    else
      {:refused, _} = refused -> refused
      # With the table of what was told of each start, which the tools read too.
      _hosts_or_table -> Delegates.HostReports.open(db)
    end
  end

  # The agents among `of` that ended for good, here or on a host. One with no row, stopped or moving has not. A read
  # that fails raises, which `Waits` takes as no answer, so no wait is canceled by it.
  defp ended_names(%{host_seats: db, c: c}, of) when db != nil,
    do: HostSeats.ended_names(db, c.workstation, of)

  defp ended_names(w, of), do: Sessions.Agents.ended_names(w.agents, of)

  # What `Grants` reads at each check. A node's tree is its own agents.
  defp edges(%{host_seats: db, c: c}) when db != nil, do: HostSeats.edges(db, c.workstation)
  defp edges(w), do: Sessions.Agents.read_edges(w.agents)

  # What `Intake` and the hooks' plug keep while a previous secret is declared (F-878), or nil.
  defp previous(%Config{previous_secret: nil}, _secrets, _agents), do: nil

  defp previous(c, secrets, agents) do
    live = fn -> for a <- Sessions.Agents.not_free(agents), do: {a.account, a.session_id} end

    %{
      until: c.previous_secret.until,
      replaced: Intake.Secrets.replaced(secrets),
      live: live,
      refused: Intake.RefusedPosts.new(c.accounts)
    }
  end

  @doc """
  Replaces the hooks' secret of the home `config` names with a new one, while no tree runs on
  it (F-878, `model/tla/HookSecret.tla`). It is step 4 of these, which keep every running
  session's hooks accepted:

  1. **Keep the old secret.** `Intake.keep_previous(config.secret_file, file)` gives it a second
     name, `file`. The tree runs on. Interrupts nothing.
  2. **Declare it.** Set `previous_secret: %{file: file, until: time}` in the app's config.
     `until` is a UTC time that leaves room to restart every session. Interrupts nothing.
  3. **Stop the tree.** Sessions run on, but nothing answers their hooks until step 5: the
     stop passes held requests, and a hook posted meanwhile fails, which Claude Code lets
     pass. No tool call is judged and no message is delivered.
  4. **Call `replace_secret(config)`** with the config of step 2. It answers after the new file
     and its directory are synced. The tree is still down.
  5. **Start the tree** with that config. It writes the new secret into every settings file,
     then accepts both. This ends what step 3 interrupted.
  6. **Ask `previous_secret/1`**, and restart each session it shows as `:previous` or
     `:unknown`, before `until`. A restart interrupts that one session: it ends and resumes.
  7. **After `until`**, the old secret is refused, with no restart. A session not restarted by
     then loses its hooks until it is: `previous_secret/1` counts its refused posts. Take
     `previous_secret` out of the config, then remove `file`. The next start reads it.
     Interrupts nothing.

  Every step can be asked again after a crash, and a start between any two of them serves every
  session. A crash of step 4 leaves the old secret or the new one, never none. Asked again after
  it was done, it answers `{:refused, {:secrets_differ, file}}` and changes nothing: go on with
  step 5.

  It takes the home's lock, as a start does. So with a tree on the home it is refused as a
  second start is: `{:refused, {:home_held, holder}}` or `{:refused, {:instance_running, name}}`.
  `{:refused, :no_previous_secret}` when the config declares none; `{:refused, {:no_home,
  home}}`; `Home.Owner.check/1`'s, for another user than the home's; and
  `Intake.replace_secret/3`'s. No answer names a secret.

      {:ok, :kept} = CodingAgentFramework.Intake.keep_previous(config.secret_file, file)
      # the config now declares `file` and the end, and the tree is stopped
      {:ok, :replaced} = CodingAgentFramework.replace_secret(config)
  """
  @spec replace_secret(Config.t()) :: {:ok, :replaced} | {:refused, term} | {:unknown, term}
  def replace_secret(%Config{previous_secret: nil}), do: {:refused, :no_previous_secret}

  def replace_secret(%Config{} = c) do
    # The lock makes a home that is missing, so a wrong path is refused before it.
    with true <- File.dir?(c.home) || {:refused, {:no_home, c.home}},
         {:ok, _who} <- Home.Owner.check(c),
         {:ok, lock} <- Home.Lock.take(c) do
      try do
        Intake.replace_secret(c.secret_file, c.previous_secret)
      after
        Home.Lock.release(lock)
      end
    end
  end

  @doc """
  Who still posts with the hooks' secret that was replaced, in the running instance named
  `instance` (F-878): step 6 of `replace_secret/1`. Answers `{:ok, map}` with:

    * `until`: when the previous secret ends, as the config declares it;
    * `replaced`: `false` when both files held one secret at the start, so `replace_secret/1`
      is still to do and `sessions` says nothing yet; `:unknown` when the tree started after
      `until`, since it did not read the previous one;
    * `sessions`: each agent that may have a process, oldest first, `%{agent, session_id,
      secret, previous_at, started_at}`. `previous_at` is its last post with the previous
      secret, or nil. The times are UTC;
    * `refused`: by each account the config declares, `%{count, last_at}`: the hooks' posts
      refused for their secret since the start, and the time of the last one. After `until` a
      count that grows is a session that still holds the previous secret.

  A session's `secret` is what it posted since the tree started:

    * `:current`: its last `http` hook held the current secret. It is done;
    * `:previous`: its last post held the previous one. Restart it before `until`;
    * `:unknown`: it posted no `http` hook. Restart it, or let it run a turn and ask again. Its
      command hooks do not count: they read the secret's file, whatever the session holds.

  A session can go from `:current` back to `:previous`. A resume keeps the session's id, so a
  process it replaced that still runs, or whose post is read late, posts the previous one under
  the same id. Its next `http` hook makes it `:current` again, once that process is gone.

  It is kept in memory, only while a previous secret is declared, and starts again with the
  tree, so ask before the config drops the field. `{:refused, :no_previous_secret}` with none
  declared, `{:refused, :no_instance}`, the store's `{:refused, {:sqlite, reason}}`, or
  `{:unknown, reason}`.

      {:ok, %{until: ~U[2027-01-07 12:00:00Z], replaced: true,
              sessions: [%{agent: "app-main", secret: :previous, previous_at: at} | _],
              refused: %{"work" => %{count: 0, last_at: nil}}}} =
        CodingAgentFramework.previous_secret("a")
  """
  @spec previous_secret(String.t()) :: {:ok, map} | {:refused, term} | {:unknown, term}
  def previous_secret(instance) do
    with {:ok, c} <- config(instance),
         true <- c.previous_secret != nil || {:refused, :no_previous_secret},
         {:ok, intake} <- tree_part(instance, :intake),
         {:ok, seen} <- Intake.secret_posts(intake),
         {:ok, rows} <-
           Sessions.Agents.read_only_not_free(Config.path(c, "caf.db"), c.workstation) do
      sessions =
        for a <- rows do
          post = seen.posts[{a.account, a.session_id}] || %{secret: :unknown, previous_at: nil}

          %{
            agent: a.name,
            session_id: a.session_id,
            secret: post.secret,
            previous_at: utc(post.previous_at),
            started_at: utc(a.started_at)
          }
        end

      refused = Map.new(seen.refused, fn {a, r} -> {a, %{r | last_at: utc(r.last_at)}} end)
      {:ok, %{until: seen.until, replaced: seen.replaced, sessions: sessions, refused: refused}}
    end
  end

  defp utc(nil), do: nil
  defp utc(ms), do: DateTime.from_unix!(ms, :millisecond)

  @doc """
  The framework's own tmux server: a socket in the home, which admits the config's
  `operator_user` when it names one.
  """
  @spec server(Config.t()) :: {:ok, Tmux.t()} | {:refused, term}
  def server(%Config{} = c) do
    with {:ok, programs} <- programs(c),
         do:
           Tmux.CLI.new(programs, {:socket, Config.path(c, "tmux.sock")},
             operator: c.operator_user
           )
  end

  # The session's process groups, as `StuckBackgrounds` reads them; with no holder to read by,
  # none, so the drain names a background command by the stop's idle read alone.
  defp drain_groups(w) do
    case Holder.Process.new(w.programs, w.holder) do
      {:ok, procs} -> &StuckBackgrounds.Groups.read(procs, &1)
      _refused -> nil
    end
  end

  defp commands(instance, agent, timeout \\ 5_000),
    do: Backgrounds.running(named(instance, :backgrounds), agent, timeout: timeout)

  # The parts that `Runs.Open` reads, for the notices of a command and of a stalled delegate.
  defp open_runs(c, pid) do
    commands = &commands(c.instance, &1, &2)
    waits = &Waits.due(named(c.instance, :waits), &1, timeout: &2)
    parts = %{scheduler: pid.(:scheduler), follow: pid.(:runs_follow), commands: commands}
    Map.merge(parts, %{waits: waits, calls: &MCP.later_calls(pid.(:mcp), &1, timeout: &2)})
  end

  # Both start after the `Mover`, so each call reads its name.
  defp mover_cuts(instance) do
    {backgrounds, waits} = {named(instance, :backgrounds), named(instance, :waits)}

    %{
      waiting: &Backgrounds.waiting(backgrounds, &1, &2, timeout: &3),
      hold: &Waits.ask(waits, &1, &2, timeout: 10_000),
      open: &Waits.list(waits, &1, timeout: 1_000),
      drop: &Waits.cancel(waits, &1, {:holder, &2}, timeout: 5_000),
      cut: &Backgrounds.cut(backgrounds, &1, &2, &3, &4)
    }
  end

  defp named(instance, part), do: {:via, Elixir.Registry, {names(instance), part}}

  @doc """
  The holder of processes the tree makes from `config` (`Holder.Process` over `<home>/d`): what
  reads an agent's process by its record (pid and start time), for a reader outside the tree,
  such as the example console's `groups/2` (F-189's new-6).
  """
  @spec processes(Config.t()) :: {:ok, Holder.Process.t()} | {:refused, term}
  def processes(%Config{} = c) do
    with {:ok, programs} <- programs(c),
         {:ok, holder} <-
           Holder.new(programs, Config.path(c, "d"), Config.options(c, :holder, [])),
         do: Holder.Process.new(programs, holder)
  end

  @doc """
  The agent rows and the delegate rows of the instance `config` names, on its workstation, read
  now (F-195), as `processes/1` is the holder's reader: one call that opens the instance's
  store read-only by its config, reads, and closes it, so an app never names the framework's
  file and never takes a writer's lock. Whether the tree runs does not matter. `agents` are
  `Sessions`' rows (`Sessions.Agents` says what a status means), `delegates` each start of a
  delegate (`Delegates.Table`), each oldest first; both are empty before the tree made its
  tables, or for a tree with `agents: false`. Answers `{:ok, %{agents: rows, delegates:
  rows}}`, or `{:refused, {:sqlite, reason}}` when the store cannot be opened (no tree ever
  started on the home, say). No rows says nothing of the home's kind: `home_kind/1` does.

  It also takes the instance's name, as `subscribe/2` does (F-201): the config the running
  tree of that name started with is read from its `Registry`, and the rows as above; so a tool
  hook, whose `opts` hold no config, reads them by the name. `{:refused, :no_instance}` when no
  tree of that name runs.

      {:ok, %{agents: [%{name: "app-main", kind: "main", status: "running"} | _],
              delegates: delegates}} = CodingAgentFramework.agent_rows(config)
      {:ok, %{agents: _, delegates: _}} = CodingAgentFramework.agent_rows("a")
  """
  @spec agent_rows(Config.t() | String.t()) ::
          {:ok, %{agents: [map], delegates: [map]}} | {:refused, term}
  def agent_rows(instance) when is_binary(instance) do
    with {:ok, c} <- config(instance), do: agent_rows(c)
  end

  def agent_rows(%Config{} = c) do
    path = Config.path(c, Places.caf_db())

    with {:ok, agents} <- Sessions.Agents.read_only(path, c.workstation),
         {:ok, delegates} <- Delegates.Table.read_only(path, c.workstation),
         do: {:ok, %{agents: agents, delegates: delegates}}
  end

  # The config the running tree of that name started with, kept in its `Registry`.
  defp config(instance) do
    with {:ok, name} <- registry(instance) do
      case Elixir.Registry.meta(name, :config) do
        {:ok, %Config{} = c} -> {:ok, c}
        :error -> {:refused, :no_instance}
      end
    end
  rescue
    # The registry ended between the two looks.
    ArgumentError -> {:refused, :no_instance}
  end

  @doc """
  Posts an app widget into agent `agent`'s conversation in the running instance named
  `instance` (F-479), for an event its transcript does not hold: a run ending, a proof
  attached, a landing. `widget` is `%{at, kind, data, ref}` (`AppWidgets.post/3` gives each
  field's shape); `ref` is optional, and a post again with the same `ref` is the same widget.

  The widget shows in `conversation/3`, among the agent's entries by its `at`. Nothing is
  delivered to the agent and nothing is written into its transcript, so it costs no tokens.
  It is kept as long as the agent's row.

  Answers `{:ok, :posted}`, `{:ok, :already}`, `{:refused, {:bad, field}}`,
  `{:refused, :unknown_agent}` for a name with no agent row, `{:refused, :no_instance}`, or the
  store's own refusal or unknown.

      {:ok, :posted} =
        CodingAgentFramework.post_widget("a", "app-unit",
          %{at: System.os_time(:millisecond), kind: "show.run_ended", data: %{run: 7}, ref: "run-7"})
  """
  @spec post_widget(String.t(), String.t(), map) ::
          {:ok, :posted | :already} | {:refused, term} | {:unknown, term}
  def post_widget(instance, agent, widget) when is_binary(agent) do
    with {:ok, c} <- config(instance),
         {:ok, _row, _queued, _none} <- conversation_rows(c, agent, false),
         do: AppWidgets.post(Config.path(c, Places.caf_db()), agent, widget)
  end

  def post_widget(_instance, _agent, _widget), do: {:refused, {:bad, :agent}}

  @doc """
  Agent `agent`'s conversation in the running instance named `instance` (F-260): its prompts,
  its replies, its tool calls with their input and result, and the messages still queued for
  it, as structured entries, so an app parses no transcript of its own.

  The read runs where the transcript is: by the host's `Transcripts` (`Transcripts.conversation/3`,
  whose doc gives each entry's fields), which reads the file through that host's shell, so only
  the bytes read cross. The agent's row names its host, account, working directory and session.

  Answers `{:ok, %{entries: entries, next: cursor, older: cursor, queued: queued, reset:
  reset, file: file, compaction: compaction}}`. A read with no cursor answers the newest entries;
  `next` is an opaque cursor to
  pass as `from:` to read only what came since, and `older` one to pass as `before:` to read
  the entries before these, nil at the transcript's start (`Transcripts.conversation/3` says
  how each reads). `reset` is nil, or why the read began the transcript again from its end
  (`:rewritten`, `:new_file` for a resumed session's). A delivered message's entry carries its
  row's `uuid` as `message`.

  `queued` is what waits for the agent, each entry marked by its `source`: first every row to
  it not yet delivered, whatever holds it (`queued`, `sending`, `unknown`, or `undelivered`;
  not `delivered`, `withdrawn`, `superseded`, or one a report replaced), oldest first, each `%{source:
  :framework, id, uuid, from, kind, text, status, at, key, wake, reason}`, `wake` false for a
  row sent with `wake: false`, which waits for the next row that wakes the agent (F-488), and
  `reason` why the row waits when the framework recorded one (`"wait_bound"`), else nil
  (F-683); then Claude Code's own queue, what its transcript enqueued and did
  not yet take, each `%{source: :claude_code, text, at, offset, message}`. A row's `key` is the
  `key:` its send was given (`Mailbox.message/5`, `Mailbox.notify/4`), read by `Mailbox.key/1`,
  or nil for a row sent under none, so an app matches its pending send to the row by that key,
  never by the text. A row handed to the session is in both until Claude Code takes it, its
  uuid as the second's `message`. The rows are read
  before the transcript, so a row delivered between the two reads is in both, never in neither.
  A `before:` read answers `queued: nil`: it reads the past, and `next` the present.

  The widgets the app posted to the agent (`post_widget/3`) are entries too, `kind: "widget"`,
  merged with the session's own entries by time, at most `limit` of them a page
  (`Transcripts.AppPages` says how the cursors page them with no gap or repeat).

  `file` tells a conversation with no transcript yet from an empty page (F-861): true when the
  transcript was read, false when there is none, nil for a `before:` read. Claude Code writes
  the file with its first line, so an agent that just started, or whose session is not known
  yet, has none, and what waits for it is still answered: `%{entries: widgets, next: cursor,
  older: older, queued: queued, reset: reset, file: false}`, the entries the app's widgets
  only, `older` nil unless more than `limit` of them are left. That `next`, passed as `from:`,
  answers the same until the file is there, then every entry from its start, `limit` a call.
  A file that was read and is gone is `{:refused, :no_file}` for the cursors that read it. A
  read with no cursor cannot know that it was there, and answers `file: false`. While a resume
  waits for its session's id, the conversation is the one it resumes.

  `compaction` is the session's compaction while it runs, else nil (F-884): `%{state: :running,
  since: ms, trigger: nil, why: nil}`, or `state: :unknown` when one ran and nothing read its end,
  `why` saying what is missing (`Sessions.Compaction`). An interactive session's is as old as
  its last look, up to the config's `look`; `watch_pane/3` shows an open chat sooner. The
  compaction itself becomes an entry once it ended. A `before:` read answers nil.

  The agent's row and the queued rows are one read-only read of the store, at one instant. A
  reader of the store's WAL file never waits for the tree's writers, and a statement that meets
  a lock waits at most `Store.busy_bound/0`; then the read answers `{:refused, {:sqlite,
  :busy}}` (F-267).

  Options: `from:` or `before:` (a cursor), `limit:` (entries at most, default 100),
  `subagents:` (each subagent's entries too, default false) and `max_bytes:` (each file's read
  at most, 1 MB). With the config's `widget_rules`, a call whose result is read has the
  app's `show.*` `widgets` and its `widget_problems` (F-478, `Transcripts.conversation/3`),
  the context the agent's row: its name, session, project and cwd. `rules_version:` is the
  rules' version for this read, else the rules' `version/1` answers it within the rules'
  bound. When it raises or runs past the bound, each call whose result is read has
  `widget_problems: [{:version, why}]` and no widgets.

  **An agent on a host with a node** (F-891) is read there, over the host's link, also once it ended.
  `CodingAgentFramework.HostReads` has the bounds and the smaller defaults of such a page, what to do
  when it is `{:refused, :too_large}`, what it lacks, and each reason why
  there is none, with a text for a person. A host that is off is refused at once.

  `{:refused, :no_instance}`; `{:refused, :unknown_agent}` for a name with no agent row;
  `{:refused, :no_file}` for a cursor whose file is gone; `{:refused, {:bad, key}}`; `{:unknown, {:host, reason}}` when the host's shell fails, or
  `{:no_reader, host}` for a host the tree reads no transcript on; or the store's refusal.

      {:ok, %{entries: [%{kind: "prompt", message: uuid} | _], next: next, older: older}} =
        CodingAgentFramework.conversation("a", "app-unit", limit: 50)
      {:ok, %{entries: later}} = CodingAgentFramework.conversation("a", "app-unit", from: next)
      {:ok, %{entries: earlier}} =
        CodingAgentFramework.conversation("a", "app-unit", before: older)
  """
  @spec conversation(String.t(), String.t(), keyword) ::
          {:ok, map} | {:refused, term} | {:unknown, term}
  def conversation(instance, agent, opts \\ []) when is_binary(agent) do
    with {:ok, c} <- config(instance),
         {:ok, at, queued, compaction} <-
           conversation_rows(c, agent, Keyword.get(opts, :before) == nil),
         app = &AppWidgets.read(Config.path(c, Places.caf_db()), agent, &1),
         {:ok, read} <- conversation_page(instance, c, {agent, at}, [app_widgets: app] ++ opts) do
      {queue, read} = Map.pop(read, :queue)
      # A page from a node has the compaction that the node knows.
      {:ok,
       Map.merge(%{compaction: compaction}, Map.put(read, :queued, queue && queued ++ queue))}
    end
  end

  defp conversation_page(instance, c, {_agent, %{} = row}, opts) do
    with {:ok, reader} <- transcript_reader(instance, c, row.host),
         do: row_page(c, reader, row, opts ++ widget_opts(c, row, opts))
  end

  # The node reads the page, and what the app posted is in this host's store.
  defp conversation_page(instance, _c, {agent, at}, opts) do
    with {:ok, part, run} <- on_host(instance, agent, at),
         {:ok, page, read} <- HostReads.page(part, run, opts),
         do: Transcripts.with_widgets(page, Keyword.merge(opts, read))
  end

  defp row_page(c, reader, row, opts) do
    with {:ok, path} <- conversation_path(c, row),
         do: Transcripts.conversation(reader, path, [no_file: :empty] ++ opts)
  end

  # An agent's run on a host with a node, and what gives a process of that host's link.
  defp on_host(instance, agent, {:host, host, fence}) do
    with {:ok, links} <- tree_part(instance, :links),
         do: {:ok, &Link.Hosts.part(links, host, &1), %{host: host, agent: agent, fence: fence}}
  end

  defp on_host(_instance, _agent, {:unknown, {:removed, host}}),
    do: {:refused, {:host_removed, host}}

  defp on_host(_instance, _agent, {:unknown, _} = no), do: no

  @doc """
  A part of a file in the worktree of agent `agent`, on the host where the agent is (F-891, unit 11):
  `{:ok, %{bytes: bytes, size: size, at: ms}}`, with the size of the whole file and the time of its last
  change. A relative `path` counts from the worktree, which is the folder that the agent was started in.
  An agent that ended is read too, as long as its worktree is there.

  `offset:` is where to begin (0 by default), and `limit:` how many bytes to read at most, up to
  128 KiB, the default. The next part begins at `offset` plus the bytes that came.

  `CodingAgentFramework.WorktreeFile` has the rules of a path and its refusals: `:outside_worktree`,
  `:no_worktree`, `:no_file`, `:not_a_file`, `:changed`, `{:file, word}` and `{:bad, key}`.
  `CodingAgentFramework.HostReads` has those of a host. `{:refused, :unknown_agent}` for a name with no
  agent.

      {:ok, %{bytes: text, size: 812}} = CodingAgentFramework.read_file("a", "app-unit", "NOTES.md")
  """
  @spec read_file(String.t(), String.t(), String.t(), keyword) ::
          {:ok, %{bytes: binary, size: non_neg_integer, at: integer}}
          | {:refused, term}
          | {:unknown, term}
  def read_file(instance, agent, path, opts \\ []) when is_binary(agent) do
    with {:ok, c} <- config(instance),
         {:ok, at, _queued, _none} <- conversation_rows(c, agent, false) do
      case at do
        %{host: host} = row when host == c.workstation ->
          HostReads.own_file(row, path, opts)

        %{host: host} ->
          {:unknown, {:host, {:no_reader, host}}}

        _ ->
          with {:ok, part, run} <- on_host(instance, agent, at),
               do: HostReads.file(part, run, path, opts)
      end
    end
  end

  # The transcript a conversation is read from (F-861): `""`, which is no file, while the session
  # is not known. A resume's row has no session until Claude Code names it, but it names the one
  # it resumes: read as unknown, a page would lose its entries for the length of each resume.
  defp conversation_path(c, row) do
    case transcript_path(c, %{row | session_id: row.session_id || row.resume}) do
      {:refused, {:no_session, _status}} -> {:ok, ""}
      other -> other
    end
  end

  # The config's widget rules and the context they read (F-478).
  defp widget_opts(%{widget_rules: nil}, _row, _opts), do: []

  # With no `rules_version:`, `Transcripts.Shows` asks the rules' `version/1`, within its bound,
  # and a version that fails is each call's problem, never a version.
  defp widget_opts(c, row, opts) do
    context = %{
      agent: row.name,
      session: row[:session_id],
      project: row[:project],
      cwd: row[:cwd]
    }

    context =
      case Keyword.fetch(opts, :rules_version) do
        {:ok, version} -> Map.put(context, :rules_version, version)
        :error -> context
      end

    [widget_rules: c.widget_rules, widget_context: context]
  end

  # The agent's row on any host of the config (a name is unique on its host) and the rows
  # queued to it, in one read of the store at one instant (F-267). The row names the transcript,
  # so every read needs it; a `before:` read answers no queue, so it reads no message (F-453),
  # and no compaction. In place of the row, what `HostSeats.home/2` says of an agent on a host
  # with a node.
  defp conversation_rows(c, agent, queued?) do
    hosts = [c.workstation | Map.keys(c.hosts)]

    read = fn db, tables ->
      home = if "host_seats" in tables, do: HostSeats.home(db, agent), else: :here

      at =
        with :here <- home,
             do: if("agents" in tables, do: Sessions.Table.first(db, hosts, agent))

      queued =
        if queued? and "messages" in tables,
          do: for(%{to_agent: ^agent} = m <- Mailbox.Table.not_delivered_rows(db), do: m),
          else: []

      {at, queued, if(queued? and is_map(at), do: compaction(db, tables, at))}
    end

    case Store.snapshot(Config.path(c, Places.caf_db()), read) do
      {:ok, {nil, _queued, _none}} -> {:refused, :unknown_agent}
      {:ok, {at, queued, compaction}} -> {:ok, at, queued(queued), compaction}
      refused -> refused
    end
  end

  # A headless session's compaction is in its `Stream` row (F-884).
  defp compaction(db, tables, row) do
    stream =
      if Sessions.Agents.headless?(row) and "stream_delegates" in tables,
        do: %{compacting: Stream.Table.compacting(db, row.host, row.session_id)}

    Compaction.of(row, stream)
  end

  # `PaneWatch`'s `locate` (F-768): the running row's release and session, and its transcript's
  # path for the reply being written (F-751), nil while the session has no id yet.
  defp pane_locate(c, agents, name) do
    with {:ok, at} <- Sessions.Agents.pane(agents, name) do
      row = %{session_id: at.session, status: "running", cwd: at.cwd, account: at.account}

      path =
        case transcript_path(c, row) do
          {:ok, path} -> path
          _none -> nil
        end

      {:ok, %{release: at.release, session: at.session, transcript: path}}
    end
  end

  # By the rule every part names a row's transcript with (F-819).
  defp transcript_path(c, row) do
    with {:ok, accounts} <- Accounts.new(c.home, c.accounts),
         do: Sessions.Agents.transcript(accounts, row)
  end

  # Only the workstation's `Transcripts` runs in the tree today ("Hosts").
  defp transcript_reader(instance, c, host) when host == c.workstation do
    with {:ok, sup} <- tree(instance) do
      case parts(sup) do
        %{transcripts: pid} when is_pid(pid) -> {:ok, pid}
        _ -> {:unknown, {:no_part, :transcripts}}
      end
    end
  catch
    # The tree ended between the look and the read of its children.
    :exit, _ -> {:refused, :no_instance}
  end

  defp transcript_reader(_instance, _c, host), do: {:unknown, {:host, {:no_reader, host}}}

  defp queued(rows) do
    for m <- Enum.sort_by(rows, & &1.id) do
      %{
        source: :framework,
        id: m.id,
        uuid: m.uuid,
        from: m.from_agent,
        kind: m.kind,
        text: m.text,
        status: m.status,
        at: m.created_at,
        key: Mailbox.key(m.reply_to),
        wake: m.wake != 0,
        reason: Mailbox.Table.attempt_reason(m.attempt)
      }
    end
  end

  @doc """
  What holds the machine in the running instance named `instance` (F-266): the leases, the job
  under each, the copies and the pressure, for an app's panel. One call, since a panel shows
  them together and the pressure is only in the `Scheduler`'s process; each table is read once,
  read-only, from where its part keeps it, and the pressure by `Scheduler.pressure/2`.

  Answers `{:ok, %{leases: leases, copies: copies, resources: resources, pressure: pressure,
  hosts: hosts}}`:

    * `leases`: every granted lease not yet released, oldest first, then the last `ended:`
      released ones, newest first. Each is `%{id, request, class, module, account, units,
      holder: {kind, key}, since, released_at, released_by, job}`. `since` is the grant's time
      and `released_at` the release's, wall-clock ms. A heavy command's lease (`caf-run`) has
      holder `{"run", "<pid> <start>"}`, `module` its agent and `request` `run:<tool call id>`;
      its `released_at` is when its process was seen ended.
    * `job`: for a lease whose holder is a job, nil otherwise or when its row is gone: `%{id,
      host, argv, worktree, dir, log, state, code, reason}`. `argv` is the command (nil for a
      row written before it was kept), `dir` the tree it runs in (its project's checkout name in
      its copy) and `log` its log, both paths on `host`, which `Jobs.log/4` reads. `state` and
      `code` are `Jobs.Table`'s: its end is `exited` with `code`, `timedout`, `canceled` or `lost`.
    * `copies`: the first 200 copies by host, project and name, `%{host, project, name, path,
      state, holder}`; `holder` is the run that holds its turn.
    * `resources`: each resource's `%{capacity: n, held: n, waiting: n}`, keyed as the config
      declares it (`"seat"`, `{"slot", "mac"}`): `held` as the unreleased leases hold it, and
      `waiting` the requests queued for it now, `Scheduler.waiting/2`'s (F-300).
    * `pressure`: `Scheduler.pressure/2`'s `%{level, reading, source, at, unread, shares,
      hosts}`: the shares and thresholds of the last span at every level, and an entry per
      other host, `unread: :not_sampled` (F-300).
    * `hosts`: `Hosts.states/2`'s, now: each other host's placement state, and each pool
      host's `pool`, its latest beat, whether it is late or expired, and whether its revision
      is the expected one (F-368). Nothing grants from a beat yet (F-370).

  The three files are read one after another, the leases first, so a job may show its end
  before its lease's release, never the other way round. Option `ended:`, 0 to 200, default 20.

  `{:refused, :no_instance}`; `{:refused, {:bad, :ended}}`; the store's `{:refused, {:sqlite,
  reason}}`; or the `Scheduler`'s or `Hosts`' `{:unknown, reason}`.

      {:ok, %{leases: [%{class: "landing", job: %{log: log, state: "running"}} | _],
              resources: %{"slot" => %{capacity: 2, held: 2, waiting: 1}},
              pressure: %{level: :ok, shares: [%{file: :memory, line: :full} | _]}}} =
        CodingAgentFramework.holds("a", ended: 5)
  """
  @spec holds(String.t(), keyword) :: {:ok, map} | {:refused, term} | {:unknown, term}
  def holds(instance, opts \\ []) do
    ended = Keyword.get(opts, :ended, 20)

    with true <- (is_integer(ended) and ended in 0..200) || {:refused, {:bad, :ended}},
         {:ok, c} <- config(instance),
         {:ok, scheduler} <- tree_part(instance, :scheduler),
         {:ok, leases} <- lease_rows(c, ended),
         {:ok, jobs} <- job_rows(c, leases),
         {:ok, copies} <- copy_rows(c),
         %{level: _} = pressure <- Scheduler.pressure(scheduler),
         %{} = waiting <- Scheduler.waiting(scheduler),
         {:ok, hosts_part} <- tree_part(instance, :hosts),
         %{} = hosts <- Hosts.states(hosts_part) do
      held =
        for %{released_at: nil, units: units} <- leases, {r, n} <- units, reduce: %{} do
          acc -> Map.update(acc, r, n, &(&1 + n))
        end

      {:ok,
       %{
         leases: Enum.map(leases, &Map.put(&1, :job, job_of(c, &1, jobs))),
         copies: copies,
         resources:
           Map.new(resources(c), fn {r, n} ->
             k = Scheduler.key(r)
             {r, %{capacity: n, held: held[k] || 0, waiting: waiting[k] || 0}}
           end),
         pressure: pressure,
         hosts: hosts
       }}
    end
  end

  @doc """
  Says that what delegate `agent`'s running turn hands up needs nothing from its parent (F-1104):
  for an app that lets the delegate end its turn while the app itself finishes the work, such as
  a test run that lands the work when it is green. The turn's report and its replies are then news.
  They go in, with their full text, with the next message that wakes the parent, or by themselves
  at `until:` (wall-clock ms, at most 7 days from now). Only the app can say it: no MCP tool does.

  It counts for the turn that runs now and no other, so a later turn's report wakes as always.
  These wake also in this turn: a `message` of the delegate's, an `ask`, a turn that ended with an
  error, a process that is gone, a stall and every notice of a failure. The word and its time are
  stored, so a restart loses neither. Said again in the same turn, the new time replaces the old.

  Answers `{:ok, :waits}`; `{:refused, :no_turn}` when no turn of its runs; `{:refused,
  {:no_delegate, agent}}`, also for a delegate on another host; `{:refused, {:bad, :until}}`;
  `{:refused, :no_instance}`; or `{:unknown, reason}`: nothing is known to be stored, so say it
  again or let the report wake.

      until = System.system_time(:millisecond) + 6 * 3_600_000
      CodingAgentFramework.report_waits("a", "app-unit-review", until: until)
      #=> {:ok, :waits}
  """
  @spec report_waits(String.t(), String.t(), until: integer) ::
          {:ok, :waits} | {:refused, term} | {:unknown, term}
  def report_waits(instance, agent, opts) when is_binary(agent) do
    with {:ok, delegates} <- tree_part(instance, :delegates),
         do: Delegates.report_waits(delegates, agent, opts[:until])
  end

  @doc """
  Takes `report_waits/3`'s word for `agent` back (F-1104), such as when the run ended red or never
  started. Answers:

    * `{:ok, :wakes}`: nothing of the turn was stored yet, so its report wakes as always;
    * `{:ok, {:due, ids}}`: these messages waited, and go in now as waking ones;
    * `{:refused, :already_in}`: they went in before, or go in with another message;
    * `{:refused, :no_word}`: there is no word, or it was taken back before;
    * `{:refused, {:no_delegate, agent}}` or `{:refused, :no_instance}`;
    * `{:unknown, reason}`: call it again. It changes nothing twice.

      CodingAgentFramework.report_wakes("a", "app-unit-review")
      #=> {:ok, {:due, [51]}}
  """
  @spec report_wakes(String.t(), String.t()) ::
          {:ok, :wakes | {:due, [integer]}} | {:refused, term} | {:unknown, term}
  def report_wakes(instance, agent) when is_binary(agent) do
    with {:ok, delegates} <- tree_part(instance, :delegates),
         do: Delegates.report_wakes(delegates, agent)
  end

  @doc """
  One tidy pass over the worktrees of the running instance named `instance` (F-689,
  `Sessions.tidy/2`, whose options it takes): a dry run by default, which lists each tree it
  would remove and each it keeps, with the reason; `dry: false` removes. `scope: :all` reads
  every folder under the worktrees root, a row long gone or none, for a one-time sweep. The
  operator's act of the same name is `CodingAgentFramework.Operator.tidy_worktrees/2`.

      {:ok, [%{path: _, verdict: {:remove, :landed}} | _]} =
        CodingAgentFramework.tidy_worktrees("a", scope: :all, cap: 1000)
  """
  @spec tidy_worktrees(String.t(), keyword) :: {:ok, [map]} | {:refused, term} | {:unknown, term}
  def tidy_worktrees(instance, opts \\ []) do
    with {:ok, sessions} <- tree_part(instance, :sessions), do: Sessions.tidy(sessions, opts)
  end

  @doc """
  Builds the release of `commit` on `host`, for the node there (F-891), as the config's `node_build`
  says, and answers when it is built. `CodingAgentFramework.Deploy.Builder.build/3` names every answer;
  with no `node_build` it is `{:refused, :no_node_build}`. It changes nothing that runs on the host. The
  same call again finds the release, or waits for the build under way.

      CodingAgentFramework.build_node("a", "box", "5f0c3a9e12b4d7c65f0c3a9e12b4d7c65f0c3a9e")
      #=> {:ok, :built}
  """
  @spec build_node(String.t(), String.t(), String.t()) ::
          {:ok, :built} | {:refused, term} | {:unknown, term}
  def build_node(instance, host, commit) do
    case tree_part(instance, :node_build) do
      {:ok, builder} -> Builder.build(builder, host, commit)
      {:unknown, {:no_part, _}} -> {:refused, :no_node_build}
      other -> other
    end
  end

  # The bound of each host step of a copy's removal, and of the look for the host's programs.
  @copy_removal 30_000

  @doc """
  Has the next run of `project` on `host` build from nothing (F-923): removes the numbered copy `name`,
  or with `nil` the one used last there, as `CodingAgentFramework.Copies.fresh/3` says, with every
  refusal. A copy in use is refused, and nothing waits for it. The workstation has no numbered copies.

      CodingAgentFramework.fresh_copy("a", "box", "app", nil)
      #=> {:ok, "+copy-2"}
  """
  @spec fresh_copy(String.t(), String.t(), String.t(), String.t() | nil) ::
          {:ok, String.t()} | {:refused, term} | {:unknown, term}
  def fresh_copy(instance, host, project, name) do
    with {:ok, copies} <- tree_part(instance, :copies),
         {:ok, hosts} <- tree_part(instance, :hosts),
         {:ok, %{programs: programs, dir: dir}} <-
           Hosts.reach(hosts, host, :place, @copy_removal) do
      copy = %{programs: programs, dir: dir, project: project, name: name}
      Copies.fresh(copies, copy, timeout: @copy_removal)
    end
  end

  @doc """
  Makes the node on `host` run the release `commit` (F-891), which `build_node/3` built there, and answers
  once the node said hello with it. `CodingAgentFramework.Deploy.Switch.run/1` names every answer; a host
  with no node is `{:refused, {:not_a_node, host}}`. It ends no agent, and the hooks wait meanwhile.

  It takes up to some minutes, and the caller's process waits. A caller that ends takes nothing back: the
  host goes on alone, and the same call again waits for the same hello. **It does not look at quiet hours**,
  nor at the other hosts: when, which host first, and one at a time are the caller's to decide.

      CodingAgentFramework.switch_node("a", "box", "5f0c3a9e12b4d7c65f0c3a9e12b4d7c65f0c3a9e")
      #=> {:ok, :running}
  """
  @spec switch_node(String.t(), String.t(), String.t()) ::
          {:ok, :running} | {:refused, term} | {:unknown, term}
  def switch_node(instance, host, commit) do
    with {:ok, c} <- config(instance),
         {:ok, home} <- node_home(c, host),
         {:ok, links} <- tree_part(instance, :links),
         {:ok, hosts} <- tree_part(instance, :hosts),
         {:ok, %{programs: programs}} <- Hosts.reach(hosts, host, :reach, 15_000) do
      link = fn ->
        with {:ok, pid} <- Link.Hosts.part(links, host, :link), do: Link.status(pid)
      end

      opts = [programs: programs, home: home, commit: commit, link: link]

      # In a process of its own, since the caller may have subscribed to the same cues.
      task = Task.async(fn -> switched(instance, host, opts) end)

      case Task.yield(task, Deploy.Switch.longest()) || Task.shutdown(task, :brutal_kill) do
        {:ok, answer} -> answer
        nil -> {:unknown, {:timeout, Deploy.Switch.longest()}}
      end
    end
  end

  defp node_home(c, host) do
    with :error <- Map.fetch(node_homes(c), host), do: {:refused, {:not_a_node, host}}
  end

  defp switched(instance, host, opts) do
    with {:ok, %{tree: tree}} <- subscribe(instance, ["links"]) do
      mon = Process.monitor(tree)
      Deploy.Switch.run([wait: &link_cue(mon, host, &1)] ++ opts)
    end
  end

  # A cue without `ids` is of every host.
  defp link_cue(mon, host, ms) do
    receive do
      {:caf_cue, %{ids: ids}} when is_list(ids) ->
        if host in ids, do: :ok, else: link_cue(mon, host, 0)

      {:caf_cue, _every} ->
        :ok

      {:DOWN, ^mon, :process, _tree, _why} ->
        {:unknown, :no_instance}
    after
      ms -> :ok
    end
  end

  defp tree_part(instance, key) do
    with {:ok, sup} <- tree(instance) do
      case parts(sup) do
        %{^key => pid} when is_pid(pid) -> {:ok, pid}
        _ -> {:unknown, {:no_part, key}}
      end
    end
  catch
    :exit, _ -> {:refused, :no_instance}
  end

  defp lease_rows(c, ended) do
    path = Config.path(c, Places.caf_db())

    with {:ok, rows} <- Scheduler.Table.held_and_released(path, ended) do
      {:ok,
       for l <- rows do
         l
         |> Map.take(~w(id class module account units holder released_at released_by)a)
         |> Map.merge(%{request: l.request_id, since: l.decided_at})
       end}
    end
  end

  defp job_rows(c, leases) do
    ids = for %{holder: {"job", id}} <- leases, do: id
    read = fn db -> for id <- ids, row = Jobs.Table.get(db, id), into: %{}, do: {id, row} end
    Store.read_only(Config.path(c, Places.db(:jobs)), "jobs", %{}, read)
  end

  defp copy_rows(c) do
    read = &Copies.Table.first(&1, 200)

    with {:ok, rows} <-
           Store.read_only(Config.path(c, "parts/copies/copies.db"), "copies", [], read) do
      {:ok, for(r <- rows, do: Map.put(r, :path, copy_path(c, r)))}
    end
  end

  defp job_of(c, %{holder: {"job", id}}, jobs) do
    with %{} = row <- jobs[id] do
      argv = with a when is_binary(a) <- row.argv, {:ok, list} <- JSON.decode(a), do: list
      fields = ~w(id host worktree state code reason)a

      row
      |> Map.take(fields)
      |> Map.merge(%{
        argv: argv,
        dir: copy_path(c, %{row | name: Jobs.Table.copy(row)}),
        log:
          with(
            d when is_binary(d) <- host_dir(c, row.host),
            do: Path.join([d, "jobs", id <> ".log"])
          )
      })
    end
  end

  defp job_of(_c, _lease, _jobs), do: nil

  # The job's own tree on the row's host, as `Copies.Held.context/4` makes it: the copy's group
  # holds each tree at its checkout's folder name.
  defp copy_path(c, %{host: host, project: project, name: name}) do
    with d when is_binary(d) <- host_dir(c, host),
         {:ok, repo} when is_binary(repo) <- Map.fetch(checkouts(c), project),
         copy = %{dir: d, project: project, name: name, tree: Path.basename(repo)},
         {:ok, {path, _lock}} <- Copies.tree(copy),
         do: path,
         else: (_ -> nil)
  end

  # Each host's framework directory, as the tree hands it to `Jobs` and `Copies`.
  defp host_dir(%Config{workstation: ws} = c, ws), do: Config.path(c, "ws")
  defp host_dir(c, host), do: get_in(c.hosts, [host, :dir])

  @doc """
  The agent rows of the running instance named `instance` that `by` names, each with its `turn`
  (F-265): for an app that keeps its own records by Claude Code's session id, or by a key it put
  in an agent's `meta`, and shows each beside its agent. `by` is one of:

  - `session_id: id`, the row whose current session is `id`. A resume that took a new id
    rewrote the row, so the new id finds it and an earlier one does not.
  - `meta: {key, value}`, the rows whose `meta` holds `key` with exactly `value`, a string or
    an integer (`Sessions.Table.by/3`).

  The filter runs in the store's query, read once read-only as `agent_rows/1` reads, so the
  app's process never holds the other rows. Each row is as `agent_rows/1` gives it, plus
  `turn`: the agent's state in the tree, as `Tracker.agents/2` reads it from the same view
  (`Tracker.Tree`'s words: `"idle"`, `"working"`, `"waiting"` while a prompt is open,
  `"logged_out"` for a headless turn that ended on a lost login, `"dialog"`, `"starting"`,
  `"gone"`, `"ended"`, or `"unread"` for a row the tree has not read), and `lost_login`: why its
  last start lost its login, `"expired"` or `"logged_out"`, kept once it ended, else nil
  (`Tracker.Tree`'s), and `subagents`: its transcript's subagents as the tree gives them, each
  with `ended_at`, the ms it ended, nil while it runs (F-594; `Tracker.Tree` says more), and
  `owing`: the tree's sources whose rows a failed read left to their next cue, `[]` for none
  (F-766). While one is named, `turn` may be old. After a start, until the tree's sources are
  loaded, every row's `turn` is `"unread"` and `owing` names the sources not read (F-866): ask
  again on the cue `tracker:loaded`. With `"unread"`, `lost_login` and `subagents` are not known:
  their nil and `[]` say nothing.

  Answers `{:ok, rows}`, oldest first (`{:ok, []}` for no match); `{:refused, {:bad, key}}` for
  a key of no read or a value out of shape (`{:bad, :by}` for a `by` that is not one pair);
  `{:refused, :no_instance}` when no tree of that name runs; `{:refused, {:sqlite, reason}}`; or
  the `Tracker`'s `{:unknown, reason}`.

      {:ok, [%{name: "app-unit-one", session_id: "6f1c…", turn: "working"}]} =
        CodingAgentFramework.agent_rows("a", session_id: "6f1c…")
      {:ok, [%{turn: "idle"}, %{turn: "ended"}]} =
        CodingAgentFramework.agent_rows("a", meta: {"ticket", 41})
  """
  @spec agent_rows(String.t(), keyword) :: {:ok, [map]} | {:refused, term} | {:unknown, term}
  def agent_rows(instance, [{_key, _value} = by]) when is_binary(instance) do
    with {:ok, _where, _args} <- Sessions.Table.where(by),
         {:ok, %Config{} = c} <- config(instance),
         {:ok, tracker} <- part(instance, :tracker),
         {:ok, rows} <-
           Sessions.Agents.read_only(Config.path(c, Places.caf_db()), c.workstation, by),
         {:ok, %{agents: tree} = turns} <- turns(rows, tracker) do
      read = Map.new(tree, &{{&1.host, &1.name}, &1})
      owing = Map.get(turns, :owing, [])

      {:ok,
       Enum.map(rows, fn row ->
         agent = Map.get(read, {row.host, row.name}, %{})

         Map.merge(row, %{
           turn: Map.get(agent, :state, "unread"),
           lost_login: agent[:lost_login],
           subagents: Map.get(agent, :subagents, []),
           owing: owing
         })
       end)}
    end
  end

  def agent_rows(instance, _by) when is_binary(instance), do: {:refused, {:bad, :by}}

  # No row matched: the tree is not read. While the tree is not loaded the rows are still true,
  # so they are answered, each `unread`, with the sources the tree waits on (F-866).
  defp turns([], _tracker), do: {:ok, %{agents: []}}

  defp turns(_rows, tracker) do
    case Tracker.agents(tracker, all: true, hosts: false) do
      {:unknown, {why, topics}} when why in [:loading, :unread] ->
        {:ok, %{agents: [], owing: topics}}

      answer ->
        answer
    end
  end

  @doc """
  The kind of the home `config` names, read now (F-214): `{:ok, :agents}` or `{:ok,
  :agentless}` for a home whose first tree recorded it, `{:ok, :node}` for a node's home
  (`role: :node`), `{:ok, :new}` for a home no tree started on, and `{:refused, reason}` when its database cannot be read. Only `home` of the
  config is read. It opens the store read-only and closes it, makes no file, starts no process
  and takes no lock of the home, so an app checks a home's kind before it starts a tree on it,
  whether or not one runs. `agent_rows/1` answers no rows for an agentless home and for a new one alike; this
  tells them apart. A home that ran before the mark, with agent or delegate rows, answers
  `{:ok, :agents}`, as the next start marks it.

      iex> {:ok, c} = CodingAgentFramework.Config.new(home: "/nonexistent/caf", instance: "a",
      ...>   programs: %{}, env: %{path: "/bin"}, agents: false)
      iex> CodingAgentFramework.home_kind(c)
      {:ok, :new}

  After a tree with `agents: false` started on it, the same home answers `{:ok, :agentless}`,
  and `start_link/1` of a config with `agents: true` there is `{:refused, {:home_kind,
  :agentless}}`.
  """
  @spec home_kind(Config.t()) :: {:ok, :agents | :agentless | :node | :new} | {:refused, term}
  def home_kind(%Config{} = c), do: Home.kind(c)

  @doc """
  The metrics of the instance `config` names, on its workstation, within `since:` and `until:`
  (wall-clock ms, `until` not in it), cut `by:` `:day`, `:week` or `:all` (F-199): one pure fold
  (`Watch.Metrics.fold/2`, whose doc says each metric and the rule it counts by) over the rows
  read once, in one read-only snapshot of the instance's store, as `agent_rows/1` reads: every
  act (`Acts`), the delegate rows, `Mailbox`'s rows, the `Watch`'s symptoms and `Intake`'s holds.
  It keeps no table of its own, and whether the tree runs does not matter. The operator's stops
  count among a person's interventions, by the config's `operator`.

  Answers `{:ok, periods}`, oldest first, each `%{period, from, until}` and one entry per metric;
  `{:refused, {:bad, key}}` for a bound or a cut out of shape; or `{:refused, {:sqlite, reason}}`
  when the store cannot be opened. A rule whose fact no row holds yet counts nothing, and its
  metric names it in `unread`.

      {:ok, [%{period: "2026-W48", started: %{count: 12}, killed: %{count: 1},
               late: %{count: 2, evidence: [%{name: "app-unit", why: ["c"]} | _]}} | _]} =
        CodingAgentFramework.metrics(config, since: since, until: until, by: :week)
  """
  @spec metrics(Config.t(), keyword) :: {:ok, [Watch.Metrics.period()]} | {:refused, term}
  def metrics(%Config{} = c, opts) do
    read = &metric_rows(&1, &2, c.workstation)

    with {:ok, rows} <- Store.snapshot(Config.path(c, Places.caf_db()), read),
         do: Watch.Metrics.fold(rows, Keyword.put(opts, :operator, c.operator))
  end

  @doc """
  The token costs of the turns the instance `config` names ran (F-487), read-only, as
  `TurnCosts.read/2` answers them: one row per API message of each transcript its
  `Transcripts` read, by agent, project, model, cause, tool and time. Tokens only: a price is
  the app's. Whether the tree runs does not matter.

      {:ok, %{groups: [%{key: %{agent: "app-unit"}, output: 9_120} | _], totals: totals}} =
        CodingAgentFramework.costs(config, project: "app", group_by: [:agent])
  """
  @spec costs(Config.t(), keyword | map) :: {:ok, map} | {:refused, term}
  def costs(%Config{} = c, query), do: TurnCosts.read(Config.path(c, Places.caf_db()), query)

  @doc """
  How each account's limits were used over time (`Usage.History.read/2`), from the file.

      CodingAgentFramework.usage_history(config, account: "second", from: since)
  """
  @spec usage_history(Config.t(), keyword | map) :: {:ok, map} | {:refused, term}
  def usage_history(%Config{} = c, query),
    do: Usage.History.read(Config.path(c, Places.caf_db()), query)

  @doc """
  The starts that waited for a usage limit (`Acts.Waits.read/2`), from the file.

      CodingAgentFramework.limit_waits(config, from: since)
  """
  @spec limit_waits(Config.t(), keyword | map) :: {:ok, map} | {:refused, term}
  def limit_waits(%Config{} = c, query),
    do: Acts.Waits.read(Config.path(c, Places.caf_db()), query)

  # Who a caller is in the tree: the operator, a main session (no parent), or a delegate. A
  # records move (F-430) and a repo act (F-492) read it.
  defp role(grants) do
    fn name ->
      cond do
        name == Grants.operator(grants) -> "operator"
        Grants.parent(grants, name) == {:refused, :main_has_no_parent} -> "main"
        true -> "delegate"
      end
    end
  end

  # One part per records repo the config declares (F-492), before `MCP`, whose `records` verb
  # reaches each as `{:repo_acts, name}`. A caller's project is its agent row's. Its fetch runs
  # with the tool home's environment and devenv's PATH, as a project's fetch does (F-553).
  defp repo_acts(c, w, grants) do
    project = fn name -> Map.get(Sessions.Agents.get(w.agents, name) || %{}, :project) end
    env = c.env.tools ++ [{"PATH", c.env.path}]

    for {name, repo} <- c.repo_acts do
      {{:repo_acts, name},
       fn pid ->
         {RepoActs,
          name: name,
          repo: repo,
          db: w.db,
          acts: pid.(:acts),
          programs: w.programs,
          reaper: pid.(:reaper),
          env: env,
          role: role(grants),
          project: project}
       end}
    end
  end

  # A table not made yet (a tree with `agents: false` makes no agent's table) has no rows.
  defp metric_rows(db, tables, host) do
    read = fn table, fun -> if MapSet.member?(tables, table), do: fun.(), else: [] end

    %{
      acts: read.("acts", fn -> Acts.Table.select(db, "1 = 1", []) end),
      delegates: read.("delegates", fn -> Delegates.Table.rows(db, host) end),
      messages: read.("messages", fn -> Mailbox.Table.rows(db) end),
      symptoms: read.("symptoms", fn -> Watch.Table.select(db, "1 = 1", []) end),
      holds: read.("intake_events", fn -> Intake.Table.holds(db, host) end)
    }
  end

  @doc "Each part's process, by its key (`:sessions`, `:registry`, …)."
  @spec parts(Supervisor.supervisor()) :: %{term => pid}
  def parts(sup), do: Map.new(Supervisor.which_children(sup), fn {k, pid, _, _} -> {k, pid} end)

  @doc """
  The calling process gets each later cue on `topics` as a message `{:caf_cue, cue}`, for as
  long as it lives, from the instance the config named `instance`. Delivery is a plain `send`
  after the parts got the cue, so a slow or crashed subscriber touches nothing in the tree; a
  subscriber is monitored and removed when it exits.

  A topic is a pattern of words joined by `:`, `*` for any one word, matching each topic that
  begins with its words: `"sessions"` matches `"sessions:ws"`, and `"sessions:"` is the same.
  The topics an app may name are the ones the parts declare they read or write (`topics/1`);
  any other is refused. Answers `{:ok, %{ref: ref, tree: pid}}`, `{:refused, :no_instance}`,
  `{:refused, {:bad, :topics}}`, `{:refused, {:undeclared, topic}}`, or `{:unknown, reason}`
  when the instance's `Cues` did not answer (a restart under way).

  **The tree.** A subscription lives as long as the tree it was made in: it survives a restart
  of `Cues`, whose table the tree's supervisor owns, and ends with that supervisor. `tree` is
  that supervisor's pid. The app monitors it, and when it exits subscribes again once the tree
  is back (until then `subscribe/2` answers `{:refused, :no_instance}`), and re-reads what it
  shows, since the cues in between went to no one. Nothing claims to keep a subscription across
  a restart of the whole tree; `ref` is for `unsubscribe/2`.

  **A cue** is a hint to read rows again by their ids, never the data. Each topic's last words
  name where the rows are (`<host>` the workstation's name, as the config gives it, `<account>`
  a Claude account, `<instance>` the config's `instance`, `<server>` the tmux server's name):

  | topic | the cue |
  | --- | --- |
  | `sessions:<host>` | `ids`: the agent rows' ids (`Sessions.Table`) |
  | `delegates:<host>` | `ids`: the delegate rows' ids (`Delegates.Table`) |
  | `mains:<host>` | `ids`: the project checkouts' row ids (`Mains.Table`) |
  | `mailbox` | `ids`: the message rows' ids (`Mailbox`) |
  | `jobs` | `ids`: the job ids (`Jobs`); a late end is in its job's row |
  | `services` | `ids`: the services' names (`Services`) |
  | `copies` | no `ids`: a copy's key is three columns, so the app re-reads the copies (`Copies`) |
  | `acts:<host>:<instance>` | `ids`: the act rows' ids, the fault ledger (`Acts.Table`) |
  | `scheduler:<host>` | `ids`: the lease rows' ids (`Scheduler.Table`); or no `ids`, and `pressure:` the host's new level |
  | `stream:<host>` | `ids`: the stream rows' ids (`Stream.Table`) |
  | `registry:<host>:<account>` | `ids`: Claude Code's session rows' ids (`Registry.Table`) |
  | `transcripts:<host>:<account>` | `ids`: the transcript rows' ids (`Transcripts.Table`) |
  | `usage:<host>:<account>` | `ids`: the usage rows' ids (`Usage.Table`) |
  | `turn_costs:<host>` | `ids`: the turn cost rows' ids a transcript read wrote (`TurnCosts`); no `ids` once an older file's rows are copied |
  | `tmux:<host>:<server>` | `ids`: the tmux sampler's row ids, `[]` for a failed sample |
  | `intake:<host>:<account>` | `ids`: the hooks' rows' ids (`Intake.Table`) |
  | `intake:<host>:<account>:waiters` | `ids`: the session id whose waiter came or went |
  | `prompts` | `ids`: the prompts that opened, moved or closed (`prompts/2`, `Prompts`) |
  | `refusals:<host>` | `ids`: the `refusal_id`s of the refusals added (`refusals/2`, `Refusals`) |
  | `backgrounds` | `ids`: the ids of the background commands' rows that changed (`background_commands/2`, `Backgrounds`) |
  | `waits` | `ids`: the ids of the held waits that were asked for, ended or told (`waits/2`, `Waits`) |
  | `runs` | `ids`: the ids of the runs on other hosts whose rows changed (`Runs.Follow`) |
  | `watch` | `ids`: the symptom rows' ids (`symptoms/2`, `Watch`); none for an act on the allow-list |
  | `tracker:loaded` | `part`: a kind of row (`:agents`, `:sessions`, …) whose sources the `Tracker` has all read since its start (`Tracker.view/2`); subscribe before the call it answers |
  | `logins:<host>` | `ids`: the login rows' ids (`Logins.Table`), at a change of an account's login state; or no `ids`, and `login:` `{:login, id, :screen | :done | :failed}`, a login from the panel (`login_start/2`) |
  | `records` | `ids`: the records' ids a write changed, links' ends included (`Records`) |
  | `links` | `ids`: the names of the other hosts whose link changed (`host_links/1`) |
  | `host_agents:<host>` | `ids`: the names of the agents on another host whose rows changed (`Sessions.Hosts`, `HostSeats`); no `ids` once `Delegates` or the host's link started again |
  | `host_prompts:<host>` | none: what that host's agents ask or tell a person changed (`Prompts.Hosts`) |

  An app's process that subscribes again whenever its tree comes back:

      def init(instance), do: {:ok, subscribe(%{instance: instance, tree: nil})}

      def handle_info({:caf_cue, %{topic: "sessions:" <> _host, ids: ids}}, s),
        do: {:noreply, reread_agents(s, ids)}

      def handle_info({:DOWN, _, :process, tree, _}, %{tree: tree} = s),
        do: {:noreply, subscribe(%{s | tree: nil})}

      def handle_info(:subscribe, s), do: {:noreply, subscribe(s)}

      defp subscribe(s) do
        case CodingAgentFramework.subscribe(s.instance, ["sessions", "acts"]) do
          {:ok, %{tree: tree}} ->
            Process.monitor(tree)
            reread_all(%{s | tree: tree})

          _not_back ->
            Process.send_after(self(), :subscribe, 1_000)
            s
        end
      end
  """
  @spec subscribe(String.t(), [String.t()]) ::
          {:ok, %{ref: reference, tree: pid}} | {:refused, term} | {:unknown, term}
  def subscribe(instance, topics) do
    with {:ok, cues} <- cues(instance),
         {:ok, tree} <- tree(instance),
         {:ok, ref} <- Cues.subscribe(cues, self(), topics),
         do: {:ok, %{ref: ref, tree: tree}}
  end

  @doc """
  Subscribes `pid` to the feed of `kind` (`:agents`, the rows of agents and delegates) in
  `scope`: `Feeds.subscribe/4` through the instance's `Registry`. The answer is the snapshot,
  then `{:caf_feed, ref, …}` messages come in order (`docs/design.md`, "Feeds").
  """
  @spec subscribe_feed(String.t(), atom, term, pid) ::
          {:ok, map} | {:refused, term} | {:unknown, term}
  def subscribe_feed(instance, kind, scope, pid \\ self()) do
    with {:ok, name} <- registry(instance), do: Feeds.subscribe(name, kind, scope, pid)
  end

  @doc """
  Ends a subscription `subscribe/2` made. Answers `:ok`, `{:refused, :no_instance}`,
  `{:refused, :no_subscription}`, or `{:unknown, reason}`.
  """
  @spec unsubscribe(String.t(), reference) :: :ok | {:refused, term} | {:unknown, term}
  def unsubscribe(instance, ref) do
    with {:ok, cues} <- cues(instance), do: Cues.unsubscribe(cues, ref)
  end

  @doc """
  The topics an app may subscribe to: the ones the parts declare. Answers `{:ok, topics}` or
  `{:refused, :no_instance}`.

      {:ok, topics} = CodingAgentFramework.topics("a")
      "sessions" in topics
      #=> true
  """
  @spec topics(String.t()) :: {:ok, [String.t()]} | {:refused, :no_instance}
  def topics(instance) do
    with {:ok, _name} <- registry(instance), do: {:ok, Cues.topics(reads(), writes())}
  end

  # The instance's `Registry` is named from its name, so two instances in one app have two;
  # the atom is made only at a start, and an app's lookup never makes one.
  defp names(instance), do: String.to_atom(@names <> instance)

  @doc """
  Declares `settings` for every session of the running instance named `instance`, in the place
  of the shared `claude_settings` declared so far (F-895), without a restart. For the app alone:
  it is no agent's tool. `settings` are whole, as a config's `claude_settings` are, with the same
  checks and defaults; `by:` names who acts. A live key reaches running sessions within seconds;
  any other one waits for each session's next start.

  **Store the new settings where your config comes from first, then call it.** A tree start
  declares what the config says, so an act the config never got is replaced at the next start,
  and its row then says `not_stored`.

  Answers `{:ok, rev}` once the declaration is stored. Each session's answer comes after, in
  `Settings.Table.answers/1`, with a cue on `settings` (`subscribe/2`). `permissions`, `hooks`,
  `env`, `autoMode` and `cleanupPeriodDays` (F-1055) are the config's alone:
  `{:refused, {:config_only, keys}}`. Otherwise the
  config's refusal, `Settings.declare/3`'s, or `{:refused, :no_instance}`.

      {:ok, 7} =
        CodingAgentFramework.apply_settings("a", %{"idleCompaction" => false}, by: "operator")
  """
  @spec apply_settings(String.t(), map, by: String.t()) ::
          {:ok, pos_integer} | {:refused, term} | {:unknown, term}
  def apply_settings(instance, settings, by: by) do
    with {:ok, part} <- part(instance, :settings), do: Settings.declare(part, settings, by)
  end

  @doc """
  Whether each running session of the instance's workstation runs the declared settings, read
  now (F-895): `{:ok, %{declared: %{rev, at, by}, agents: %{name => state}}}`.
  `Settings.State` says each field. It takes a config or the name of a running instance, as
  `agent_rows/1` does, opens the store read-only and writes nothing. `declared` is nil before
  the first tree start. `{:refused, :no_instance}`, or `{:refused, {:sqlite, reason}}`.

  **Read again at two cues** (`subscribe/2`): `settings`, when a session's answers changed, and
  `sessions`, when an agent started or ended. A new declaration cues `settings` only once a
  session was judged by it, so read once after `apply_settings/3` too.

  Each value comes from the launch record or the declaration, never from a settings file.

      {:ok, %{declared: %{rev: 7}, agents: %{"app-main" => %{state: :old, old: [old]}}}} =
        CodingAgentFramework.settings_state("a")
      old
      #=> %{key: "autoCompactWindow", runs: {:value, 300_000}, declared: {:value, 450_000},
      #     since: 1_790_000_000_000, why: :not_recorded}
  """
  @spec settings_state(Config.t() | String.t()) :: {:ok, map} | {:refused, term}
  def settings_state(instance) when is_binary(instance) do
    with {:ok, c} <- config(instance), do: settings_state(c)
  end

  def settings_state(%Config{} = c),
    do: Settings.State.read(%{db: home_db(c), host: c.workstation})

  defp registry(instance) when is_binary(instance) do
    name = String.to_existing_atom(@names <> instance)
    if Process.whereis(name), do: {:ok, name}, else: {:refused, :no_instance}
  rescue
    ArgumentError -> {:refused, :no_instance}
  end

  defp registry(_instance), do: {:refused, :no_instance}

  @doc """
  The prompts open now in the instance the config named `instance`, oldest first: everything
  that waits on a person (`CodingAgentFramework.Prompts`, its module doc says each kind and
  field). `filter` narrows them: `agent:` (that agent's), `subtree:` (that agent's and its
  delegates', at any depth), `kind:` (`"permission"`, `"denied"`, `"stop_cap"`, `"dialog"`,
  `"ask"`), `hidden:` (`false` leaves out the prompts a person set aside, `hide/3`). Each
  write that opens, moves or closes one is cued on `prompts` (`subscribe/2`). Each has `unheard`: nil, or
  `%{since: ms}` for one of a host that is not heard, `since` nil when not known. An answer to it waits, and
  a new request there is not here yet. That is cued on `links`. Answers `{:ok,
  prompts}`, `{:refused, :no_instance}`, `{:refused, {:bad, :filter}}`, or `{:unknown, reason}`.

      {:ok, [%{id: id, kind: "permission", agent: "app-unit", options: ["allow", "deny"]}]} =
        CodingAgentFramework.prompts("a", subtree: "app-main")
  """
  @spec prompts(String.t(), keyword) ::
          {:ok, [Prompts.prompt()]} | {:refused, term} | {:unknown, term}
  def prompts(instance, filter \\ []) do
    with {:ok, reader} <- part(instance, :prompts_reader),
         {:ok, prompts} <- Prompts.read(reader, filter) do
      hosts = for %{host: host} when host != nil <- prompts, uniq: true, do: host
      unheard = Map.new(hosts, &{&1, unheard(instance, &1)})
      {:ok, Enum.map(prompts, &Map.put(&1, :unheard, unheard[&1.host]))}
    end
  end

  defp unheard(instance, host) do
    case tree_part(instance, :links) do
      {:ok, links} -> HostLinks.unheard(links, host)
      _ -> %{since: nil}
    end
  end

  @doc """
  Answers prompt `id` with `choice`, as `who` (a person's name), once, through the part that owns
  it (`Prompts.answer/5` says each kind's choices): a held request's `Intake`, a dialog's
  `Sessions`, an ask's `Mailbox`; `{:withdraw, reason}` withdraws an ask. A late or second
  answer is refused `{:refused, :settled}`. Each answer that reaches its owner is one row in
  `Acts` (act `answer`, actor `who`, F-194: `Prompts.answering/4`), read with the fault ledger's
  cue. Answers the owner's `{:ok, value}`, `{:refused, :no_instance}`, or as `Prompts.answer/5`
  does.

      CodingAgentFramework.answer("a", id, "allow", "sam")
      #=> {:ok, :sent}
      CodingAgentFramework.answer("a", id, "deny", "sam")
      #=> {:refused, :settled}
  """
  @spec answer(String.t(), String.t(), term, String.t()) ::
          {:ok, term} | {:refused, term} | {:unknown, term}
  def answer(instance, id, choice, who) do
    with {:ok, prompts} <- part(instance, :prompts), do: Prompts.answer(prompts, id, choice, who)
  end

  @doc """
  Starts `claude auth login` on `account` in a window of the instance's tmux server, as the
  operator, from a panel (F-482, `CodingAgentFramework.Logins.login_start/3`). Answers `{:ok,
  login_id}`, or `{:refused, reason}`: `:unknown_account`, `{:login_running, id}` (login
  `id` runs; `login_screen/2` opens it), `:login_starting`, `:already_logged_in`,
  `:no_instance`. Each change of the login is cued on `logins:<host>`
  as `login: {:login, id, :screen | :done | :failed}`.

  A panel login calls `Logins` directly, so it leaves no operator act in the call log: no row
  there names it, and none holds its code or URL. The operator's MCP tools `login_*` do write one.

      {:ok, id} = CodingAgentFramework.login_start("a", "home")
  """
  @spec login_start(String.t(), String.t()) ::
          {:ok, String.t()} | {:refused, term} | {:unknown, term}
  def login_start(instance, account) do
    with {:ok, logins} <- part(instance, :logins), do: Logins.login_start(logins, account)
  end

  @doc """
  The screen of login `id` (`CodingAgentFramework.Logins.screen/3`): its text, the login URL
  when it shows one, and its state, `:running`, `:done` or `:failed`. `{:account, account}` in
  place of `id` reads that account's newest login, one this panel did not start too.

      {:ok, %{state: :running, url: "https://" <> _}} = CodingAgentFramework.login_screen("a", id)
      {:ok, %{id: ^id}} = CodingAgentFramework.login_screen("a", {:account, "home"})
  """
  @spec login_screen(String.t(), String.t() | {:account, String.t()}) ::
          {:ok, map} | {:refused, term} | {:unknown, term}
  def login_screen(instance, id) do
    with {:ok, logins} <- part(instance, :logins), do: Logins.screen(logins, id)
  end

  @doc """
  Types `text`, one line such as the code the browser shows, into login `id`, then Enter
  (`CodingAgentFramework.Logins.send/4`): control characters and texts over 2 048 bytes are
  refused.

      {:ok, :sent} = CodingAgentFramework.login_send("a", id, code)
  """
  @spec login_send(String.t(), String.t(), String.t()) ::
          {:ok, :sent} | {:refused, term} | {:unknown, term}
  def login_send(instance, id, text) do
    with {:ok, logins} <- part(instance, :logins), do: Logins.send(logins, id, text)
  end

  @doc """
  Checks an ask's `questions` with the one function the framework refuses them by when an
  agent's `ask` is stored (`Mailbox.Ask.questions/1`, F-270), so an app that checks first is
  never refused later: one to four questions, each a `header`, the `question`'s text, two to
  four `options` (each a `label` and a `description`, neither blank, the labels distinct) and
  `multiSelect`. The design asks a description of each option, so an app can show it as a
  dialog. Answers `{:ok, questions}` in the stored form, string keys only, or `{:refused, {:bad,
  :questions}}`. It needs no instance.

      {:refused, {:bad, :questions}} =
        CodingAgentFramework.check_ask([%{header: "Base", question: "Rebase or merge?",
          multiSelect: false, options: [%{label: "Rebase"}, %{label: "Merge"}]}])
  """
  @spec check_ask(term) :: {:ok, [map]} | {:refused, {:bad, :questions}}
  def check_ask(questions), do: Mailbox.Ask.questions(questions)

  @doc """
  The prompts that closed in the instance the config named `instance`, newest open first, one
  page at a time (`Prompts.answered/3`): each one's question, its choice or its withdrawal's
  reason, who answered or closed it and when, read from the ledger. `filter`: `limit:` (1 to
  200, 50 by default), `before:` (the last page's `next`) and `agent:` (that agent's prompts
  only, F-270). A prompt the framework closed names it, `by: {:framework, why}` (a hold
  `:expired` at its deadline, a start's wait taken as its `:default`, its agent `:ended`, …),
  never nil. A key it does not take is `{:refused, {:bad, key}}`. Answers `{:ok, %{prompts:
  closed, next: cursor}}`, `{:refused, :no_instance}`, or as `Prompts.answered/3` does.

      {:ok, %{prompts: [%{id: "ask:12", status: "withdrawn", by: "sam", reason: r}], next: _}} =
        CodingAgentFramework.answered("a", agent: "app-unit", limit: 20)
  """
  @spec answered(String.t(), keyword) :: {:ok, map} | {:refused, term} | {:unknown, term}
  def answered(instance, filter \\ []) do
    with {:ok, prompts} <- part(instance, :prompts_reader), do: Prompts.answered(prompts, filter)
  end

  @doc """
  The background commands of `agent`'s session, or of every session, not known to have ended, in
  the instance the config named `instance` (F-888, `CodingAgentFramework.Backgrounds.running/3`,
  which says each field), oldest first: each with the subagent that started it and its pid. Each
  change is cued on `backgrounds` (`subscribe/2`). A command whose start was not heard has no row
  until a `Stop` lists it, so no rows does not mean that none runs. `Operator.stop_background/4` ends one:
  `cancels_run` says before it whether a `caf-run` run ends too, and `stop` where a stop is.
  `Operator.keep_background/5` keeps one until a time. A main session's row with `named` at 2 or more
  was named twice: no message tells the operator so, only this row and its cue. One with `run`
  `"open"` waits for a run or its job, and is not named meanwhile (F-918).
  Answers `{:ok, rows}`, `{:refused, :no_instance}`, or `{:unknown, reason}`.

      {:ok, [%{agent: "app-main", task: "b12", command: "mix test", owner: "a3f", pid: 4242}]} =
        CodingAgentFramework.background_commands("a", "app-main")
  """
  @spec background_commands(String.t(), String.t() | nil) ::
          {:ok, [map]} | {:refused, term} | {:unknown, term}
  def background_commands(instance, agent \\ nil) do
    with {:ok, backgrounds} <- part(instance, :backgrounds),
         do: Backgrounds.running(backgrounds, agent)
  end

  @doc """
  What `agent`, or every agent, waits for in the instance the config named `instance` (F-888,
  `CodingAgentFramework.Waits.list/3`), oldest first. `on` is what it waits on, `note` the agent's
  own words, `asked_at` and `until` ms, and `last_read` what the last read said and when, or nil.
  Each change is cued on `waits` (`subscribe/2`), but a read that finds a wait still open is not.
  `Operator.cancel_wait/2` ends one. Answers `{:ok, rows}`, `{:refused, reason}` or
  `{:unknown, reason}`.

      CodingAgentFramework.waits("a", "app-main")
      #=> {:ok, [%{id: 7, agent: "app-main", on: %{"job" => "job-5f"}, note: "then land it",
      #     asked_at: 1_795_251_600_000, until: 1_795_255_200_000,
      #     last_read: %{at: 1_795_251_630_000, said: "open"}}]}
  """
  @spec waits(String.t(), String.t() | nil) :: {:ok, [map]} | {:refused, term} | {:unknown, term}
  def waits(instance, agent \\ nil) do
    with {:ok, waits} <- part(instance, :waits), do: Waits.list(waits, agent)
  end

  @doc """
  The tool calls Claude Code's permission check refused in the instance the config named
  `instance` (F-381, `CodingAgentFramework.Refusals`, its module doc says each field), newest
  first: a `deny` rule's, a refusing mode's and the auto mode classifier's, never the
  framework's own deny. `filter`: `limit:` (1 to 200, 50 by default) and `agent:` (that
  agent's). Each one added is cued on `refusals:<host>` (`subscribe/2`). Answers `{:ok, rows}`,
  `{:refused, :no_instance}`, `{:refused, {:bad, key}}`, or `{:unknown, reason}`.

      {:ok, [%{refusal_id: id, agent: "app-unit", tool_name: "Bash", kind: "permission-rule"}]} =
        CodingAgentFramework.refusals("a", agent: "app-unit", limit: 20)
  """
  @spec refusals(String.t(), keyword) ::
          {:ok, [Refusals.row()]} | {:refused, term} | {:unknown, term}
  def refusals(instance, filter \\ []) do
    with {:ok, refusals} <- part(instance, :refusals), do: Refusals.read(refusals, filter)
  end

  @doc """
  The rules the operator's allows wrote in the instance the config named `instance` (F-385,
  `CodingAgentFramework.Refusals.allowed/3`), newest first: each with its `rule_id`, agent,
  session, rule text, the refusal it came from, who wrote it and when, its allow's `state`, and
  `removed` (nil, or `%{by, at, state}`, `by` `framework` when its agent ended). `opts`:
  `limit:` (1 to 200, 50 by default) and `agent:`. The allow and its removal are the
  operator's acts, `CodingAgentFramework.Operator.allow_action/3` and `remove_allowed/2`.

      {:ok, [%{rule_id: 3, rule: "Bash(mix test --only unit)", removed: nil}]} =
        CodingAgentFramework.allowed_actions("a", agent: "app-unit")
  """
  @spec allowed_actions(String.t(), keyword) :: {:ok, [map]} | {:refused, term} | {:unknown, term}
  def allowed_actions(instance, opts \\ []) do
    with {:ok, refusals} <- part(instance, :refusals), do: Refusals.allowed(refusals, opts)
  end

  @doc """
  Sets open prompt `id` aside for `who`, a person, in the instance the config named
  `instance` (`Prompts.hide/3`): it stays open and answerable, `prompts/2` shows it `hidden:
  %{by, at}`, and `prompts(instance, hidden: false)` leaves it out. Cued on `prompts`. Answers
  `{:ok, %{by, at}}`, `{:refused, :no_instance}`, or as `Prompts.hide/3` does.

      {:ok, %{by: "sam"}} = CodingAgentFramework.hide("a", "ask:12", "sam")
  """
  @spec hide(String.t(), String.t(), String.t()) ::
          {:ok, map} | {:refused, term} | {:unknown, term}
  def hide(instance, id, who) do
    with {:ok, prompts} <- part(instance, :prompts), do: Prompts.hide(prompts, id, who)
  end

  @doc """
  Brings hidden prompt `id` back, for `who` (`Prompts.unhide/3`). Answers `{:ok, nil}`,
  `{:refused, :not_hidden}`, `{:refused, :no_instance}`, or as `Prompts.unhide/3` does.

      {:ok, nil} = CodingAgentFramework.unhide("a", "ask:12", "sam")
  """
  @spec unhide(String.t(), String.t(), String.t()) ::
          {:ok, nil} | {:refused, term} | {:unknown, term}
  def unhide(instance, id, who) do
    with {:ok, prompts} <- part(instance, :prompts), do: Prompts.unhide(prompts, id, who)
  end

  @doc """
  The link to each host with a node (F-891), by name, in the instance the config named `instance`;
  `[]` when no host has one. Each change is cued on `links`. A row is `%{host, state, heard, link,
  dial}`:

  - `state`: of the processes here, `:starting`, `:running`, or `{:ended, last, at}` with what ended
    last and when. An ended one stays down until `start_host_link/3`, and has nil for the rest.
  - `heard`: `{:ok, %{state: :heard | :unheard, since: ms, …}}`, whether the node there answers
    (`Link.Heard.read/1`). It reads `:unheard` once 15 s passed without it.
  - `link`: the link's own state and how many orders wait for the host (`Link.status/1`), or
    `{:refused, {:sqlite, :busy}}` while the store does not open.
  - `dial`: the ssh, and as `last` why the last one ended (`Link.Carrier.status/1`).

  So show `state` with `heard`: processes that run say nothing of the host. A link whose state is
  `{:stuck, n, reason}` is heard and takes no fact from the host, until a newer build of the
  instance takes that one or a person passes over it (`pass_fact/4`). For a host that a person removed,
  `heard`, `link` and `dial` each read `:removed`, and nothing dials it. Answers `{:refused,
  :no_instance}` when none runs.

      {:ok, [%{host: "mac", state: :running, heard: {:ok, %{state: :unheard, since: _}},
               dial: {:ok, %{last: _why}}}]} = CodingAgentFramework.host_links("a")
  """
  @spec host_links(String.t()) ::
          {:ok, [HostLinks.row()]} | {:refused, term} | {:unknown, term}
  def host_links(instance) do
    with {:ok, c} <- config(instance) do
      if HostLinks.hosts(c.hosts) == [],
        do: {:ok, []},
        else: with({:ok, links} <- tree_part(instance, :links), do: HostLinks.read(links))
    end
  end

  @doc """
  Starts the processes of `host`'s link again, for `who`, a person, after they ended more often than
  the config's `restarts` allow (F-891). They have a new budget, and what waits for the host is in
  the store. The act is a row of `Acts`, `start_link` on `host:<host>`. A `restarts` prompt asks for
  the same (F-958), and closes once the host runs, whichever of the two started it.

  `{:ok, :running}` says that the processes run, and not that the host is heard: `host_links/1` says
  that. It is refused with `:unknown_host`, `:no_node` for a host whose entry names none, `:running`
  or `:starting`, `{:claimed, by}` while another start of it is under way, `{:ended, last, at}` when
  they could not start, or `:no_instance`. After an `{:unknown, reason}` read `host_links/1`.

      {:ok, :running} = CodingAgentFramework.start_host_link("a", "mac", "sam")
  """
  @spec start_host_link(String.t(), String.t(), String.t()) ::
          {:ok, :running} | {:refused, term} | {:unknown, term}
  def start_host_link(instance, host, who) when is_binary(host) and is_binary(who) do
    with {:ok, links} <- linked(instance, host),
         {:ok, acts} <- tree_part(instance, :acts),
         do: HostLinks.start(links, acts, host, :now, who)
  end

  @doc """
  The fact that the link to `host` is stuck at, or nil (F-925): `%{node, n, row, reason, at}`. `row` is
  the whole fact as the node sent it, so it may hold an agent's report. `reason` is why the instance
  refused it. Read it before `pass_fact/4`.

      {:ok, %{n: 7, reason: {:not_ordered, "app-unit", 1}, row: %{"kind" => "gone"}} = fact} =
        CodingAgentFramework.refused_fact("a", "mac")
  """
  @spec refused_fact(String.t(), String.t()) ::
          {:ok, map | nil} | {:refused, term} | {:unknown, term}
  def refused_fact(instance, host) when is_binary(host),
    do: with({:ok, links} <- linked(instance, host), do: HostLinks.ask(links, host, &Link.held/1))

  @doc """
  Passes over `fact`, the one that the link to `host` is stuck at, for `who`, a person (F-925). `fact`
  is what `refused_fact/2` answered, and its `node` and `n` say which one it is: a node that lost
  its store numbers from 1 again.

  The fact is never applied. It is kept whole (`passed_facts/3`), and the ones behind it come after
  the next connection. What it said is not known here, and the instance says so:

  - an order it was about has the outcome `unknown`;
  - an `asked` and an `allow_unknown` are prompts with what can be read of them (`prompts/2`), and an
    `over` leaves its prompt open;
  - any other fact of an agent makes that agent read as `lost`, with its last state beside it, until
    the node tells its next state;
  - a fact of a login makes that login read as `unknown`.

  Nothing is started, ended or sent again for it, and none of it holds up a later order. The act is
  what `passed_facts/3` reads, written in the same transaction, and no row of `Acts`: that table has
  one writer, which is another process. Asked again for the same fact, it answers the same and writes
  no second act. Refused with `:not_stuck`, with `{:stuck_at, %{node, n}}` when it is another fact
  now, or as `start_host_link/3` refuses a host.

      {:ok, 7} = CodingAgentFramework.pass_fact("a", "mac", fact, "sam")
  """
  @spec pass_fact(String.t(), String.t(), map, String.t()) ::
          {:ok, pos_integer} | {:refused, term} | {:unknown, term}
  def pass_fact(instance, host, %{node: _, n: _} = fact, who)
      when is_binary(host) and is_binary(who) do
    with {:ok, links} <- linked(instance, host),
         do: HostLinks.ask(links, host, &Link.pass(&1, fact, who))
  end

  @doc """
  The newest `limit` facts of `host` that a person passed over, newest first (F-925), each with `who`,
  `at`, the `reason` it was refused for, the whole `fact`, and `reads`, what the instance's rows said
  right after (`CodingAgentFramework.Link.passed/2`).
  A report among them reached no agent.

      {:ok, [%{n: 7, who: "sam", kind: "gone"}]} = CodingAgentFramework.passed_facts("a", "mac", 20)
  """
  @spec passed_facts(String.t(), String.t(), pos_integer) ::
          {:ok, [map]} | {:refused, term} | {:unknown, term}
  def passed_facts(instance, host, limit) when is_binary(host) and is_integer(limit) do
    with {:ok, links} <- linked(instance, host),
         do: HostLinks.ask(links, host, &Link.passed(&1, limit))
  end

  @doc """
  What `who`, a person, does about start `id` of an agent on another host (F-891). `symptoms/2` names the start in its
  `evidence`. `act` is one of:

  - `:ask_again`: the host is asked once more, for a `host_work`;
  - `{:choose, %{told: commit, fetched: commit, take: commit}}`: which commit is the end, where the branch moved after
    its end was told. The answer has the `end`, the `other` one and how many commits are only in that. Git runs for it,
    in the caller, for up to five minutes a step;
  - `:seen`: a `host_tree_gone` was read;
  - `:word`: they looked on the host, and nothing of the agent runs there (`HostSeats.word/2`);
  - `:give_up`: the start is given up, and its seat and its branch are free. Nothing on the host is deleted. On a
    removed host the answer names the commit that was `told` and the newest one that was `fetched`.

  Else the answer is `{:ok, :done}`. The refusals are those of `CodingAgentFramework.HostSeats.Acts`. The act is a row of
  `Acts` on `host:<host>`. An agent is ended by the tool `end`, on every host.

      {:ok, :done} = CodingAgentFramework.host_start("a", 7, :ask_again, "sam")
  """
  @spec host_start(String.t(), pos_integer, HostActs.act(), String.t()) ::
          {:ok, :done | map} | {:refused, term} | {:unknown, term}
  def host_start(instance, id, act, who) when is_integer(id) and is_binary(who),
    do: with({:ok, on} <- host_parts(instance), do: HostActs.start(on, id, act, who))

  @doc """
  What a removal of `host` would close now (F-891): the `starts` that are not over, the agents that have `seats`, and
  the `orders` with no outcome. A person reads it before `remove_host/4`.

      {:ok, %{starts: [%{id: 7}], seats: ["app-unit"], orders: []}} = CodingAgentFramework.host_removal("a", "mac")
  """
  @spec host_removal(String.t(), String.t()) ::
          {:ok, HostSeats.Removals.closes()} | {:refused, term} | {:unknown, term}
  def host_removal(instance, host) when is_binary(host),
    do: with({:ok, on} <- host_parts(instance), do: HostActs.removal(on, host))

  @doc """
  `who`, a person, removes a host that does not come back (F-891, `CodingAgentFramework.HostSeats.Removals`). `counts` are
  the numbers of what `host_removal/2` answered. When one of them is another by then, it is refused with what there is
  now, `{:changed, closes}`, and nothing has changed.

  Nothing on the host is called or deleted, so its agents may still run there: `removed_hosts/1` names them. After an
  `{:unknown, reason}`, that list says whether it was done.

      {:ok, closes} = CodingAgentFramework.host_removal("a", "mac")
      counts = Map.new(closes, fn {kind, items} -> {kind, length(items)} end)
      {:ok, ^closes} = CodingAgentFramework.remove_host("a", "mac", counts, "sam")
  """
  @spec remove_host(String.t(), String.t(), HostSeats.Removals.counts(), String.t()) ::
          {:ok, HostSeats.Removals.closes()} | {:refused, term} | {:unknown, term}
  def remove_host(instance, host, counts, who) when is_binary(host) and is_binary(who),
    do: with({:ok, on} <- host_parts(instance), do: HostActs.remove(on, host, counts, who))

  @doc """
  `who`, a person, takes a removed host back (F-891). Each agent that may still run there gets a new end, `ends`, and
  the host takes no start until each is over. Those in `word` wait for `host_start/4` with `:word`.

      {:ok, %{ends: ["app-unit"], word: []}} = CodingAgentFramework.take_back_host("a", "mac", "sam")
  """
  @spec take_back_host(String.t(), String.t(), String.t()) ::
          {:ok, %{ends: [String.t()], word: [String.t()]}} | {:refused, term} | {:unknown, term}
  def take_back_host(instance, host, who) when is_binary(host) and is_binary(who),
    do: with({:ok, on} <- host_parts(instance), do: HostActs.take_back(on, host, who))

  @doc """
  The removed hosts whose list no person has closed, the oldest first, each with the agents that may still run there
  (F-891, `CodingAgentFramework.HostSeats.Removals.list/1`). A host that has left the config is among them.

      {:ok, [%{host: "mac", who: "sam", noted: [%{agent: "app-unit"}]}]} = CodingAgentFramework.removed_hosts("a")
  """
  @spec removed_hosts(String.t()) :: {:ok, [map]} | {:refused, term}
  def removed_hosts(instance),
    do: with({:ok, c} <- config(instance), do: HostActs.removed(Config.path(c, Places.caf_db())))

  @doc """
  `who`, a person, has read the list of the removed `host`, so `removed_hosts/1` shows it no more. Its agents stay
  noted. Refused `:not_shown` when no such list is open.

      {:ok, :done} = CodingAgentFramework.close_removed_host("a", "mac", "sam")
  """
  @spec close_removed_host(String.t(), String.t(), String.t()) ::
          {:ok, :done} | {:refused, term} | {:unknown, term}
  def close_removed_host(instance, host, who) when is_binary(host) and is_binary(who),
    do: with({:ok, on} <- host_parts(instance), do: HostActs.close(on, host, who))

  # `links` and `moves` are there only while a host of the config has a node.
  defp host_parts(instance) do
    with {:ok, c} <- config(instance),
         {:ok, acts} <- tree_part(instance, :acts),
         {:ok, cues} <- tree_part(instance, :cues) do
      on = %{
        path: Config.path(c, Places.caf_db()),
        acts: acts,
        cues: cues,
        links: nil,
        moves: nil
      }

      if HostLinks.hosts(c.hosts) == [] do
        {:ok, on}
      else
        with {:ok, links} <- tree_part(instance, :links),
             {:ok, moves} <- tree_part(instance, :host_moves),
             do: {:ok, %{on | links: links, moves: moves}}
      end
    end
  end

  defp linked(instance, host) do
    with {:ok, c} <- config(instance),
         :ok <- noded(c.hosts, host),
         do: tree_part(instance, :links)
  end

  defp noded(hosts, host) do
    case hosts do
      %{^host => %{node: _}} -> :ok
      %{^host => _} -> {:refused, :no_node}
      _ -> {:refused, :unknown_host}
    end
  end

  @doc """
  The symptoms the `Watch` keeps in the instance the config named `instance` (F-182,
  `CodingAgentFramework.Watch`), oldest first: each `%{kind, target, state, since, evidence,
  status, remedy, reason, …}`, its status `open`, `asked` (a `remedy` prompt waits on a person),
  `answered` or `passed`. `filter` narrows them: `kind:`, `target:`, `source:`, `status:`, each a
  value or a list. Each write is cued on `watch`. Answers `{:ok, symptoms}`, `{:refused,
  :no_instance}`, `{:refused, {:bad, :filter}}`, or `{:unknown, reason}`.

      {:ok, [%{kind: "lost_viewer", target: "app-main", status: "asked"}]} =
        CodingAgentFramework.symptoms("a", status: ["open", "asked"])
  """
  @spec symptoms(String.t(), keyword) :: {:ok, [map]} | {:refused, term} | {:unknown, term}
  def symptoms(instance, filter \\ []) do
    with {:ok, watch} <- part(instance, :watch), do: Watch.read(watch, filter)
  end

  @doc """
  The accounts at a usage limit now in the instance the config named `instance`, from the
  `Watch`'s symptom `limited` (F-193, `Watch.limited/2`): one reading per account, its window,
  its reset (Unix seconds) and its agents, each with how long it has waited (ms). Each write is
  cued on `watch`. Answers `{:ok, readings}`, `{:refused, :no_instance}`, or `{:unknown, reason}`.

      {:ok, [%{account: "work", window: "five_hour", until: 1_800_000_000,
               agents: [%{agent: "app-unit", waited: 540_000}]}]} =
        CodingAgentFramework.limited("a")
  """
  @spec limited(String.t()) :: {:ok, [map]} | {:refused, term} | {:unknown, term}
  def limited(instance) do
    with {:ok, watch} <- part(instance, :watch), do: Watch.limited(watch)
  end

  @doc """
  The healer's allow-list in the instance the config named `instance`, and the operator's acts
  on it (`Watch.remedies/3`): `:list`, `{:approve, kind, who}` (the only widening) or
  `{:revoke, kind, who}`.

      {:ok, %{"lost_viewer" => %{remedy: "reopen", cap: 10, allowed: true}}} =
        CodingAgentFramework.remedies("a", :list)
  """
  @spec remedies(String.t(), term) :: {:ok, term} | {:refused, term} | {:unknown, term}
  def remedies(instance, request) do
    with {:ok, watch} <- part(instance, :watch) do
      case request do
        {:drop, _, _} -> {:refused, {:bad, :request}}
        request -> Watch.remedies(watch, request)
      end
    end
  end

  @doc """
  Subscribes `subscriber` to what agent `agent`'s pane shows it doing, in the instance the
  config named `instance` (F-750, F-768): a `pane.activity` event at the first read after the
  watch, then at each change, as `PaneWatch` says. For an app's open chat; it is lossy. Its
  `compacting` is the soonest sign of a compaction (F-884). The
  tree's `PaneWatch` reads the agent's row for the release its running session started with,
  so an agent unknown, ended or not running reads `state: :unreadable, why: "not_located"`.

  Answers as `PaneWatch.watch/3` does (`{:ok, pid}`, the `PaneWatch` that holds the
  subscription, also when it already did), `{:refused, :no_instance}`, or `{:unknown, {:no_part,
  :pane_watch}}`, also for a tree with `agents: false`, which starts no `PaneWatch`.

  The `PaneWatch` keeps its subscriptions in memory, so its restart drops them. A subscriber
  monitors `pid`, as it monitors the tree `subscribe/2` answers, and at its `:DOWN` calls
  `watch_pane/3` again. The new `PaneWatch` may not be up yet, so that call may answer
  `{:unknown, _}`: the subscriber tries again after a short wait of its own. caf does not retry.

      {:ok, watch} = CodingAgentFramework.watch_pane("a", "app-main")
      ref = Process.monitor(watch)
      receive do
        %{event: "pane.activity", agent: "app-main", state: state} -> state
        {:DOWN, ^ref, :process, ^watch, _} -> :watch_again
      end
      #=> :working
  """
  @spec watch_pane(String.t(), String.t(), pid) ::
          {:ok, pid} | {:refused, term} | {:unknown, term}
  def watch_pane(instance, agent, subscriber \\ self())
      when is_binary(agent) and is_pid(subscriber) do
    with {:ok, watch} <- part(instance, :pane_watch),
         do: PaneWatch.watch(watch, agent, subscriber)
  end

  @doc """
  Ends `subscriber`'s watch of agent `agent`'s pane (`watch_pane/3`). Answers as
  `PaneWatch.unwatch/3` does (`{:ok, :unwatched}`, also when none was), `{:refused,
  :no_instance}`, or `{:unknown, {:no_part, :pane_watch}}`.
  """
  @spec unwatch_pane(String.t(), String.t(), pid) ::
          {:ok, :unwatched} | {:refused, term} | {:unknown, term}
  def unwatch_pane(instance, agent, subscriber \\ self())
      when is_binary(agent) and is_pid(subscriber) do
    with {:ok, watch} <- part(instance, :pane_watch),
         do: PaneWatch.unwatch(watch, agent, subscriber)
  end

  defp cues(instance), do: part(instance, :cues)

  # A part the tree registered in the instance's own `Registry` (`Cues`, `Prompts`, `Watch`).
  defp part(instance, key) do
    with {:ok, name} <- registry(instance) do
      case Elixir.Registry.lookup(name, key) do
        [{pid, _}] -> {:ok, pid}
        [] -> {:unknown, {:no_part, key}}
      end
    end
  rescue
    # The registry ended between the two looks.
    ArgumentError -> {:refused, :no_instance}
  end

  # The tree's supervisor, as the `Registry` it started keeps it.
  defp tree(instance) do
    with {:ok, name} <- registry(instance) do
      case Elixir.Registry.meta(name, :tree) do
        {:ok, pid} -> {:ok, pid}
        :error -> {:unknown, :no_tree}
      end
    end
  rescue
    ArgumentError -> {:refused, :no_instance}
  end

  # Two instances of one name in one app would share a name to find them by. A tree just killed
  # still holds its name while its `Registry` exits, so a parent's restart at once would be
  # refused and spend its budget (F-195): the start waits for that `Registry` to end, up to the
  # config's `restart_wait`. Its home's holder and keeper (`Home.Lock`) are waited for the same
  # way, within the same bound: a tree killed whole gives its home back only as they end (F-215,
  # F-423).
  defp unique(c) do
    until = System.monotonic_time(:millisecond) + c.restart_wait
    registry = with {:ok, name} <- registry(c.instance), do: Process.whereis(name)

    case Enum.find([registry | Home.Lock.whereis(c.instance)], &(ended(&1, until) != :ok)) do
      nil -> :ok
      _running -> {:refused, {:instance_running, c.instance}}
    end
  end

  defp ended(pid, until) when is_pid(pid) do
    ref = Process.monitor(pid)

    receive do
      {:DOWN, ^ref, :process, _, _} -> :ok
    after
      max(until - System.monotonic_time(:millisecond), 0) ->
        Process.demonitor(ref, [:flush])
        :running
    end
  end

  defp ended(_none, _until), do: :ok

  @doc """
  What each part it starts reads, as the part declares it: the declarations it hands `Cues`,
  and all the routing it does.
  """
  @spec reads() :: [{atom, Cues.declaration()}]
  def reads do
    [
      sessions: Sessions.reads(),
      usage: Usage.reads(),
      recoveries: Recoveries.reads(),
      tracker: Tracker.reads(),
      mailbox: Mailbox.reads(),
      delegates: Delegates.reads(),
      feed_agents: Feeds.reads(),
      mover: Mover.reads(),
      scheduler: Scheduler.reads(),
      mains: Mains.reads(),
      absent_mains: AbsentMains.reads(),
      limits: Limits.reads(),
      stuck_backgrounds: StuckBackgrounds.reads(),
      hooks_silent: HooksSilent.reads(),
      stuck_links: StuckLinks.reads(),
      host_caller: MCP.HostCaller.reads(),
      host_asker: Runs.HostAsker.reads(),
      host_reports: Delegates.HostReports.reads(),
      host_moves: HostSeats.Moves.reads(),
      interventions: Interventions.reads(),
      login_events: LoginEvents.reads(),
      login_facts: Logins.Facts.reads(),
      orders: Sessions.Node.reads(),
      node_prompts: Prompts.Node.reads(),
      node_ends: Recoveries.Ends.reads(),
      backgrounds: Backgrounds.reads(),
      runs_results: Runs.Results.reads(),
      runs_weights: Runs.Weights.reads(),
      waits: %{topics: Waits.Kinds.topics(), cue: &Waits.cue/2},
      prompts: Prompts.reads(),
      refusals: Refusals.reads(),
      once_ends: Refusals.OnceEnds.reads(),
      ends: Ends.reads(),
      records: Records.reads(),
      handover: Handover.reads(),
      node_build: Builder.reads(),
      settings: Settings.reads(),
      reconnects: Reconnects.reads()
    ]
  end

  @doc """
  What each part it starts writes, as the part declares it (`writes/0`): the topics of the
  cues the parts send, which an app may subscribe to beside the ones they read.
  """
  @spec writes() :: [{atom, [String.t()]}]
  def writes do
    [
      acts: Acts.writes(),
      usage: Usage.writes(),
      stream: Stream.writes(),
      intake: Intake.writes(),
      sampler: TmuxSampler.writes(),
      registry: Registry.writes(),
      transcripts: Transcripts.writes(),
      sessions: Sessions.writes(),
      scheduler: Scheduler.writes(),
      mailbox: Mailbox.writes(),
      delegates: Delegates.writes(),
      mains: Mains.writes(),
      copies: Copies.writes(),
      jobs: Jobs.writes(),
      services: Services.writes(),
      prompts: Prompts.writes(),
      refusals: Refusals.writes(),
      backgrounds: Backgrounds.writes(),
      waits: Waits.writes(),
      runs_follow: Runs.Follow.writes(),
      watch: Watch.writes(),
      tracker: Tracker.writes(),
      logins: Logins.writes(),
      records: Records.writes(),
      handover: Handover.writes(),
      settings: Settings.writes(),
      links: HostLinks.writes()
    ]
  end

  @impl true
  def init(w) do
    tab = :ets.new(__MODULE__, [:public, read_concurrency: true])
    notify = Cues.notify(fn -> lookup(tab, :cues) end, writes(), w.c.undeclared_cues)
    # The app's subscriptions, owned by this supervisor so a restarted `Cues` keeps them.
    w = Map.put(w, :subscriptions, :ets.new(Cues, [:public]))
    # Which hosts are heard, owned by this supervisor so it outlives each host's processes.
    w = Map.put(w, :heard, Link.Heard.table())

    # A tree that runs no agent starts only what a lease needs (`Config.agentless/0`), with each
    # pool host's beat beside `Hosts`.
    # `children/2` chose a node's parts itself.
    started = fn key -> w.c.agents or key in Config.agentless() or match?({:beat, _}, key) end

    children =
      for {key, build} <- beats(children(w, notify), w.c),
          started.(key),
          do: %{
            id: key,
            start: {__MODULE__, :start_part, [tab, key, build, w.c]},
            shutdown: shutdown(w.c, key)
          }

    # The home's holder, which took the home before this tree started, and its keeper: first, so
    # they stop last, and the tree ends when either does, since the home is no longer held
    # (F-215). The keeper is first of all, so the tree ends after it has closed the lock's
    # connection, whichever process was killed (F-423).
    keeper = %{
      id: :home_keeper,
      start: {Home.Lock, :adopt_keeper, [w.lock]},
      restart: :temporary,
      significant: true
    }

    home = %{
      id: :home,
      start: {Home.Lock, :adopt, [w.lock]},
      restart: :temporary,
      significant: true
    }

    %{max_restarts: n, max_seconds: s} = w.c.restarts

    Supervisor.init([keeper, home | children],
      strategy: :rest_for_one,
      max_restarts: n,
      max_seconds: s,
      auto_shutdown: :any_significant
    )
  end

  @doc false
  # Runs in the supervisor: `build` gets the current process of each part started before it,
  # and the config's `parts` for this key go over its wiring. A build that cannot be made
  # (an extension that refuses now) fails the start with its refusal.
  #
  # A part whose start takes longer than the config's `slow_start` ms is logged, its build and
  # its `start_link` timed apart, since a build can call other parts (F-856).
  def start_part(tab, key, build, c) do
    {built, build_us} = timed(fn -> build.(&lookup(tab, &1)) end)

    case built do
      {:refused, _} = refused ->
        slow_start(c, key, build_us, 0)
        {:error, refused}

      {module, opts} ->
        {started, start_us} = timed(fn -> module.start_link(part_options(c, key, opts)) end)
        slow_start(c, key, build_us, start_us)

        with {:ok, pid} <- started do
          :ets.insert(tab, {key, pid})
          Cues.started(lookup(tab, :cues), key, pid)
          watch(tab, key, pid)
          {:ok, pid}
        end
    end
  end

  defp timed(fun) do
    began = System.monotonic_time(:microsecond)
    result = fun.()
    {result, System.monotonic_time(:microsecond) - began}
  end

  defp slow_start(c, key, build, start) do
    if build + start > c.slow_start * 1_000 do
      Logger.warning(
        "caf: part #{inspect(key)} took #{div(build + start, 1_000)} ms to start: " <>
          "build #{div(build, 1_000)} ms, start_link #{div(start, 1_000)} ms"
      )
    end
  end

  # A listener's `parts` options are the tree's to read, not Bandit's (`listener/3`); every
  # other part takes its own over its wiring.
  defp part_options(_c, key, opts) when key in @listeners, do: opts
  defp part_options(c, key, opts), do: Config.options(c, key, opts)

  # A listener on 127.0.0.1 (F-314): at a stop it ends its open connections, a held hook's
  # among them, within its `shutdown_timeout`, and the child's own bound sits above it, so the
  # server ends them itself before its supervisor would kill it. With the app's own socket
  # (`parts`' `fd`, F-413) it listens on that socket instead, which the app keeps open across a
  # restart of its node; `:gen_tcp` takes an fd only with port 0 and no `ip`.
  #
  # Every client of the listeners (the hooks, curl, the MCP config) speaks HTTP/1. With HTTP/2
  # off, Bandit closes a connection that opens with the HTTP/2 preface, so no HPACK decoder
  # runs on bytes from a peer that has not yet shown its secret or token (F-625).
  defp listener(c, key, opts) do
    tcp = [shutdown_timeout: listener_timeout(c, key)]
    opts = opts ++ [http_2_options: [enabled: false]]

    case listener_fd(c, key) do
      {:ok, nil} ->
        {Bandit, opts ++ [ip: @local, startup_log: false, thousand_island_options: tcp]}

      {:ok, fd} ->
        tcp = tcp ++ [transport_options: [fd: fd]]
        opts = Keyword.put(opts, :port, 0)
        {Bandit, opts ++ [startup_log: false, thousand_island_options: tcp]}

      refused ->
        refused
    end
  end

  # The socket `parts` gives listener `key`, or nil, once it is read to be 127.0.0.1 on the
  # port the hooks and the MCP config point at. The framework does not choose an inherited
  # socket's address, so it reads it here: in the child's build, before Bandit opens the socket
  # and before any acceptor runs, at the first start and at each restart alike (F-413). The
  # socket it opens to read is closed after, which leaves the fd open.
  defp listener_fd(c, key) do
    with fd when fd != nil <- Config.options(c, key, [])[:fd],
         {:ok, socket} <- fd_socket(key, fd) do
      at = :inet.sockname(socket)
      :gen_tcp.close(socket)
      advertised = Map.fetch!(c.ports, listener_port(key))

      case at do
        {:ok, {@local, ^advertised}} -> {:ok, fd}
        {:ok, other} -> {:refused, {:fd_not_loopback, key, other}}
        {:error, why} -> {:refused, {:fd_unusable, key, why}}
      end
    else
      nil -> {:ok, nil}
      refused -> refused
    end
  end

  defp fd_socket(key, fd) do
    case :gen_tcp.listen(0, fd: fd, active: false) do
      {:ok, socket} -> {:ok, socket}
      {:error, why} -> {:refused, {:fd_unusable, key, why}}
    end
  end

  defp listener_port(:intake_http), do: :intake
  defp listener_port(:mcp_http), do: :mcp

  # Each listener's socket read before the tree starts, so an fd that is not 127.0.0.1 on its
  # port refuses the start by name with nothing started.
  defp listener_fds(%Config{agents: false}), do: :ok

  defp listener_fds(c) do
    Enum.find_value(@listeners, :ok, fn key ->
      case listener_fd(c, key) do
        {:ok, _} -> nil
        refused -> refused
      end
    end)
  end

  defp listener_timeout(c, key),
    do: Config.options(c, key, shutdown_timeout: @listener_timeout)[:shutdown_timeout]

  defp shutdown(c, key) when key in @listeners, do: listener_timeout(c, key) + @listener_margin

  # The drain's call waits its `timeout` and `Intake`'s call margin past it, so the child's
  # bound sits above both.
  defp shutdown(c, key) when key in [:intake_drain, :scheduler_drain, :runs_drain],
    do: drain_timeout(c) + 5_000 + @listener_margin

  # It ends an ssh for each host.
  defp shutdown(_c, :links), do: Map.fetch!(Link.Hosts.child_spec([]), :shutdown)

  defp shutdown(_c, _key), do: 5_000

  # One bound for a stop's drains, the hooks', the queue's (F-340) and the remote runs' (F-354):
  # the config's `intake_drain` `timeout`.
  defp drain_timeout(c), do: Config.options(c, :intake_drain, timeout: @drain_timeout)[:timeout]

  # The pool hosts' beats, on a connection of the `Scheduler`'s own to `Hosts`' file, so its
  # pool grant (F-370) never waits on `Hosts`, which starts after it. None without a pool host.
  defp pool_beats(c) do
    with [_ | _] <- Hosts.pool_hosts(c.hosts),
         dir = Config.path(c, "parts/hosts"),
         :ok <- File.mkdir_p(dir) do
      Hosts.Beats.open(Path.join(dir, "beats.db"))
    else
      [] -> {:ok, nil}
      {:error, reason} -> {:refused, {:dir, reason}}
    end
  end

  # The `Scheduler`'s pool (F-370): its hosts, their beats and a heavy entry's history, each
  # read on a connection of its own; a read that fails is no beat, never a crash.
  defp pool(%{beats: nil}), do: []

  defp pool(%{c: c, beats: beats, jobs_work: work} = w) do
    {:ok, p} = Hosts.pool(c.pool)

    hosts = Hosts.pool_hosts(c.hosts)
    read = fn -> read_beats(beats) end
    history = &Jobs.Work.history(work, &1)
    has = Hosts.pool_has(c.hosts)
    pool = [hosts: hosts, beats: read, history: history, has: has]
    pool = pool ++ [lost: p.lost, interval: p.interval, whole_after: p.whole_after]
    # F-820: each pool host's most runs at once, from its entry's `runs:`.
    pool = pool ++ [runs: Hosts.pool_runs(c.hosts)]

    # A wrapper on a host that is not heard would not hear of its grant (F-891). It reads a table alone.
    pool = pool ++ [links: fn -> Enum.filter(HostLinks.hosts(c.hosts), &heard?(w, &1)) end]
    # F-621: each member's quiet windows, the workstation's too, by the zones `tz` holds.
    pool = pool ++ [quiet: quiet(c), time_zone_database: Config.time_zone_database()]
    [pool: pool ++ [workstation: member(c)]]
  end

  defp quiet(%{workstation_pool: %{quiet: windows}} = c),
    do: Map.put(Hosts.pool_quiet(c.hosts), c.workstation, windows)

  defp quiet(c), do: Hosts.pool_quiet(c.hosts)

  # F-619: the workstation as a pool member: what this machine offers a run, read once at the
  # start, and the units a grant here takes, a local heavy run's.
  defp member(%{workstation_pool: nil}), do: nil

  defp member(%{workstation_pool: ws} = c) do
    %{
      os: os_name(:os.type()),
      cores: System.schedulers_online(),
      mem: total_memory(),
      has: Map.get(ws, :has, []),
      units: c.job_lease.heavy,
      other_hosts: Map.get(ws, :other_hosts, false)
    }
  end

  defp os_name({:unix, :darwin}), do: "darwin"
  defp os_name({:unix, :linux}), do: "linux"
  defp os_name({_family, name}), do: Atom.to_string(name)

  # Its memory in bytes, `MemTotal` of `/proc/meminfo`; where there is none (macOS), 0, so a
  # run that declares memory is not granted here (F-619's new-3).
  defp total_memory do
    with {:ok, text} <- File.read("/proc/meminfo"),
         [_, kb] <- Regex.run(~r/^MemTotal:\s+(\d+) kB$/m, text) do
      String.to_integer(kb) * 1024
    else
      _ -> 0
    end
  end

  # A pool job whose start and timeout outlast the pool's `lost` is refused (F-387).
  defp jobs_pool(%{beats: nil}), do: []

  defp jobs_pool(%{c: c}) do
    {:ok, p} = Hosts.pool(c.pool)
    [pool_lost: p.lost]
  end

  # A pool run's job, with `Jobs`' 5 s start bound, fits within the pool's `lost`, so it is not
  # refused `too_long_for_pool` (F-388): the plug's remote timeout, or less on a short `lost`.
  # A run's waiter told of its rerun or its end (F-456), once per run and event. An agent the
  # tree does not hold any more is never told, so its refusal ends the telling too.
  defp tell_run(mailbox, %{run: run, agent: agent, what: what, line: line})
       when is_binary(agent) do
    text = "caf-run #{run}: #{what}, #{line}"
    # After a rerun the waiter still waits for the end, so it is news (F-1033).
    wake = what != :rerun || :news
    opts = [key: "run:#{run}:#{what}", kind: :notice, wake: wake, mode: :next_turn]

    case Mailbox.notify(mailbox.(), agent, text, opts) do
      {:ok, _} -> :ok
      {:refused, _} -> :ok
      other -> other
    end
  catch
    :exit, reason -> {:unknown, {:exit, reason}}
  end

  # A run no agent asks for (the app's own) has no waiter to tell.
  defp tell_run(_mailbox, _event), do: :ok

  # A following service's swap or failure, told to its owner (F-710). Any answer but a stored
  # row goes back to `Services`, which keeps it as an `untold` act on the service (F-732).
  defp tell_service(mailbox, owner, text) do
    case Mailbox.notify(mailbox.(), owner, text, kind: :notice, mode: :next_turn) do
      {:ok, _} -> :ok
      other -> other
    end
  catch
    :exit, reason -> {:unknown, {:exit, reason}}
  end

  # F-710: `merge` lands only on the project's trunk, so each running service that follows that
  # trunk is woken. Each follow is a process of `follows`, so the merge's answer never waits on
  # a prepare. A follow refused because one runs already is left to the poll, which reads the
  # newest head.
  defp wake_follows(c, pid, project) do
    trunk = c.projects[project][:trunk]
    services = pid.(:services)

    case Services.list(services) do
      rows when is_list(rows) and is_binary(trunk) ->
        for %{follow: ^trunk, project: ^project, state: "running", name: name} <- rows do
          Task.Supervisor.start_child(pid.(:follows), fn -> followed(services, name) end)
        end

        :ok

      rows when is_list(rows) ->
        :ok

      other ->
        Logger.warning("caf: services after a merge of #{project}: #{inspect(other)}")
    end
  end

  # A failed prepare or start is told to the owner by `Services`; the log keeps the rest.
  defp followed(services, name) do
    case Services.follow(services, name) do
      {:ok, _} -> :ok
      other -> Logger.info("caf: follow of service #{name}: #{inspect(other)}")
    end
  end

  # A job started by key woke its starter (F-576, `Job.tla`'s `Tell`): the key drops a repeat
  # after a restart. An agent the tree does not hold any more is never told.
  defp wake_starter(mailbox, %{job: job, starter: agent, reason: reason, read: read})
       when is_binary(agent) do
    text = "job #{job} (key #{read.key}) ended: #{reason}, exit #{inspect(read.exit)}"

    opts = [key: "job:#{job}:ended", kind: :notice, mode: :next_turn]

    case Mailbox.notify(mailbox.(), agent, text, opts) do
      {:ok, _} -> :ok
      {:refused, _} -> :ok
      other -> other
    end
  catch
    :exit, reason -> {:unknown, {:exit, reason}}
  end

  # A job the app started itself has no starter to wake.
  defp wake_starter(_mailbox, _told), do: :ok

  defp runs_pool(%{beats: nil}), do: []

  defp runs_pool(%{c: c}) do
    {:ok, p} = Hosts.pool(c.pool)
    [pool_timeout: min(Runs.remote_timeout(), p.lost - Runs.start_timeout())]
  end

  defp read_beats(beats) do
    Hosts.Beats.all(beats)
  rescue
    e -> {:unknown, {:read, Exception.message(e)}}
  end

  # A raised error, as the app records it (F-126's new-1): a part's process that ends by a
  # crash, not a `{:unknown, reason}` answer, which its caller already holds and an act's row
  # already settles `unknown`. One unlinked watcher per part's process, which ends with it;
  # `Acts` is looked up when the crash is seen, so a part `rest_for_one` ends with it, or a
  # tree stopped whole, records nothing. A crash of `Acts` itself is not recorded in it.
  defp watch(_tab, :acts, _pid), do: :ok

  defp watch(tab, key, pid) do
    spawn(fn ->
      ref = Process.monitor(pid)

      receive do
        {:DOWN, ^ref, :process, _, reason} ->
          if crash?(reason), do: raised(lookup(tab, :acts), key, reason)
      end
    end)
  end

  defp crash?(reason) when reason in [:normal, :shutdown], do: false
  defp crash?({:shutdown, _}), do: false
  defp crash?(_), do: true

  defp raised(nil, _key, _reason), do: :ok

  defp raised(acts, key, reason) do
    text = reason |> Exception.format_exit() |> String.slice(0, 2_000)

    case Acts.record(acts, "app", "part:#{key}", :error, :failed, reason: text) do
      {:ok, _} -> :ok
      other -> Logger.warning("caf: the crash of #{key} has no row in Acts: #{inspect(other)}")
    end
  end

  # A job on another host reads the git config a job here reads, the home's (F-358), and no
  # copied value names the framework home or the launch's home.
  defp git(c) do
    homes = Enum.reject([c.home, Map.get(c.env, :home)], &is_nil/1)

    case List.keyfind(Map.get(c.env, :tools, []), "GIT_CONFIG_GLOBAL", 0) do
      {_, file} -> [git_config: file, homes: homes]
      nil -> [homes: homes]
    end
  end

  # Each pool host's beat (F-368), keyed `{:beat, name}`, right after `Hosts`, which it reads its
  # host and bounds from and writes its row through, so `rest_for_one` restarts it with `Hosts`.
  defp beats(children, c) do
    Enum.flat_map(children, fn
      {:hosts, _} = hosts ->
        beats =
          for name <- Hosts.pool_hosts(c.hosts) do
            {{:beat, name},
             fn pid -> {Hosts.Beat, hosts: pid.(:hosts), name: name, reaper: pid.(:reaper)} end}
          end

        [hosts | beats]

      other ->
        [other]
    end)
  end

  # F-828, F-828b: the press bound, from the options the tree starts the `Inlet` with: its `see:`
  # and its tmux server's bound. Every caller of a press holds it: `Sessions` itself, a dialog's,
  # a menu's and a limit's press, and a stop's or an end's exit press.
  defp press(c, w), do: Inlet.press_timeout(Inlet.press_bound_at(c.press_see, Tmux.bound(w.tmux)))

  # The tree in two lists (F-891): what runs where the agents are, and what decides for the whole
  # instance. An instance starts both, in this order. A node starts the parts of the first that it
  # has a use for yet, then its own.
  defp children(%{c: %{role: :node}} = w, notify) do
    kept = Config.node_parts()
    x = wiring(w, notify)
    host = for {key, _} = part <- host_parts(w, x), key in kept, do: part
    host ++ node_parts(w, x)
  end

  defp children(w, notify) do
    x = wiring(w, notify)
    host_parts(w, x) ++ instance_parts(w, x)
  end

  # What only a node has. The link's store is the node's one file, so a write there and the fact
  # that tells it are one commit.
  defp node_parts(%{c: c, db: db} = w, %{waiting: waiting, grants: grants}) do
    [
      # The others start after it: each is looked up at its event, and reads at its own start.
      {:link,
       fn pid ->
         told = fn
           {:state, state} ->
             if calls = pid.(:calls), do: MCP.NodeCaller.link(calls)
             if runs = pid.(:node_runs), do: Runs.NodeAsker.link(runs)
             if state == :up, do: heard(c)
             facts = if state == :up, do: pid.(:login_facts)
             if facts, do: Logins.Facts.up(facts), else: :ok

           {:took, _n} ->
             if calls = pid.(:calls), do: MCP.NodeCaller.look(calls)
             if runs = pid.(:node_runs), do: Runs.NodeAsker.look(runs)
             if asks = pid.(:node_prompts), do: Prompts.Node.look(asks)
             if orders = pid.(:orders), do: Sessions.Node.look(orders), else: :ok

           _event ->
             :ok
         end

         {Link.Node,
          path: db,
          commit: c.commit,
          runs_with: c.runs_with,
          knows: Sessions.Orders.knows(),
          notify: told}
       end},
      # What the node asks the instance: `:intake`'s hooks look it up at each call.
      # What the instance asks it is read by the parts below, which it looks up at each question.
      {:reads,
       fn pid ->
         answers =
           HostReads.answers(
             &Sessions.Agents.get(w.agents, &1),
             &node_page(c, pid, &1, &2),
             &node_bytes(pid, &1, &2, &3, &4)
           )

         {Link.Reads, link: pid.(:link), asks: HostRules.asks(), answers: answers}
       end},
      # The calls that the instance makes for the agents here.
      {:calls,
       fn pid ->
         {MCP.NodeCaller,
          path: db,
          write: &Link.Node.write(pid.(:link), &1),
          orders: fn -> Link.Node.orders(pid.(:link), 0) end,
          up?: fn -> link_up?(pid) end}
       end},
      # The leases of the heavy commands that the agents here run on this host.
      {:node_runs,
       fn pid ->
         {Runs.NodeAsker,
          path: db,
          write: &Link.Node.write(pid.(:link), &1),
          orders: fn -> Link.Node.orders(pid.(:link), 0) end,
          up?: fn -> link_up?(pid) end,
          fence: &node_fence(w, &1),
          logs: node_logs(c.home),
          trees: node_trees(c.home, w.programs),
          worktree: &node_worktree(w, &1),
          states: &Runs.states(w.runs, &1)}
       end},
      # Before `:orders`, since a start needs its token.
      {:mcp, &node_mcp(c, w, grants, &1)},
      {:mcp_http,
       fn pid ->
         with {:ok, on} <- on_node(c, w, pid),
              :ok <- MCP.Command.prepare(c.home, w.programs, c.ports.mcp) do
           call = &MCP.OnNode.call(on, &1, &2, &3, &4, &5)
           take = &MCP.OnNode.take(on, &1, &2, &3, &4, &5)
           plug = {MCP.Plug, mcp: on.mcp, call: call, take: take}
           listener(c, :mcp_http, plug: plug, port: c.ports.mcp)
         end
       end},
      {:orders,
       fn pid ->
         {:ok, %{node: store}} = Link.Node.status(pid.(:link))

         {
           Sessions.Node,
           # An end that is told unknown changes no row, so nothing else cues what ends its run.
           db: db,
           home: c.home,
           host: c.workstation,
           programs: w.programs,
           store: store,
           commit: c.commit,
           runs_with: c.runs_with,
           orders: fn -> Link.Node.orders(pid.(:link), 0) end,
           behind: &Link.Node.behind/2,
           write: fn facts ->
             answer = Link.Node.write(pid.(:link), facts)
             if ends = pid.(:node_ends), do: Recoveries.Ends.look(ends)
             answer
           end,
           sessions: pid.(:sessions),
           stream: pid.(:stream),
           press: press(c, w),
           waiting: waiting,
           launch: &node_launch(c, w, &1, &2),
           mcp: &issue(pid.(:mcp), &1, start: &2),
           tree: &node_git(c, w, pid.(:reaper), :tree, &1, &2),
           left: &Holder.Process.left(w.programs, &1, timeout: 10_000),
           head: fn agent, run ->
             start = %{start_id: run["start_id"], project: run["project"], branch: run["branch"]}
             node_git(c, w, pid.(:reaper), :head, agent, start)
           end,
           setup: %{
             project: &c.projects[&1],
             read: &node_git(c, w, pid.(:reaper), :setup, &1, &2),
             begin: &node_git(c, w, pid.(:reaper), :begin_setup, &1, &2),
             mark: &node_git(c, w, pid.(:reaper), :set_up, &1, &2),
             programs: w.programs,
             reaper: pid.(:reaper)
           }
         }
       end},
      # What the agents here ask of a person, and the answers.
      {:node_prompts,
       fn pid ->
         {Prompts.Node,
          db: db,
          host: c.workstation,
          agents: w.agents,
          stream: pid.(:stream),
          orders: fn -> Link.Node.orders(pid.(:link), 0) end,
          behind: &Link.Node.behind/2,
          write: &Link.Node.write(pid.(:link), &1)}
       end},
      {:node_ends,
       fn pid ->
         {Recoveries.Ends,
          db: db,
          host: c.workstation,
          holder: w.holder,
          programs: w.programs,
          acts: pid.(:acts),
          sessions: pid.(:sessions),
          write: &Link.Node.write(pid.(:link), &1)}
       end},
      # A node owns no services and keeps its trees, so a run that is over leaves its token alone.
      {:ends,
       fn pid ->
         {Ends,
          ended: &Sessions.Agents.stopped_names(w.agents, &1),
          tokens: &tidy_tokens(pid.(:mcp), &1),
          act: fn _name -> :ok end,
          sweep: fn _names -> :ok end}
       end},
      {:login_facts,
       fn pid ->
         {
           Logins.Facts,
           # The check's own run of Claude Code is bounded at 30 s.
           accounts: c.accounts,
           write: &Link.Node.write(pid.(:link), &1),
           check: &Logins.check(pid.(:logins), &1, timeout: 35_000),
           up?: fn -> link_up?(pid) end
         }
       end},
      # On a node only a failed turn marks a login: no screen is read there.
      {:login_events, &login_events(c, db, &1)},
      # How each call ended that took a person's one-time allow.
      {:once_ends,
       fn pid ->
         {Refusals.OnceEnds,
          db: db,
          agents: w.agents,
          config_dir: &Accounts.config_dir(w.accounts, &1),
          transcripts: pid.(:transcripts),
          write: &Link.Node.write(pid.(:link), &1),
          settled: fn -> Intake.once_settled(pid.(:intake)) end}
       end},
      # Last, so the instance is let in once every part it may reach has started.
      {:listener,
       fn pid -> {Link.Listener, path: Link.Listener.path(c.home), node: pid.(:link)} end}
    ]
  end

  defp link_up?(pid), do: match?({:ok, %{state: :up}}, Link.Node.status(pid.(:link)))

  # The tools of the agents here. Each part that only an instance has is nil, and `MCP.OnNode` lets no call
  # that needs one come here.
  defp node_mcp(c, w, grants, pid) do
    none = ~w(mailbox delegates services tracker stream transcripts)a
    {:ok, own} = Own.new(w.holder)

    with {:ok, extensions} <- Config.extensions(c, pid),
         {:ok, git} <- node_unit_git(c, w, pid) do
      {MCP,
       Enum.map(none, &{&1, nil}) ++
         [
           dir: Config.path(c, "mcp"),
           db: Config.path(c, Places.node_db()),
           port: c.ports.mcp,
           grants: grants,
           workstation: c.workstation,
           place: &Sessions.Agents.place(w.agents, &1),
           live: &Sessions.Agents.live(w.agents, &1),
           last_run: &Sessions.Agents.last_run(w.agents, &1, :stopped),
           tool_timeout: c.tool_timeout,
           margin: c.margin,
           efforts: ClaudeCLI.efforts(),
           acts: pid.(:acts),
           extensions: extensions,
           loaded: c.loaded,
           deps_bump: deps_bumper(c, w.programs, pid),
           unit_git: git,
           own: {Runs.NodeOwn, %{own: {Own, own}, runs: fn -> pid.(:node_runs) end}},
           test_dbs: w.test_dbs && {TestDbs.Projects, w.test_dbs}
         ]}
    end
  end

  # What reads a branch's commit here. Its ops are the instance's.
  defp node_unit_git(c, w, pid) do
    row = &Sessions.Agents.get(w.agents, &1)
    opts = [programs: w.programs, env: c.env.tools, acts: pid.(:acts), row: row]

    with {:ok, git} <- UnitGit.new([project: fn _ -> {:refused, :on_node} end] ++ opts),
         do: {:ok, {UnitGit, git}}
  end

  defp on_node(c, w, pid) do
    with {:ok, extensions} <- Config.extensions(c, pid),
         {:ok, tools} <- MCP.extensions(extensions, c.tool_timeout, c.margin),
         {:ok, {mod, git}} <- node_unit_git(c, w, pid) do
      {:ok,
       %MCP.OnNode{
         mcp: pid.(:mcp),
         app: Map.new(tools, &{&1.name, &1}),
         caller: fn -> pid.(:calls) end,
         fence: &node_fence(w, &1),
         commit: &mod.commit(git, &1),
         bound: c.tool_timeout - c.margin
       }}
    end
  end

  # The fence of the start that an agent here runs under, or nil.
  defp node_fence(w, agent), do: Sessions.Orders.fence(Sessions.Agents.get(w.agents, agent))

  # Where a node keeps the logs of runs elsewhere, and the snapshots. The instance writes and reads them there.
  defp node_logs(home), do: Path.join(home, "run-logs")
  defp node_trees(home, programs), do: %{dir: Path.join(home, "run-trees"), programs: programs}

  # The folder of an agent's worktree here, whose snapshot goes with a run, or nil.
  defp node_worktree(w, agent) do
    with %{cwd: cwd} <- Sessions.Agents.get(w.agents, agent), do: cwd
  end

  # A page of the conversation of an agent here, for the instance (F-891, unit 11). Its queue is Claude
  # Code's own alone: the framework's messages wait in the instance's store.
  defp node_page(c, pid, row, opts) do
    now = fn -> Store.snapshot(home_db(c), &compaction(&1, &2, row)) end

    with {:ok, compaction} <- if(opts[:before], do: {:ok, nil}, else: now.()),
         {:ok, page} <- row_page(c, pid.(:transcripts), row, opts),
         do: {:ok, Map.put(page, :compaction, compaction)}
  end

  # As the tools read an agent of this host. A resume has no session of its own yet, as for a page.
  defp node_bytes(pid, row, of, from, opts) do
    session = row.session_id || row.resume

    case of do
      "transcript" -> Transcripts.text(pid.(:transcripts), row.account, session, from, opts)
      "events" -> Stream.log(pid.(:stream), session, from, timeout: opts[:timeout])
    end
  end

  # What `look` and `transcript` ask of an agent on another host (`MCP`'s `host_reads:`).
  defp host_reads(c, host, agent, questions) do
    with {:ok, at, _queued, _none} when is_tuple(at) <- conversation_rows(c, agent, false),
         {:ok, part, run} <- on_host(c.instance, agent, at) do
      HostReads.all(part, run, questions)
    else
      # It is on this host again since the tree was read.
      {:ok, _row, _queued, _none} -> Enum.map(questions, fn _ -> {:refused, {:old_run, host}} end)
      no -> Enum.map(questions, fn _ -> no end)
    end
  end

  # What `interrupt` does for an agent on another host, and what `look` shows of it (`MCP`'s `host_interrupts:`).
  defp host_interrupts(c, acts) do
    path = home_db(c)

    ask = fn host, agent, caller ->
      with {:ok, links} <- tree_part(c.instance, :links), {:ok, cues} <- cues(c.instance) do
        part = &Link.Hosts.part(links, host, &1)

        at = %{
          path: path,
          acts: acts,
          cues: cues,
          part: part,
          within: HostSeats.Interrupts.within()
        }

        HostInterrupts.ask(at, host, agent, caller)
      end
    end

    %{ask: ask, last: &HostInterrupts.last(path, &1, &2)}
  end

  defp host_words(json), do: HostReads.words(json, System.os_time(:millisecond))

  # What this host adds to a start that the instance decided. The login is the account's own copy
  # here, and the order names the account alone. A new start of a project that this node's config does
  # not have is refused by its name: its setup is not known here, so it would be left out unsaid.
  defp node_launch(c, w, agent, start) do
    with true <-
           start.resume != nil or is_map_key(c.projects, start.project) or
             {:refused, {:unknown_project, start.project}},
         {:ok, account} <- Accounts.ready(w.accounts, start.account),
         dbs when is_list(dbs) <- node_dbs(w.test_dbs, agent, start.project) do
      header = MCP.header(Config.path(c, "mcp"), agent)
      call = [{"CAF_CALL", MCP.Command.path(c.home)}, {"CAF_CALL_HEADER", header}]

      # The prefix is this host's own, whatever the order says, since `test_db_reset` is made here. With no
      # server for the project there is none: nothing here would clean what is made under the order's.
      given = start.variables |> Map.delete("CAF_DB_PREFIX") |> Map.merge(Map.new(dbs))
      own = Map.to_list(given) ++ call ++ [{"CAF_RUN", Runs.wrapper(w.runs)}]
      env = Map.update(c.env, :tools, own, &(&1 ++ own))
      {:ok, account, [claude: c.claude, env: env, tool_timeout: c.tool_timeout]}
    end
  end

  defp node_dbs(nil, _agent, _project), do: []
  defp node_dbs(dbs, agent, project), do: TestDbs.Projects.env(dbs, agent, project)

  # What a node reads of a start's worktree or branch. The instance makes the worktrees of a node under
  # the node's home (`HostGit`'s `dir`).
  defp node_git(c, w, reaper, what, agent, start) do
    at = %{host: w.programs, dir: c.home, project: %{name: start.project}}
    row = %{id: start.start_id, agent: agent, branch: start.branch}
    opts = [timeout: 10_000, reaper: reaper]
    apply(HostGit, what, [at, row, opts])
  end

  defp login_events(c, db, pid) do
    opts = [intake: pid.(:intake), intake_db: db, logins: pid.(:logins), host: c.workstation]
    {LoginEvents, opts ++ place_every(c)}
  end

  # What the hooks' listener serves: the hooks, and a heavy command's ask for its lease. A node has the
  # lease from its instance.
  defp hooks_plug(%{c: %{role: :node}} = w, pid) do
    {:ok, own} = Own.new(w.holder)
    # Only a scope proves whose a process is.
    owner = if w.c.scope != :none, do: &Own.owner(own, &1)
    runs = [runs: fn -> pid.(:node_runs) end, owner: owner]
    {Endpoint, intake: pid.(:intake), secret: w.secret_check, node_runs: runs}
  end

  defp hooks_plug(w, pid) do
    refused = w.previous && w.previous.refused
    opts = [intake: pid.(:intake), secret: w.secret_check, refused: refused, runs: runs(w, pid)]
    {Endpoint, opts}
  end

  # The options of `Runs.Plug` but the secret. The runs of agents on other hosts go to the pool by them too.
  defp runs(%{c: c} = w, pid) do
    # Its wrappers run on the workstation, so their slot is its (F-292); a command the
    # app's list places on another host runs there as a job, in the agent's copy (F-296).
    units = fn class, agent, place -> run_units(:job, c, w, class, agent, place) end
    known = run_known(c)
    # Whose a run is, by the scope of the wrapper that asks for it (F-879).
    {:ok, own} = Own.new(w.holder)

    [
      scheduler: fn -> pid.(:scheduler) end,
      units: units,
      # A pool run's grant takes its host's room itself (F-623).
      pool_units: fn class, agent, place -> run_units(:pool, c, w, class, agent, place) end,
      host: c.workstation,
      policy: w.runs,
      jobs: fn -> pid.(:jobs) end,
      where: &run_place(w, known, &1, &2),
      held: &Hosts.held(pid.(:hosts), &1),
      # Started after it, so looked up at each run (F-354).
      drain: fn -> pid.(:runs_drain) end,
      # Each run on another host is a row it follows through restarts (F-456).
      follow: fn -> pid.(:runs_follow) end,
      owner: &Own.owner(own, &1),
      # The instance's sync bounds, a first sync's apart (F-711).
      sync_timeout: c.sync_bound.usual,
      first_sync_timeout: c.sync_bound.first,
      # The longest `caf-run --timeout` a run may name (F-734).
      max_timeout: c.run_timeout_bound
    ] ++ runs_pool(w)
  end

  # What both lists read.
  defp wiring(w, notify) do
    %{c: c, programs: p, db: db} = w
    grants = Grants.new(fn -> edges(w) end, operator: c.operator)
    {host, every} = {c.workstation, c.interval}
    # A job or service on the workstation runs with the home's tool state and devenv's PATH.
    held_env = c.env.tools ++ [{"PATH", c.env.path}]
    ws = %{programs: p, dir: Config.path(c, "ws"), env: held_env}
    # Every other host is read from `Hosts`, which finds its programs when work goes there. Its
    # declared `dir` names a copy's path with no ssh (F-323).
    hosts = fn pid ->
      Map.new(c.hosts, fn {name, decl} -> {name, %{hosts: pid.(:hosts), dir: decl.dir}} end)
      |> Map.put(host, ws)
    end

    notify_every = [notify: notify, interval: every]
    # A quiet reader's read marks, so the `Tracker` ages its source from its last read, not its
    # last change (F-712). A mark sent while no `Tracker` is registered is dropped by the cast.
    tracker = {:via, Elixir.Registry, {names(c.instance), :tracker}}
    marks = [read_mark: &Tracker.read_mark(tracker, &1)]
    read = [programs: p, db: db] ++ notify_every ++ marks

    %{
      grants: grants,
      host: host,
      every: every,
      hosts: hosts,
      notify: notify,
      notify_every: notify_every,
      marks: marks,
      read: read,
      # How many `now` orders wait on a node, over a restart of the part that sets it.
      waiting: :atomics.new(1, [])
    }
  end

  # The parts that run beside the agents.
  defp host_parts(w, x) do
    %{c: c, programs: p, db: db} = w
    %{host: host, every: every, hosts: hosts, notify: notify, marks: marks, read: read} = x
    notify_every = x.notify_every

    # One Registry and one Transcripts on the host, over every account: a move hides no agent.
    dirs = fn ->
      for a <- c.accounts,
          {:ok, dir} = Accounts.config_dir(w.accounts, a),
          into: %{},
          do: {a, dir}
    end

    # F-819: each pass of the reader also reads every live interactive agent's session, from
    # the agent rows, so no start, resume, move or restart has to tell it. A tree with no
    # agents has none.
    live =
      if Map.has_key?(w, :agents),
        do: [live: fn -> {:ok, Sessions.Agents.live_sessions(w.agents, w.accounts)} end],
        else: []

    readers = [
      {:registry, fn _ -> {Registry, [accounts: dirs.()] ++ read} end},
      {:transcripts, fn _ -> {Transcripts, [accounts: c.accounts] ++ read ++ live} end}
    ]

    [
      {:reaper, fn _ -> {Shell.Reaper, programs: p} end},
      # The instance's own `Registry`, named from its name: how the app finds it, the tree's
      # supervisor, in which this runs, for a subscriber to watch, and the config the tree
      # started with, for a read by the instance's name (`agent_rows/1`).
      {:names,
       fn _ ->
         {Elixir.Registry,
          keys: :unique, name: names(c.instance), meta: [tree: self(), config: c]}
       end},
      # Before anything slower: a command that a cut had stopped stands still until then (F-888).
      {:let_go,
       fn _ -> {Backgrounds.LetGo, db: db, host: host, programs: p, holder: w.holder} end},
      {:cues,
       fn _ ->
         {Cues,
          parts: reads(),
          writes: writes(),
          subscriptions: w.subscriptions,
          registry: {names(c.instance), :cues}}
       end},
      # Before every part that writes its acts there.
      {:acts,
       fn _ ->
         {Acts,
          db: db,
          start_id: w.start_id,
          host: host,
          instance: c.instance,
          notify: notify,
          claims: Config.path(c, Places.claims_db())}
       end},
      # Its reads wait the config's `press_see`: the one place it is set. `Sessions` asks it its
      # press bound (F-245); a dialog's, a menu's and a limit's caller hold the same bound,
      # `press/2`, so they ask nothing before a press (F-828).
      {:inlet, fn _ -> {Inlet, tmux: w.tmux, see: c.press_see} end},
      {:stream,
       fn _ ->
         {Stream, [programs: p, holder: w.holder, home: c.home, db: db] ++ notify_every ++ marks}
       end},
      # After `Stream`, whose rows give a headless session's readings and limit; a transcript's
      # limit it reads from `Transcripts`' table, on that reader's cues.
      {:usage,
       fn pid ->
         {Usage,
          accounts: w.accounts,
          host: host,
          db: db,
          stream: {Stream, pid.(:stream)},
          transcripts_db: db,
          notify: notify,
          read_mark: marks[:read_mark],
          interval: every}
       end},
      # Before every part that starts or resumes on an account, which reads its login first.
      # A login from the panel runs in a window of the instance's tmux server (F-482).
      {:logins,
       fn _ ->
         {
           Logins,
           # A node has no panel a person logs in from, so a login's window there is refused
           # `:no_login`.
           accounts: w.accounts,
           host: host,
           db: db,
           run: &auth_status(c, w, &1),
           lent: c.lent,
           notify: notify,
           tmux: if(c.role != :node, do: w[:tmux]),
           sh: login_sh(w.programs),
           login: &auth_login(c, w, &1),
           name: {:via, Elixir.Registry, {names(c.instance), :logins}}
         }
       end},
      {:intake,
       fn pid ->
         # The framework's PreToolUse callback first (a move's drain), then the app's, whose
         # answer a heavy command's wrapper corrects; a background command without its stdin
         # closed is denied before either answer goes out. The app's hooks get the live lookup of the parts, as an
         # extension's tools do (F-195).
         hooks = ToolHooks.callbacks(c.tool_hooks, pid)

         pre =
           if c.role == :node do
             rules = NodeRules.pre_tool_use(c.tool_hooks, pid, w.runs, ask_instance(c, w, pid))
             AgentModel.pre_tool_use(c.refused_models, c.replaced_models, rules)
           else
             # Outside `Background`, which turns a raise of the app's callback into a pass.
             heavy = Runs.pre_tool_use(w.runs, hooks[:pre_tool_use])
             closed = Intake.Background.pre_tool_use(heavy)

             Mover.pre_tool_use(
               w.agents,
               AgentModel.pre_tool_use(c.refused_models, c.replaced_models, closed)
             )
           end

         others = Map.take(hooks, [:post_tool_use, :stop, :session_start])
         tools = [pre_tool_use: pre] ++ Map.to_list(others)

         agent = &Sessions.Agents.by_session(w.agents, &1, &2)
         # A pause per project reads the agent row's project.
         project = fn name -> Map.get(Sessions.Agents.get(w.agents, name) || %{}, :project) end
         # A `now` row goes in with a tool call's answer (F-458). `Mailbox` starts later, so it
         # is looked up at each call.
         tool_context = %{
           take: fn %{agent: name, session_id: sid, room: room, until: until, timeout: t} ->
             Mailbox.tool_context(pid.(:mailbox), name, sid, room, until, timeout: t)
           end,
           settle: fn ids, outcome ->
             Mailbox.settle_tool_context(pid.(:mailbox), ids, outcome)
           end
         }

         # On a node the orders hold it, and a call is held only while one waits (F-937).
         node_context = %{
           waits?: fn -> :atomics.get(x.waiting, 1) > 0 end,
           take: &Sessions.Node.tool_context(pid.(:orders), &1),
           settle: &Sessions.Node.settle_tool_context(pid.(:orders), &1, &2)
         }

         # A call whose row is lost is forgotten once its session's agent has ended (F-1031).
         live = &Sessions.Agents.live?(w.agents, &1, &2)
         opts = [db: db, host: host, notify: notify, agent: agent, project: project, live: live]
         # On a node a tool call with no word is refused.
         own =
           if c.role == :node,
             do: [closed: true, tool_context: node_context],
             else: [
               previous: w.previous,
               tool_context: tool_context,
               wraps: &Runs.wraps?(w.runs, &1, &2)
             ]

         {Intake, opts ++ own ++ tools}
       end},
      # The hooks, and the heavy commands' wrapper, which asks the `Scheduler` started later:
      # it is looked up at each request.
      {:intake_http,
       fn pid ->
         listener(c, :intake_http, plug: hooks_plug(w, pid), port: c.ports.intake)
       end},
      # Right after the hooks' listener, so `rest_for_one` stops it first: its stop drains the
      # holds, each answered with a pass and its row `passed`, before the listener goes (F-335).
      {:intake_drain,
       fn pid -> {Intake.Drain, intake: pid.(:intake), timeout: @drain_timeout} end},
      # A viewer attached is a person's intervention in `Acts`, under the name `Interventions`
      # writes a person's others by (F-199).
      {:sampler,
       fn pid ->
         person = Config.options(c, :interventions, person: "person")[:person]

         {TmuxSampler,
          server: w.tmux,
          holder: w.holder,
          db: db,
          notify: notify,
          interval: every,
          acts: pid.(:acts),
          person: person}
       end}
    ] ++
      readers ++
      [
        {:sessions,
         fn pid ->
           # One viewer size for the first open and the healer's reopen (F-188's new-2).
           # A main session's class is `main`, a delegate's `delegate`, as their leases' are.
           own = [
             reaper: pid.(:reaper),
             programs: p,
             dir: Config.path(c, "d"),
             tmux: w.tmux,
             registry: pid.(:registry),
             stream: pid.(:stream),
             home: c.home,
             db: db,
             notify: notify,
             permission_modes: c.permission_modes,
             refused_models: c.refused_models,
             replaced_models: c.replaced_models,
             nice: %{main: Config.nice(c, :main), delegate: Config.nice(c, :delegate)},
             acts: pid.(:acts),
             size: c.viewer,
             on_hosts: on_hosts(w, notify),
             ran_on: &ran_on(c, db, pid.(:acts), &1, &2)
           ]

           {Sessions, own ++ instance_sessions(w, hosts, pid)}
         end}
      ]
  end

  # F-1066: the accounts that conversation `id` of agent `name` was on, by what the tree stored
  # before `Sessions` kept them: its transcripts' rows, else the copies made of it.
  defp ran_on(c, db, acts, name, id) do
    rows = fn db, tables ->
      if "transcripts_sessions" in tables,
        do: Transcripts.Table.accounts(db, c.workstation, id),
        else: []
    end

    with {:ok, read} when length(read) < 2 <- Store.snapshot(db, rows),
         {:ok, copies} <- Acts.rows(acts, target: "agent:" <> name, act: "copy") do
      copied =
        for %{outcome: "verified", detail: detail} when is_binary(detail) <- copies,
            {:ok, %{"session_id" => ^id, "from" => from, "to" => to}} <- [JSON.decode(detail)],
            account <- [from, to],
            do: account

      Enum.uniq(copied ++ read)
    else
      {:ok, accounts} ->
        accounts

      other ->
        Logger.warning("caf: the accounts #{name} ran on were not read: #{inspect(other)}")
        []
    end
  end

  defp on_hosts(%{host_seats: db}, notify) when db != nil do
    on = %{db: db, notify: notify}

    tell = fn
      :all -> Delegates.OnHost.started(on)
      name -> Delegates.OnHost.tell(on, name)
    end

    %{here: &HostSeats.here/2, tell: tell}
  end

  defp on_hosts(_w, _notify), do: nil

  # What `Sessions` asks the parts and the config of an instance. A node has none of them: its
  # agents are delegates, with no pane to press in, and mail, leases, projects and copies are the
  # instance's (F-891). So a node's `Sessions` refuses a sweep, `:no_uses`, and runs no tidy pass.
  defp instance_sessions(%{c: %{role: :node}}, _hosts, _pid), do: []

  defp instance_sessions(%{c: c} = w, hosts, pid) do
    [
      inlet: pid.(:inlet),
      press: press(c, w),
      intake: pid.(:intake),
      # A startup dialog the config's `dialogs` does not answer waits on a person (F-140), who
      # answers it through the inbox (`answer/4`).
      dialog: &Config.dialog(c, &1, &2),
      # `Mailbox` starts after `Sessions`: it is looked up at each read.
      open_to: &Mailbox.open_to(pid.(:mailbox), &1, status: &2),
      # A screen that shows the login lost marks its account, from a look's task (F-563).
      logged_out: &Logins.lost(pid.(:logins), &1, &2, session: &3, timeout: 5_000),
      # Its check runs `claude auth status`, so it may take longer than a mark.
      pane_login: &Logins.pane_login(pid.(:logins), &1, &2, timeout: 15_000),
      waiter: %{port: c.ports.intake, secret_file: c.secret_file},
      uses: &worktree_uses(c, &1),
      # F-689: the tidy pass: no pass while a heavy run holds its lease, and each project's
      # repository, trunk and remote.
      heavy: fn -> heavy_held(c) end,
      projects: &tidy_project(c, &1),
      tidy: c.tidy.at,
      tidy_cap: c.tidy.cap,
      tidy_retry: Map.get(c.tidy, :retry),
      copies: &worktree_copies(c, %{hosts: hosts.(pid), copies: pid.(:copies)}, &1),
      # F-705: an agent of a project with `test_dbs` launches with `CAF_DB_PREFIX`.
      launch_env: w.test_dbs && (&TestDbs.Projects.env(w.test_dbs, &1, &2))
    ]
  end

  # The parts that hold a row or a decision of the whole instance.
  defp instance_parts(w, x) do
    %{c: c, programs: p, db: db} = w
    %{grants: grants, host: host, every: every, hosts: hosts, notify: notify} = x
    notify_every = x.notify_every

    [
      # Before the healer, which records each symptom in it and reads its allow-list; the app
      # finds it in the instance's `Registry`.
      {:watch,
       fn _ ->
         {
           Watch,
           # F-958: a config's own list says which acts are allowed. A kind with no act is only
           # shown, so such a list hides none of them.
           db: db,
           remedies: Map.merge(Map.filter(Watch.default_remedies(), &shown?/1), c.remedies),
           bound: c.remedy_bound,
           notify: notify,
           name: {:via, Elixir.Registry, {names(c.instance), :watch}}
         }
       end},
      {:recoveries,
       fn pid ->
         {
           Recoveries,
           # Asked for at each notice, since `Mailbox` starts after it.
           watch: pid.(:watch),
           server: w.tmux,
           holder: w.holder,
           programs: w.programs,
           sampler: pid.(:sampler),
           sessions: pid.(:sessions),
           acts: pid.(:acts),
           word: &Mailbox.notify(pid.(:mailbox), &1, &2, key: &3, kind: :notice, mode: :next_turn),
           size: c.viewer
         }
       end},
      # The app finds it in the instance's `Registry`, for `agent_rows/2`'s turn state.
      {:tracker,
       fn _ ->
         {Tracker,
          Config.options(c, :tracker,
            sources: sources(w),
            slow_read: c.slow_start,
            heard: &Link.Heard.known(w.heard, &1),
            # An app hears that a kind is loaded; each row's change it hears from its writer.
            notify: fn cue -> if cue.topic in Tracker.writes(), do: notify.(cue), else: :ok end,
            name: {:via, Elixir.Registry, {names(c.instance), :tracker}}
          )}
       end},
      # Before `Delegates` and `Jobs`, which ask it for a lease before each start. The owners'
      # answers and the allowance are read through connections of its own, never by a call.
      {:scheduler,
       fn _ ->
         {Scheduler,
          [
            db: db,
            host: host,
            resources: resources(c),
            holders: holders(w),
            pressure: pressure(c, p),
            interval: every,
            notify: notify
          ] ++ allowance(w) ++ pool(w)}
       end},
      # Right after the `Scheduler`, so `rest_for_one` stops it before the `Scheduler` and the
      # hooks' listener: its stop refuses each queued request `stopping`, and a wrapper queued
      # on that listener reads it before the listener goes (F-340).
      {:scheduler_drain,
       fn pid ->
         {Scheduler.Drain, scheduler: pid.(:scheduler), timeout: drain_timeout(c)}
       end},
      # Before `Delegates`, which stores each brief and report in it.
      # `marked:` lets rows into a screen that reads logged out once a login cleared the mark.
      {:mailbox,
       fn pid ->
         {Mailbox,
          db: db,
          refused_models: c.refused_models,
          replaced_models: c.replaced_models,
          grants: grants,
          stream: pid.(:stream),
          sessions_db: db,
          host: host,
          intake: pid.(:intake),
          transcripts: pid.(:transcripts),
          accounts: w.accounts,
          inlet: pid.(:inlet),
          registry: pid.(:registry),
          home: c.home,
          os: Programs.os(p),
          acts: pid.(:acts),
          sessions: pid.(:sessions),
          delegate: &Delegates.Work.delegate(w.seats, &1),
          marked: &Logins.marked(pid.(:logins), &1, timeout: 5_000),
          hosts: mail(c, w, pid),
          notify: notify}
       end},
      {:delegates,
       fn pid ->
         {
           Delegates,
           # A headless turn that ends on a lost login marks its account (F-570).
           # `runs:` finds its parts at each call: they start after this one (F-918).
           host: host,
           name_room: Config.name_room(c).agent,
           db: db,
           sessions_db: db,
           sessions: pid.(:sessions),
           stream: pid.(:stream),
           usage: pid.(:usage),
           accounts: w.accounts,
           transcripts: pid.(:transcripts),
           registry: pid.(:registry),
           inlet: pid.(:inlet),
           press: press(c, w),
           intake: pid.(:intake),
           intake_db: db,
           mailbox: pid.(:mailbox),
           launch: [claude: c.claude, env: c.env, tool_timeout: c.tool_timeout],
           refused_models: c.refused_models,
           replaced_models: c.replaced_models,
           projects: c.projects,
           mcp: &issue(pid.(:mcp), &1),
           head: &worktree_head(w, &1, &2),
           acts: pid.(:acts),
           start_id: w.start_id,
           scheduler: pid.(:scheduler),
           runs: &Runs.Open.agent(open_runs(c, pid), &1, timeout: &2),
           run_ends: &Runs.Open.ends(open_runs(c, pid), &1, timeout: &2),
           lease: c.lease,
           usable: usable(c, w, pid),
           kept: kept(c, w, pid),
           logged_out: &Logins.lost(pid.(:logins), &1, &2, timeout: 5_000),
           on_host: starts_there(c, w, pid),
           notify: notify
         }
       end},
      # After `Delegates`, whose launch a delegate's move resumes with.
      {:mover,
       fn pid ->
         {
           Mover,
           # F-690: the drain names the session's background commands and escalates once.
           # By its name, read at each call: `Backgrounds` starts after the `Mover` (F-888).
           host: host,
           sessions: pid.(:sessions),
           sessions_db: db,
           mailbox: pid.(:mailbox),
           accounts: w.accounts,
           usage: pid.(:usage),
           acts: pid.(:acts),
           usable: usable(c, w, pid),
           kept: kept(c, w, pid),
           account_check: AccountCheck.function(c.account_check, pid),
           launch: &launch(c, w, pid, &1, &2),
           programs: &launchable(c, &1),
           refused_models: c.refused_models,
           replaced_models: c.replaced_models,
           facts: &refresh_facts(w, pid, &1),
           groups: drain_groups(w),
           commands: &commands(c.instance, &1),
           transcripts: pid.(:transcripts),
           cuts: mover_cuts(c.instance),
           watch: pid.(:watch),
           press: press(c, w)
         }
       end},
      # After `Sessions`, `Mailbox` and the `Scheduler`, and before `MCP`, whose `start_main`
      # it serves: it declares the config's main sessions before it answers its start.
      {:mains,
       fn pid ->
         {
           Mains,
           # The operator answers a main session's held permission request through it.
           # A checkout's rename and an import's rows are acts (F-156). A resume reads its
           # row's account's windows as the Scheduler does, through a connection of its own.
           # The operator interrupts a main session's turn by Escape through it (F-258).
           host: host,
           home: c.home,
           name_room: Config.name_room(c).agent,
           db: db,
           sessions_db: db,
           acts: pid.(:acts),
           programs: p,
           reaper: pid.(:reaper),
           sessions: pid.(:sessions),
           mailbox: pid.(:mailbox),
           usage: pid.(:usage),
           allowance: &Usage.Allowance.check(w.mains_allowance, &1),
           usable: usable(c, w, pid),
           accounts: w.accounts,
           projects: c.projects,
           mains: c.mains,
           launch: [
             claude: c.claude,
             env: c.env,
             tool_timeout: c.tool_timeout,
             model: c.main_model
           ],
           refused_models: c.refused_models,
           replaced_models: c.replaced_models,
           mcp: &issue(pid.(:mcp), &1),
           scheduler: pid.(:scheduler),
           lease: c.lease,
           operator: c.operator,
           intake: pid.(:intake),
           intake_db: db,
           inlet: pid.(:inlet),
           press: press(c, w),
           interval: every,
           notify: notify
         }
       end},
      # After `Transcripts`, `Intake` and `Sessions`, whose files it reads (F-381), and after
      # `Acts` and `Mailbox`, which the operator's allow claims in and notifies through (F-385).
      # Before `Prompts`, which decides a held denial through it (F-490d).
      {:refusals,
       fn pid ->
         {Refusals,
          host: host,
          db: db,
          transcripts_db: db,
          intake_db: db,
          sessions_db: db,
          intake: pid.(:intake),
          acts: pid.(:acts),
          mailbox: {Mailbox, pid.(:mailbox)},
          notify: notify,
          name: {:via, Elixir.Registry, {names(c.instance), :refusals}}}
       end},
      # After every owner of a prompt, `Delegates` and `Mains` among them (a start that waits
      # at a usage limit, F-196); the app finds it in the instance's `Registry`.
      {:prompts,
       fn pid ->
         {
           Prompts,
           # A headless delegate's permission request is its fold's (F-189's new-2).
           # Each answer is a row there (F-194), and a remedy answered `act` is read there.
           host: host,
           intake: pid.(:intake),
           intake_db: db,
           sessions: pid.(:sessions),
           sessions_db: db,
           mailbox: pid.(:mailbox),
           mailbox_db: db,
           refusals: pid.(:refusals),
           refusals_db: db,
           watch: pid.(:watch),
           watch_db: db,
           logins: pid.(:logins),
           logins_db: db,
           stream: pid.(:stream),
           stream_db: db,
           delegates: pid.(:delegates),
           delegates_db: db,
           mains: pid.(:mains),
           mains_db: db,
           acts: pid.(:acts),
           acts_db: db,
           hosts_db: db,
           host_order: host_order(pid),
           press: press(c, w),
           restart: restart(c, pid),
           notify: notify,
           name: {:via, Elixir.Registry, {names(c.instance), :prompts}}
         }
       end},
      # After `Prompts`, whose late closes it asks for: the panel's reads run here, each on
      # read-only handles of its own, so a slow page holds no answer (F-785).
      {:prompts_reader,
       fn pid ->
         paths =
           ~w(intake sessions mailbox refusals watch logins stream delegates mains acts hosts)

         name = {:via, Elixir.Registry, {names(c.instance), :prompts_reader}}

         {Prompts.Reader,
          [prompts: pid.(:prompts), host: host, intake: pid.(:intake), name: name] ++
            [restart: restart(c, pid)] ++
            for(k <- paths, do: {String.to_existing_atom(k <> "_db"), db})}
       end},
      # After `Mains`, whose resume it makes: the healer of an absent main (F-183). A restart
      # of `Mains` restarts it, so the pid it holds is the live one.
      {:absent_mains,
       fn pid ->
         mains = pid.(:mains)

         {AbsentMains,
          agents: w.agents,
          acts: pid.(:acts),
          watch: pid.(:watch),
          mains_db: db,
          host: host,
          resume: &Mains.resume_main(mains, &1)}
       end},
      # The healer of a usage limit (F-186): after `Sessions`, which writes its phases and
      # presses the menu, `Mailbox`, which stores its word, the `Watch`, `Mains`, which
      # resumes a gone main with the word under its lease, `Delegates`, whose delegate's word
      # it is (F-187), and the `Mover`, which moves a limit far from its reset (F-191).
      {:limits,
       fn pid ->
         {inlet, mailbox, mains} = {pid.(:inlet), pid.(:mailbox), pid.(:mains)}
         {delegates, mover} = {pid.(:delegates), pid.(:mover)}
         usage = pid.(:usage)
         {transcripts, stream} = {pid.(:transcripts), pid.(:stream)}
         sessions = pid.(:sessions)

         {Limits,
          agents: w.agents,
          sessions: sessions,
          acts: pid.(:acts),
          watch: pid.(:watch),
          host: host,
          press: &Sessions.press_limit(sessions, &1, &2, press: press(c, w)),
          transcript: &Transcripts.session(transcripts, &1, &2),
          folds: fn -> Stream.rows(stream) end,
          look: &Inlet.look(inlet, &1.name, &1.release),
          word: &Mailbox.notify(mailbox, &1, &2, key: &3, kind: :notice, mode: :next_turn),
          resume: &resume_limited(mains, &1),
          go_on: &Delegates.go_on(delegates, &1, &2, &3, &4),
          room: &Mover.room(mover, &1.name),
          move: &Mover.move(mover, &1, &2, to: &3, act: &4),
          usage: fn -> Usage.readings(usage) end}
       end},
      # The healer of a background command that hangs after its delegate's report (F-184):
      # it reads `Stream`'s folds and ends a group by its record. A hung command writes
      # nothing, so no cue comes: it reads at the interval too (F-189's new-4).
      {:stuck_backgrounds,
       fn pid ->
         stream = pid.(:stream)

         {StuckBackgrounds,
          agents: w.agents,
          folds: fn -> with {:ok, %{rows: rows}} <- Stream.rows(stream), do: {:ok, rows} end,
          acts: pid.(:acts),
          watch: pid.(:watch),
          host: host,
          holder: w.holder,
          programs: w.programs,
          interval: every}
       end},
      # The detector of an agent's hooks gone quiet (F-184): shown only, with no remedy. A
      # silence sends no cue, so it reads at the interval too.
      {:hooks_silent,
       fn pid ->
         {HooksSilent,
          agents: w.agents,
          transcripts: pid.(:transcripts),
          intake_db: db,
          watch: pid.(:watch),
          host: host,
          interval: every}
       end},
      # The reader of a person's interventions (F-194): each a row in `Acts`, read from the
      # hooks' prompts and the transcripts' interrupt lines, for the metrics.
      {:interventions,
       fn pid ->
         {Interventions,
          [
            agents: w.agents,
            transcripts: pid.(:transcripts),
            intake: pid.(:intake),
            intake_db: db,
            mailbox_db: db,
            acts: pid.(:acts),
            host: host
          ] ++ place_every(c)}
       end},
      # The reader of lost logins in the hooks' rows (F-857): a session's `StopFailure` that
      # names `authentication_failed` marks its account, and its later `Stop` clears it.
      {:login_events, &login_events(c, db, &1)},
      # Who started each background command, and what still runs (F-888). A parked subagent's
      # commands are told of to its session; none is ended.
      {:backgrounds,
       fn pid ->
         mailbox = pid.(:mailbox)

         {Backgrounds,
          [
            intake: pid.(:intake),
            intake_db: db,
            db: db,
            agents: w.agents,
            host: host,
            holder: w.holder,
            programs: w.programs,
            tell: &Mailbox.notify(mailbox, &1, &2, [kind: :notice, mode: :next_turn] ++ &3),
            notify: notify,
            caf_run: Runs.wrapper(w.runs),
            runs: &Runs.Follow.called(pid.(:runs_follow), &1),
            open_runs: &Runs.Open.callers(open_runs(c, pid), &1),
            mark: &Runs.Follow.mark_cut(pid.(:runs_follow), &1),
            cuts: c.cuts,
            name: {:via, Elixir.Registry, {names(c.instance), :backgrounds}}
          ] ++ place_every(c)}
       end},
      {:hosts,
       fn _ -> {Hosts, hosts: c.hosts, dir: Config.path(c, "parts/hosts"), pool: c.pool} end},
      {:copies,
       fn _ ->
         {Copies,
          [dir: Config.path(c, "parts/copies"), programs: p, notify: notify] ++
            [checkouts: checkouts(c), setups: setups(c), keeps: keeps(c)] ++
            [numbers: numbers(c), in_use: &copies_in_use(c, &1)] ++
            git(c)}
       end},
      {:jobs,
       fn pid ->
         {Jobs,
          [
            dir: Config.path(c, Places.part(:jobs)),
            copies: pid.(:copies),
            hosts: hosts.(pid),
            # A late end is stored in its job's row, which `Jobs` marks told: the app's own
            # caller of the run reads it there, on the `jobs` cue.
            on_late_end: fn _late -> :ok end,
            # A job started by key wakes its starter once (F-576).
            on_end: &wake_starter(fn -> pid.(:mailbox) end, &1),
            scheduler: pid.(:scheduler),
            nice: Config.nices(c),
            hold_bound: c.hold_bound,
            acts: pid.(:acts)
          ] ++ jobs_pool(w) ++ notify_every}
       end},
      # Right after `Jobs`, whose rows it reads (F-456): at its start it follows every run on
      # another host still open, and tells each run's waiter its end through `Mailbox`.
      {:runs_follow,
       fn pid ->
         {
           Runs.Follow,
           # Where a stopped wrapper marks its run's cancel (F-879).
           dir: Config.path(c, Places.part(:runs)),
           jobs: pid.(:jobs),
           cancels: Runs.cancels(w.runs),
           owes: if(Backgrounds.Cuts.results(c.cuts), do: @results),
           tell: &tell_run(fn -> pid.(:mailbox) end, &1),
           notify: notify
         }
       end},
      # Right after `Jobs` and its follow, so `rest_for_one` stops it before `Jobs` and the hooks' listener:
      # its stop ends each run on another host's stream `ended unknown stopping`, the job left
      # running as a restart leaves it, before the listener would cut it (F-354).
      {:runs_drain, fn _ -> {Runs.Drain, timeout: drain_timeout(c)} end},
      # The app's results of the runs whose script a move cut, owed on the follow's rows (F-888).
      {:runs_results,
       fn pid ->
         jobs = pid.(:jobs)

         {
           Runs.Results,
           follow: pid.(:runs_follow),
           dir: Path.join(Config.path(c, Places.part(:runs)), "results"),
           log: &Jobs.log(jobs, &1, &2, max: @log_piece, timeout: @log_read),
           results: Backgrounds.Cuts.results(c.cuts)
         }
       end},
      {:services,
       fn pid ->
         {Services,
          [
            dir: Config.path(c, Places.part(:services)),
            copies: pid.(:copies),
            grants: grants,
            ended: &(ended_names(w, {:names, [&1]}) != []),
            hosts: hosts.(pid),
            workstation: host,
            acts: pid.(:acts),
            nice: Config.nice(c, nil),
            # F-710: a follow's fetch runs with the home's tool environment, its git
            # credentials; its swap or failure is a notice to the owner; and the poll catches
            # a merge no `merge` call woke, or one that met a follow under way.
            follow_env: c.env.tools,
            tell: &tell_service(fn -> pid.(:mailbox) end, &1, &2),
            follow_poll: @follow_poll
          ] ++ notify_every}
       end},
      # Right after `Services`, so `rest_for_one` ends the follows a merge woke (F-710) with
      # it; a follow's claim then goes at the next settle.
      {:follows, fn _ -> {Task.Supervisor, []} end},
      # What agents wait for (F-888), after `Services`: it reads the rows of `Jobs` and
      # its follow, and no part before it needs it.
      {:waits, &waits_part(c, w, notify, &1)},
      # Records (F-430): before `MCP`, whose `records` verb, the extension the library ships,
      # calls it when the app registers that extension. A hand move's mover is who the caller
      # is in the tree: the operator, a main session (no parent), or a delegate, who may not.
      # Its request rule (F-430b) reads `Intake`'s prompts and `Mailbox`'s rows, and keeps its
      # place in the prompts with the host's `Intake`. Its moves by events (F-431) read the
      # starts of `Delegates`' rows on their cues.
      {:records,
       fn pid ->
         {Records,
          db: db,
          notify: notify,
          role: role(grants),
          intake_db: db,
          mailbox_db: db,
          delegates_db: db,
          host: host,
          agent: &Sessions.Agents.by_session(w.agents, &1, &2),
          intake: fn -> pid.(:intake) end}
       end}
    ] ++
      repo_acts(c, w, grants) ++
      [
        # The app's extensions are made here, from the config's modules, each given the live
        # lookup of the parts.
        {:mcp,
         fn pid ->
           with {:ok, extensions} <- Config.extensions(c, pid),
                {:ok, merge} <- merger(c, p, pid),
                {:ok, unit_git} <- unit_git(c, p, pid, w) do
             {MCP,
              dir: Config.path(c, "parts/mcp"),
              port: c.ports.mcp,
              grants: grants,
              mailbox: {Mailbox, pid.(:mailbox)},
              delegates: {Delegates, pid.(:delegates)},
              services: {Services, pid.(:services)},
              workstation: host,
              tracker: {Tracker, pid.(:tracker)},
              stream: {Stream, pid.(:stream)},
              transcripts: {Transcripts, pid.(:transcripts)},
              place: &Sessions.Agents.place(w.agents, &1),
              live: &Sessions.Agents.live(w.agents, &1),
              last_run: &Sessions.Agents.last_run(w.agents, &1, :ended),
              tool_timeout: c.tool_timeout,
              margin: c.margin,
              efforts: ClaudeCLI.efforts(),
              acts: pid.(:acts),
              mover: {Mover, pid.(:mover)},
              sessions: {Sessions, pid.(:sessions)},
              costs: {TurnCosts, Config.path(c, Places.caf_db())},
              prompts: {Prompts, pid.(:prompts)},
              mains: {Mains, pid.(:mains)},
              refusals: {Refusals, pid.(:refusals)},
              scheduler: {Scheduler, pid.(:scheduler)},
              logins: {Logins, pid.(:logins)},
              tmux: w.tmux,
              release: &agent_release(w.agents, &1),
              extensions: extensions,
              loaded: c.loaded,
              widget_rules: c.widget_rules,
              host_reads: &host_reads(c, &1, &2, &3),
              host_interrupts: host_interrupts(c, pid.(:acts)),
              host_ends: host_ends(w, pid, notify),
              merge: merge,
              merged: &wake_follows(c, pid, &1),
              deps_bump: deps_bumper(c, p, pid),
              unit_git: unit_git,
              own: own(w, pid),
              backgrounds: {Backgrounds, pid.(:backgrounds)},
              waits: {Waits, pid.(:waits)},
              test_dbs: w.test_dbs && {TestDbs.Projects, w.test_dbs}}
           end
         end},
        {:mcp_http,
         fn pid ->
           plug = {MCP.Plug, mcp: pid.(:mcp), words: &host_words/1}
           listener(c, :mcp_http, plug: plug, port: c.ports.mcp)
         end},
        {:ends,
         fn pid ->
           ended = &ended_names(w, &1)
           sweep = &Sessions.sweep(pid.(:sessions), &1)
           tokens = &tidy_tokens(pid.(:mcp), &1)
           act = &owner_ended(pid.(:services), &1)
           {Ends, ended: ended, tokens: tokens, act: act, sweep: sweep}
         end},
        # An agent's pane as an app's open chat watches it (F-750). Its restart restarts only the
        # handover queue, which reads its own table again, the feed, and `Reconnects`, whose new
        # start tries each live agent once more; the agent rows give the release its running
        # session started with, on its own connection (F-768).
        {:pane_watch,
         fn _ ->
           {PaneWatch,
            tmux: w.tmux,
            locate: &pane_locate(c, w.pane_agents, &1),
            name: {:via, Elixir.Registry, {names(c.instance), :pane_watch}}}
         end}
      ] ++
      handover(c, w, notify) ++
      node_build(c, w) ++
      runs_weights(c, w) ++
      lender(c, w) ++
      [
        # F-895: the one writer of the accounts' settings while the tree runs. Nothing after it
        # calls it.
        {:settings, fn _ -> {Settings, settings(c, w, notify)} end},
        # Here, so its restart, a new file's included, restarts only `Reconnects` and the links. It
        # comes after `Sessions` and `Delegates`: their opens rewrite old rows unstamped, and the
        # feed reads the whole table when it starts (F-755b).
        {:feed_agents,
         fn _ ->
           {Feeds, path: db, host: host, registry: {names(c.instance), Feeds.key(:agents)}}
         end}
      ] ++ [reconnects(w, host, every)] ++ links(c, w, notify)
  end

  # F-891, unit 8f: how a node's hook asks the instance. It ends before `Intake` takes the wait as no
  # word of the rules, so the agent reads why its call was denied.
  defp ask_instance(c, w, pid) do
    ms = (c.parts[:intake][:tool_deadline] || Intake.tool_deadline()) - 500

    fn event ->
      fence = Sessions.Orders.fence(Sessions.Agents.get(w.agents, event.agent))
      HostRules.ask(pid.(:reads), event, fence, max(ms, 1))
    end
  end

  # F-891: the links to the hosts with a node, and no part when none has one. Last of all but its
  # detector (F-925) and what makes the calls that came, so its own end restarts no other part. Any
  # other part's restart starts it again, and its rows are in the store. Each host has the config's
  # `restarts` for itself, and its end is counted nowhere.
  defp links(c, w, notify) do
    links = fn pid ->
      told = fn event ->
        if cue = HostLinks.cue(event), do: notify.(cue)
        if host = HostLinks.moves(event), do: host_look(pid, host)
        :ok
      end

      # The app's own rule: a move's drain and a heavy command's lease are not that host's.
      rule = ToolHooks.callbacks(c.tool_hooks, pid)[:pre_tool_use]
      answers = &HostRules.answers(rule, fn name -> HostLinks.fence(w.host_agents, &1, name) end)
      hosts = HostLinks.options(c, w.db, pid.(:reaper), told, answers, w.heard)
      {Link.Hosts, hosts: hosts, restarts: c.restarts, notify: told}
    end

    stuck = fn pid ->
      links = pid.(:links)
      {StuckLinks, read: fn -> HostLinks.read(links) end, watch: pid.(:watch)}
    end

    write = fn links ->
      fn host, fun -> HostLinks.ask(links, host, &Link.write(&1, fun)) end
    end

    # F-891, unit 10: the leases of the commands that agents there run themselves.
    asker = fn pid ->
      {
        Runs.HostAsker,
        path: w.db,
        hosts: HostLinks.hosts(c.hosts),
        scheduler: fn -> pid.(:scheduler) end,
        entry: &own_entry(c, w, &1),
        write: write.(pid.(:links)),
        folders: %{at: run_folders(c, w), over: fn -> over(w.db) end},
        away: runs_away(c, w, pid)
      }
    end

    # F-891, unit 8: the calls of agents on those hosts.
    caller = fn pid ->
      {
        MCP.HostCaller,
        path: w.db,
        hosts: HostLinks.hosts(c.hosts),
        mcp: pid.(:mcp),
        mailbox: {Mailbox, pid.(:mailbox)},
        write: write.(pid.(:links)),
        fence: &HostLinks.fence/3,
        commit: &commit_here(c, w, pid, &1, &2, &3, &4)
      }
    end

    if HostLinks.hosts(c.hosts) == [],
      do: [],
      else: [
        {:links, links},
        {:host_caller, caller},
        {:host_asker, asker},
        {:host_reports, &host_reports(c, w, &1)},
        {:stuck_links, stuck},
        # Last, so its end restarts none of them. The others find it at each look.
        {:host_moves, &host_moves(c, w, notify, &1)}
      ]
  end

  # The bound of a find of a host's programs, for one step of a start or of a run there.
  @run_reach 15_000

  # F-891, unit 7f: what brings a start to its host, and what an agent there committed back here.
  defp host_moves(c, w, notify, pid) do
    parts = %{
      link: &Link.Hosts.part(pid.(:links), &1, :link),
      reach: &Hosts.reach(pid.(:hosts), &1, :reach, @run_reach),
      local: w.programs
    }

    {
      HostSeats.Moves,
      path: w.db,
      commit: c.commit,
      runs_with: c.runs_with || c.commit,
      every: 30_000,
      timeout: 300_000,
      watch: pid.(:watch),
      closed: &HostStarts.closed(pid.(:scheduler), &1),
      host: &HostStarts.now(c, parts, &1),
      first: &Delegates.HostReports.Rules.word(&1.id),
      notify: notify
    }
  end

  # A pass over the starts of `host`. A `Moves` that has not started yet begins with one of its own.
  defp host_look(pid, host) do
    if moves = pid.(:host_moves), do: HostSeats.Moves.look(moves, host)
    :ok
  end

  # What a start on another host needs (`Delegates`' `on_host:`), or nil when no host has a node.
  defp starts_there(c, w, pid) do
    if HostLinks.hosts(c.hosts) != [] do
      %{
        host: &HostStarts.asked(c, w.host_seats, pid.(:scheduler), &1),
        base: &HostStarts.base(c, w.programs, pid.(:reaper), &1),
        asked: &host_look(pid, &1)
      }
    end
  end

  # Whether the commit that a call from another host is about is here (`MCP.HostCaller`'s `commit:`).
  defp commit_here(c, w, pid, host, agent, commit, asked?) do
    place = fn _host, name ->
      with {:ok, project} <- HostStarts.project(c, name),
           do: {:ok, %{local: w.programs, project: project}}
    end

    opts = [place: place, look: &host_look(pid, &1), timeout: 10_000]
    HostSeats.Commits.look(w.host_seats, host, agent, commit, asked?, opts)
  end

  # F-891, unit 7f: the reports of the agents there, and their ends once they are finished. The bounds are
  # those of `Delegates`, and a config may set two of them.
  defp host_reports(c, w, pid) do
    bounds =
      Map.merge(
        Delegates.bounds(),
        Map.take(c.parts[:delegates] || %{}, [:end_bound, :stay_bound])
      )

    {
      Delegates.HostReports,
      path: w.db,
      mailbox: pid.(:mailbox),
      acts: pid.(:acts),
      every: 30_000,
      timeout: 5_000,
      runs: &Runs.Open.agent(open_runs(c, pid), &1, timeout: &2),
      run_ends: &Runs.Open.ends(open_runs(c, pid), &1, timeout: &2),
      calls: &MCP.HostCalls.open/4,
      end_bound: bounds.end_bound,
      open_bound: bounds.open_bound,
      stay_bound: bounds.stay_bound,
      link: link_of(pid)
    }
  end

  # A host's link now, or nil.
  defp link_of(pid) do
    fn host ->
      with {:ok, link} <- Link.Hosts.part(pid.(:links), host, :link), do: link, else: (_ -> nil)
    end
  end

  # What `end`, `agents` and `look` need of an agent on another host (`MCP`'s `host_ends:`).
  defp host_ends(%{host_seats: nil}, _pid, _notify), do: nil

  defp host_ends(%{host_seats: db}, pid, notify) do
    %{
      by: &Delegates.HostEnds.by(db, link_of(pid), &1, notify),
      finished: fn -> Delegates.HostEnds.finished(db) end,
      told: &Delegates.HostEnds.told(db, &1, &2)
    }
  end

  # What a run of an agent on another host needs to go to any host of the pool (`Runs.Elsewhere`). Each host's
  # programs are read when a run needs them, as `Hosts` finds them again.
  defp runs_away(c, w, pid) do
    out = Config.path(c, "parts/host-runs")
    there = fn host -> Hosts.reach(pid.(:hosts), host, :reach, @run_reach) end
    home = &Hosts.declare(c.hosts[&1]).node.home

    trees = fn host ->
      with {:ok, %{programs: programs}} <- there.(host),
           do: {:ok, node_trees(home.(host), programs)}
    end

    log = fn host ->
      with {:ok, %{programs: programs}} <- there.(host),
           do:
             {:ok, %{dir: node_logs(home.(host)), programs: programs, here: w.programs, out: out}}
    end

    source = fn %{host: host, run: run} ->
      with {:ok, at} <- trees.(host), do: HostGit.source(at.programs, Runs.RunTree.repo(at, run))
    end

    %{
      remote: Runs.Plug.init([secret: w.secret_check] ++ runs(w, pid)),
      place: &seat_place(c, w, &1),
      source: source,
      trees: trees,
      log: log,
      out: out,
      linked?: &heard?(w, &1)
    }
  end

  defp heard?(w, host), do: Link.Heard.known(w.heard, host) == :heard

  # The project of an agent on another host, by its start, and that project's repository here.
  defp seat_place(c, w, %{host: host, agent: agent}) do
    with %{project: project} <- HostSeats.newest(w.host_seats, host, agent),
         {:ok, %{repo: repo}} <- tidy_project(c, project) do
      {:ok, %{project: project, repo: repo}}
    else
      nil -> {:refused, {:no_seat, agent}}
      refused -> refused
    end
  end

  # Where the trees of runs that go to another host are here.
  defp run_folders(c, w),
    do: %{dir: Config.path(c, Places.run_folders()), programs: w.programs}

  # An agent on another host is over once none of its starts is open. A busy store raises, and says neither.
  # The connection is the caller's process's, for one look at all folders.
  defp over(path) do
    with {:ok, db} <- HostSeats.open(path), do: {:ok, &(not HostSeats.open?(db, &1))}
  end

  # What a command of an agent on another host needs, and where it may go: the app's list says it, never the node.
  # Only a heavy one is run so far.
  defp own_entry(c, w, %{class: "heavy", command: command}) do
    with {:ok, %{class: :heavy} = entry} <- Runs.entry(w.runs, command),
         {:ok, units} <- pool_units(c, :heavy, nil) do
      {:ok, entry |> Map.take([:needs, :key, :pool, :db, :forwards]) |> Map.put(:units, units)}
    else
      {:refused, _} = refused -> refused
      _ -> {:refused, :not_listed}
    end
  end

  defp own_entry(_c, _w, _row), do: {:refused, :not_on_this_host}

  defp shown?({_kind, %{remedy: remedy}}), do: remedy == nil

  # F-958: how an answer starts a host that is down, nil when no host has a node, so no prompt of an
  # older config is left. The links start after `Prompts`, so they are found at each call.
  defp restart(c, pid) do
    if HostLinks.hosts(c.hosts) != [],
      do: fn host, at, who ->
        HostLinks.start(pid.(:links), pid.(:acts), host, at, who)
      end
  end

  # F-929: how the mail reaches agents on other hosts, nil when no host has a node. Every agent is
  # still here.
  defp mail(c, w, pid) do
    if HostLinks.hosts(c.hosts) != [] do
      write = host_order(pid)

      order = fn host, order ->
        write.(host, fn db -> Sessions.Hosts.orders(db, host, [order]) end)
      end

      %{home: &HostSeats.home(w.host_seats, &1), order: order}
    end
  end

  # Stores orders for a host. The links start after the parts that ask, so they are found at each call.
  defp host_order(pid),
    do: fn host, orders -> HostLinks.ask(pid.(:links), host, &Link.write(&1, orders)) end

  # F-891: the logins lent to the hosts with a node, and no part when none is.
  defp lender(c, w) do
    lent = for {host, %{lend: names, node: node}} <- c.hosts, do: {host, node.home, names}
    homes = for {host, home, names} <- lent, into: %{}, do: {host, %{home: home, accounts: names}}
    loans = for {host, _, names} <- lent, a <- names, do: %{host: host, account: a}

    lender = fn pid ->
      {
        Logins.Lender,
        # The check makes a login the service refused a prompt.
        db: w.db,
        loans: loans,
        file: fn account ->
          with {:ok, dir} <- Accounts.config_dir(w.accounts, account),
               do: {:ok, Logins.Lent.file(dir)}
        end,
        send: &lend(pid.(:hosts), pid.(:reaper), homes, &1, &2),
        renew: fn account ->
          answer = renew_login(c, w, account)
          Logins.recheck(pid.(:logins), account)
          answer
        end
      }
    end

    if loans == [], do: [], else: [{:lender, lender}]
  end

  defp lend(hosts, reaper, homes, %{host: host, account: account}, numbered) do
    %{home: home, accounts: names} = homes[host]

    with {:ok, %{programs: programs}} <- Hosts.reach(hosts, host, :reach, 30_000),
         {:ok, there} <- Accounts.new(home, names),
         {:ok, dir} <- Accounts.config_dir(there, account) do
      Logins.Lent.send(programs, dir, numbered, timeout: 30_000, reaper: reaper)
    end
  end

  # F-720b: after the listener and the feed, with only the links behind it. A start of `mcp_http` so starts
  # it again, which is what makes every live interactive agent due, and its own end restarts only
  # the links. A restart of the feed starts it again too. Its tries are its own processes, so
  # its start holds up no part.
  defp reconnects(w, host, every) do
    {:reconnects,
     fn pid ->
       mailbox = pid.(:mailbox)

       {Reconnects,
        live: fn -> live_interactive(w.agents) end,
        reconnect: &Mailbox.reconnect_mcp(mailbox, &1, :all),
        acts: pid.(:acts),
        actor: "reconnects:#{host}",
        interval: every}
     end}
  end

  # The agents whose session runs Claude Code on a screen, so `/mcp reconnect` can be typed.
  defp live_interactive(agents) do
    # F-860e: `active?/1` takes no ended row.
    for row <- Sessions.Agents.live(agents),
        Sessions.Agents.active?(row),
        Sessions.Agents.running?(row),
        not Sessions.Agents.headless?(row),
        do: row.name
  end

  # F-788: the handover queue, so its end restarts only the feed and `Reconnects`. With no
  # `handover` in the config there is none. Its rows are its own table's in the home's file.
  defp handover(%Config{handover: nil}, _w, _notify), do: []

  defp handover(c, w, notify) do
    {:ok, config} = Handover.Config.new(c.handover)

    [
      {:handover,
       fn pid ->
         {Handover,
          config: config,
          db: w.db,
          host: c.workstation,
          notify: notify,
          read: &handover_reading(w, pid, &1),
          safe: &handover_safe/1,
          refresh: &handover_refresh(w, pid, &1, &2, &3),
          settings: fn -> settings_state(c) end,
          act: &handover_act(pid, &1)}
       end}
    ]
  end

  # Only where a run is given a weight, there is one to take back (F-1004).
  defp runs_weights(c, w) do
    if weight(c) == %{} do
      []
    else
      [
        {:runs_weights,
         fn pid ->
           {Runs.Weights, holder: w.holder, lease: &Scheduler.lease(pid.(:scheduler), &1)}
         end}
      ]
    end
  end

  # The weights this host can give.
  defp weight(c) do
    case Config.weights(c) do
      {:ok, weight} -> weight
      {:unsupported, _scope} -> %{}
    end
  end

  defp say_weight(c) do
    with {:unsupported, {:scope, scope}} <- Config.weights(c) do
      Logger.warning(
        "caf: `weight` does nothing on this host: its `scope` is #{inspect(scope)}, and only " <>
          ":systemd_user has a processor weight"
      )
    end
  end

  # F-891: the builds of a host's node, after `Jobs`, which runs them. It knows only the hosts a node
  # is to run on, so a build for any other is refused `not_a_node`.
  defp node_build(%Config{node_build: nil}, _w), do: []

  defp node_build(c, w) do
    homes = node_homes(c)

    [
      {:node_build,
       fn pid ->
         {Builder,
          dir: Config.path(c, "parts/node-builds"),
          config: c.node_build,
          repo: checkouts(c)[c.node_build.project],
          programs: w.programs,
          jobs: pid.(:jobs),
          hosts: Map.new(homes, fn {name, _} -> {name, %{hosts: pid.(:hosts)}} end),
          homes: homes,
          scheduler: pid.(:scheduler),
          reaper: pid.(:reaper)}
       end}
    ]
  end

  # The hosts a node is to run on, each to the node's home there: the one place that reads it.
  defp node_homes(c),
    do: for({name, %{node: %{home: home}}} <- c.hosts, into: %{}, do: {name, home})

  @doc """
  The handover queue's `safe:` (F-788), a pre-check of a safe moment from an agent's `Registry`
  row: safe only between turns (`idle`), as `Sessions.stop/3` stops only then. A background
  command (`shell`) is not safe, since the stop refuses it `{:not_idle, "shell"}`; the
  pre-check names no pid or command, the stop's refusal does. The `Mover`'s stop stays the
  judge of the rest (a draft, a row sending, an open call).

      iex> CodingAgentFramework.handover_safe(%{alive: :live, status: "idle"})
      :safe
      iex> CodingAgentFramework.handover_safe(%{alive: :live, status: "shell"})
      {:not_safe, {:background, nil, nil}}
      iex> CodingAgentFramework.handover_safe(%{alive: :live, status: "busy"})
      {:not_safe, :turn}
  """
  @spec handover_safe(map | nil) :: :safe | {:not_safe, term}
  def handover_safe(reading) do
    case reading && Sessions.Turn.file_state(reading) do
      :idle -> :safe
      :background -> {:not_safe, {:background, nil, nil}}
      :waiting -> {:not_safe, :dialog}
      _other -> {:not_safe, :turn}
    end
  end

  # The queue's ask: the `Mover`'s refresh under the attempt's key, to the target's account when
  # the app names one. A `Mover` not started yet is an unknown answer, asked again later.
  defp handover_refresh(w, pid, agent, target, key) do
    case {pid.(:mover), handover_program(w, agent, target)} do
      {nil, _} ->
        {:unknown, :no_mover}

      {mover, {:ok, program, opts}} ->
        Mover.refresh(mover, "handover", agent, program, [key: key] ++ opts)

      {_mover, refused} ->
        refused
    end
  end

  # A restart in place (F-895) names the agent's own row's words: its model may be a word
  # (`opus`), where the target has the full id. A row of another release or account is no restart.
  defp handover_program(w, agent, %{restart: true} = target) do
    case Sessions.Agents.get(w.agents, agent) do
      nil ->
        {:refused, :no_session}

      row ->
        if row.release == target.release and target.account in [nil, row.account],
          do: {:ok, Map.take(row, [:release, :model]), [restart: true]},
          else: {:refused, {:not_a_restart, Map.take(row, [:release, :model, :account])}}
    end
  end

  defp handover_program(_w, _agent, target) do
    account = if target.account, do: [account: target.account], else: []
    {:ok, Map.take(target, [:release, :model]), account}
  end

  # The act claimed under a key, as `Handover.outcome/1` takes it, or nil.
  defp handover_act(pid, key) do
    with acts when acts != nil <- pid.(:acts) || {:unknown, :no_acts},
         {:ok, rows} <- Acts.rows(acts, state: key) do
      {:ok, rows |> List.last() |> handover_act_row()}
    else
      {_, why} -> {:unknown, why}
    end
  end

  defp handover_act_row(nil), do: nil

  defp handover_act_row(row) do
    fields = %{reason: decoded(row.reason), answer: decoded(row.answer)}
    row |> Map.take([:id, :status, :outcome]) |> Map.merge(fields)
  end

  # A ledger's text as the term it encodes; a text that is no JSON (an atom's name) as it is.
  defp decoded(nil), do: nil

  defp decoded(text) do
    case JSON.decode(text) do
      {:ok, value} -> value
      {:error, _} -> text
    end
  end

  # The `Mover`'s `facts:` (F-788): what a refresh's new process shows now,
  # read as the queue reads an agent.
  defp refresh_facts(w, pid, row) do
    case handover_reading(w, pid, row.name) do
      {:ok, reading} -> Handover.Facts.reported(reading)
      {:unknown, why} -> {:not_read, why}
    end
  end

  # An agent's facts as `Handover.Facts.read/3` reads them: its `Registry` row, the account its
  # own row names added, or nil when it does not run. A `Registry` that answers anything else
  # is not a fact: the queue reads again later.
  defp handover_reading(w, pid, name) do
    with %{} = row <- Sessions.Agents.get(w.agents, name),
         true <- Sessions.Agents.running?(row),
         {:ok, %{rows: files}} <- Registry.rows(pid.(:registry), row.account) do
      file = Sessions.Turn.file(row, files)

      case Sessions.Turn.behind(row, file, System.os_time(:millisecond)) do
        nil -> {:ok, nil}
        file -> {:ok, Map.put(file, :account, row.account)}
      end
    else
      nil -> {:ok, nil}
      false -> {:ok, nil}
      :unread -> {:unknown, :registry_unread}
      other -> {:unknown, {:registry, other}}
    end
  end

  # F-311: what keeps agent `name`'s worktree besides its agent, each part's own rows read
  # read-only: its live jobs and services, and its copies whose turn is held. A read that
  # fails keeps the tree.
  defp worktree_uses(c, %{project: project, name: name, path: path}) do
    reads = [
      {Places.db(:jobs), "jobs", &Jobs.Table.live(&1, path), &"job #{&1.id}"},
      {Places.db(:services), "services", &Services.Table.live(&1, path), &"service #{&1.name}"},
      {"parts/copies/copies.db", "copies", &Copies.Table.live(&1, project, name),
       &"copy on #{&1.host}"}
    ]

    Enum.reduce_while(reads, {:ok, []}, fn {file, table, read, label}, {:ok, used} ->
      case Store.read_only(Config.path(c, file), table, [], read) do
        {:ok, rows} -> {:cont, {:ok, used ++ Enum.map(rows, label)}}
        refused -> {:halt, refused}
      end
    end)
  end

  # F-667: the copies of `host` a job or service may still run in, each part's own rows read
  # read-only, which eviction keeps. A read that fails is unknown, and the pass removes nothing.
  # A tree with no agents has no `Services`, nor their file, and its home never had one (F-214).
  defp copies_in_use(c, host) do
    services = {Places.db(:services), "services", &Services.Table.live_copies(&1, host)}

    reads =
      [{Places.db(:jobs), "jobs", &Jobs.Table.live_copies(&1, host)}] ++
        if(c.agents, do: [services], else: [])

    Enum.reduce_while(reads, {:ok, []}, fn {file, table, read}, {:ok, used} ->
      case Store.read_only(Config.path(c, file), table, [], read) do
        {:ok, copies} -> {:cont, {:ok, used ++ copies}}
        {_refused, why} -> {:halt, {:unknown, {table, why}}}
      end
    end)
  end

  # F-689: a heavy run holds its lease (`Scheduler.Table.unreleased/1`, read-only): refused with
  # their ids, so the tidy pass waits for the next ask.
  defp heavy_held(c) do
    read = fn db -> for %{class: "heavy", id: id} <- Scheduler.Table.unreleased(db), do: id end

    case Store.read_only(Config.path(c, Places.caf_db()), "leases", [], read) do
      {:ok, []} -> :ok
      {:ok, ids} -> {:refused, {:held, ids}}
      other -> other
    end
  end

  defp tidy_project(c, project) do
    with {:ok, data} <- Map.fetch(c.projects, project),
         %{repo: repo} = p when is_binary(repo) <- Mains.project(c.home, project, data),
         do: {:ok, p},
         else: (_ -> {:refused, {:no_project, project}})
  end

  # F-323: a swept tree's copies on every host, each removed by the sweep as an act of its own,
  # and the project's nested checkout copies whose folder is gone (F-460). The numbered copies stay and
  # forget the tree (F-923). `pid.(:copies)` is read at the sweep, since `Copies` starts after
  # `Sessions`.
  defp worktree_copies(c, config, %{project: project} = tree) do
    checkout =
      with {:ok, data} <- Map.fetch(c.projects, project),
           repo when is_binary(repo) <- Mains.project(c.home, project, data).repo,
           do: repo,
           else: (_ -> nil)

    Copies.Held.swept(config, tree, checkout, @copy_removal)
  end

  # The tables the `Tracker` reads: the lease parts' always, the agents' parts' when they run.
  defp sources(%{c: c, db: db} = w) do
    on = [db: db, host: c.workstation]

    [
      {Tracker.TableSource, [table: Scheduler.Table] ++ on},
      {Tracker.TableSource, [table: Acts.Table] ++ on ++ [instance: c.instance]},
      {Tracker.TableSource,
       table: Jobs.Table, db: Config.path(c, Places.db(:jobs)), host: c.workstation},
      {Tracker.TableSource,
       table: Copies.Table, db: Config.path(c, "parts/copies/copies.db"), host: c.workstation}
    ] ++ if(c.agents, do: agent_sources(w, on) ++ host_sources(w), else: [])
  end

  # One for each host with a node, and for each that left the config and had an agent.
  defp host_sources(%{host_seats: nil}), do: []

  defp host_sources(%{host_seats: seats, c: c, db: db}) do
    for host <- Enum.uniq(HostLinks.hosts(c.hosts) ++ HostSeats.hosts(seats)),
        do: {HostAgentsSource, db: db, host: host}
  end

  defp agent_sources(%{c: c, tmux: tmux}, on) do
    {_, server} = Tmux.key(tmux)

    kinds = [
      {Tracker.TableSource, table: Registry.Table},
      {Tracker.TableSource, table: Transcripts.Table},
      {Tracker.TableSource, table: Usage.Table},
      {Tracker.TableSource, table: Intake.Table}
    ]

    for(a <- c.accounts, {k, table} <- kinds, do: {k, table ++ on ++ [account: a]}) ++
      [
        {Tracker.TableSource, [table: Stream.Table] ++ on},
        {Tracker.TableSource, [table: Sessions.Table] ++ on},
        {Tracker.TableSource, [table: Delegates.Table] ++ on},
        {Tracker.TableSource, [table: Mains.Table] ++ on},
        {Tracker.TableSource, table: Waits.Table, db: waits_db(c), host: c.workstation},
        {Tracker.TableSource, [table: TurnCosts] ++ on},
        {Tracker.TableSource, [table: TmuxSampler.Table] ++ on ++ [server: server]}
      ]
  end

  # Who the `Scheduler` asks whether a lease's work ended, by the holder's kind. A tree that
  # runs no agent has only jobs. A home an agentful tree used is never given to it (`Home`,
  # F-214), so no delegate's, main's or run's lease is left that nobody asks about.
  defp holders(%{c: %Config{agents: false}} = w),
    do: %{"job" => &Jobs.Work.states(w.jobs_work, &1)}

  defp holders(w) do
    %{
      "delegate" => &Delegates.Work.states(w.work, &1),
      "job" => &Jobs.Work.states(w.jobs_work, &1),
      "main" => &Mains.Work.states(w.mains_work, &1),
      "run" => &Runs.states(w.runs, &1),
      "host_run" => &Runs.HostRuns.states(w.host_runs, &1)
    }
  end

  # An account's usage, read before a start on it; a tree with no agent starts on none.
  defp allowance(%{c: %Config{agents: false}}), do: []
  defp allowance(w), do: [allowance: &Usage.Allowance.check(w.allowance, &1)]

  # A moved agent's launch on its new account: a delegate's as `Delegates` keeps it, a main
  # session's from the config, each with a new MCP config. The row's own options are its own.
  # Both calls share the `Mover`'s one bound (`timeout:`, F-581). A refresh's `program:` is
  # checked first, so a refused one issues nothing (`program_launch/2`). A way back's program
  # is never refused: it comes home on the old path or on the instance's own (`back_program/4`).
  defp launch(c, w, pid, row, opts) do
    timeout = Keyword.fetch!(opts, :timeout)
    by = System.monotonic_time(:millisecond) + timeout

    program =
      cond do
        opts[:back] ->
          {:ok, back_program(w.programs.host, c.claude, opts[:program], opts[:gone])}

        p = opts[:program] ->
          program_launch(c.handover, p)

        true ->
          {:ok, []}
      end

    with {:ok, program} <- program,
         {:ok, launch} <- launch_base(c, pid, row, timeout) do
      left = [timeout: max(by - System.monotonic_time(:millisecond), 0)]
      # `MCP` starts after `Mover`: a resume a restart left waits for it, and is not refused.
      mcp = if mcp = pid.(:mcp), do: issue(mcp, row.name, left), else: {:unknown, :no_mcp}

      with {:ok, mcp} <- mcp do
        launch = launch |> Keyword.merge(program) |> Keyword.merge(tool_timeout: c.tool_timeout)
        {:ok, Keyword.put(launch, :mcp, mcp)}
      end
    end
  end

  defp launch_base(_c, pid, %{kind: "delegate"} = row, timeout),
    do: Delegates.launch(pid.(:delegates), row.name, timeout: timeout)

  defp launch_base(c, _pid, row, _timeout),
    do: {:ok, [role: :parent, cwd: row.cwd, claude: c.claude, env: c.env]}

  @doc """
  The launch options a refresh's `program:` asks for (F-788): its `model:`, the way back's
  `effort:` too, and the program named back, so the `Mover` knows what starts. The instance
  has one `claude` binary, of the release its `handover` declares, so a program of any other
  release is refused `{:not_installed, release}`, and with no `handover` every one is.

      iex> handover = %{release: "2.1.330"}
      iex> CodingAgentFramework.program_launch(handover, %{release: "2.1.330", model: "m-2"})
      {:ok, [model: "m-2", program: %{release: "2.1.330", model: "m-2"}]}
      iex> CodingAgentFramework.program_launch(handover, %{release: "2.1.322", model: "m-1"})
      {:refused, {:not_installed, "2.1.322"}}
  """
  @spec program_launch(map | nil, map) :: {:ok, keyword} | {:refused, {:not_installed, term}}
  def program_launch(%{release: release}, %{release: release, model: model} = program) do
    effort = if effort = program[:effort], do: [effort: effort], else: []
    {:ok, [model: model] ++ effort ++ [program: Map.take(program, [:release, :model])]}
  end

  def program_launch(_handover, program), do: {:refused, {:not_installed, program[:release]}}

  # The `Mover`'s `programs:`: the forward launch's check, read before the stop.
  defp launchable(c, program) do
    with {:ok, _} <- program_launch(c.handover, program), do: :ok
  end

  @doc """
  What a refresh's way back launches (F-788, `Move.tla`'s BackProgram), with the old model and
  effort. `program` is the old one, with `claude:`, the path its last start ran. That path runs
  again when its `--version` on `host` still reads the old release (`Sessions.read_release/2`),
  read here at the way back, since the path may lead elsewhere by now (a link to a new
  release, say). Otherwise the old program is gone, and `installed`, the instance's own binary,
  runs: the program named back says why, `gone:`, and the release `installed` reads (nil when
  unread). The reasons: `:no_path` (the row kept none), `{:reports, release}`, `{:unread, why}`
  (a file not there or not run, or a read that failed or ran out of time), or `gone` given, as
  `{:vanished, path}` once a resume found the old path gone.

      old = %{release: "2.1.322", model: "m-1", effort: "high", claude: nil}
      CodingAgentFramework.back_program(host, "/srv/bin/claude", old, nil)
      #=> [claude: "/srv/bin/claude", model: "m-1", effort: "high",
      #=>  program: %{release: "2.1.330", model: "m-1", gone: :no_path}]
  """
  @spec back_program(term, String.t(), map, term) :: keyword
  def back_program(host, installed, %{release: release, model: model} = program, gone) do
    effort = if effort = program[:effort], do: [effort: effort], else: []
    path = program[:claude]

    case gone || old_gone(host, path, release) do
      nil ->
        [claude: path, model: model] ++ effort ++ [program: %{release: release, model: model}]

      gone ->
        ran =
          case Sessions.read_release(host, installed) do
            {:ok, ran} -> ran
            {:unknown, _} -> nil
          end

        [claude: installed, model: model] ++
          effort ++ [program: %{release: ran, model: model, gone: gone}]
    end
  end

  defp old_gone(_host, nil, _release), do: :no_path

  defp old_gone(host, path, release) do
    case Sessions.read_release(host, path) do
      {:ok, ^release} -> nil
      {:ok, other} -> {:reports, other}
      {:unknown, why} -> {:unread, why}
    end
  end

  # A limited agent whose process is gone, at its reset (F-186): a main is resumed through
  # `Mains`, under its lease, its word the resume's first row. A delegate's word and resume are
  # `Delegates.go_on/5`'s (`go_on:`).
  defp resume_limited(mains, %{kind: "main", name: name}), do: Mains.resume_main(mains, name)
  defp resume_limited(_mains, _row), do: :none

  @doc """
  What the `Scheduler` leases: the config's `resources` (an agent's seat, a heavy run's slot),
  and each project's landing lock, `land:<project>`, one at a time.

      iex> {:ok, c} = CodingAgentFramework.Config.new(home: "/srv/caf", instance: "a",
      ...>   programs: %{}, accounts: [], ports: %{intake: 1, mcp: 2}, claude: "/bin/claude",
      ...>   env: %{path: "/bin"}, user: "me", projects: %{"web" => %{}})
      iex> CodingAgentFramework.resources(c)
      %{"land:web" => 1, "seat" => 4, "slot" => 2}
  """
  @spec resources(Config.t()) :: %{String.t() => pos_integer}
  def resources(%Config{} = c),
    do: Map.merge(Map.new(Map.keys(c.projects), &{"land:" <> &1, 1}), c.resources)

  @doc """
  The units a job asks for, by the class its caller names: the config's `job_lease` for the
  class, and for a landing also its project's landing lock, all in one gang lease.

      iex> {:ok, c} = CodingAgentFramework.Config.new(home: "/srv/caf", instance: "a",
      ...>   programs: %{}, accounts: [], ports: %{intake: 1, mcp: 2}, claude: "/bin/claude",
      ...>   env: %{path: "/bin"}, user: "me", projects: %{"web" => %{}})
      iex> CodingAgentFramework.job_units(c, :landing, "web")
      {:ok, %{"land:web" => 1, "slot" => 1}}
      iex> CodingAgentFramework.job_units(c, :heavy, "web")
      {:ok, %{"slot" => 1}}
      iex> CodingAgentFramework.job_units(c, :landing, "mobile")
      {:refused, {:no_project, "mobile"}}
  """
  @spec job_units(Config.t(), atom, String.t()) :: {:ok, map} | {:refused, term}
  def job_units(%Config{} = c, class, project) do
    units = Map.fetch!(c.job_lease, class)

    cond do
      class != :landing -> {:ok, units}
      Map.has_key?(c.projects, project) -> {:ok, Map.put(units, "land:" <> project, 1)}
      true -> {:refused, {:no_project, project}}
    end
  end

  @doc """
  The units a pool run asks for (F-623, `Pool.tla`'s `WsUnitsOwn`): a job's units less its
  class's `job_lease`, which is a host's room. So a heavy pool run asks for none, and a pool
  landing for its project's landing lock alone. The grant takes the room itself: none of the
  workstation's on a remote member, and its `job_lease.heavy` on the workstation (F-619).

      iex> {:ok, c} = CodingAgentFramework.Config.new(home: "/srv/caf", instance: "a",
      ...>   programs: %{}, accounts: [], ports: %{intake: 1, mcp: 2}, claude: "/bin/claude",
      ...>   env: %{path: "/bin"}, user: "me", projects: %{"web" => %{}})
      iex> CodingAgentFramework.pool_units(c, :heavy, "web")
      {:ok, %{}}
      iex> CodingAgentFramework.pool_units(c, :landing, "web")
      {:ok, %{"land:web" => 1}}
  """
  @spec pool_units(Config.t(), atom, String.t() | nil) :: {:ok, map} | {:refused, term}
  def pool_units(%Config{} = c, class, project) do
    with {:ok, units} <- job_units(c, class, project),
         do: {:ok, Map.drop(units, Map.keys(Map.fetch!(c.job_lease, class)))}
  end

  # A heavy command's units, by its class and its project, as a job's are: its agent's, or for
  # a run no agent asks for, its folder's, the place `Runs.Plug` read once from `run_place/4`
  # (F-315). A landing from a folder the framework does not know is refused with the folder's
  # reason; other classes need no project. `kind` is `:job`, the units of `job_units/3`, or
  # `:pool`, those of `pool_units/3`.
  defp run_units(kind, c, w, class, agent, place) do
    units_of = if kind == :pool, do: &pool_units/3, else: &job_units/3

    case {Sessions.Agents.get(w.agents, agent), place} do
      {nil, {:ok, %{project: project}}} -> units_of.(c, class, project)
      {nil, {:refused, why}} when class == :landing -> {:refused, why}
      {nil, _none} -> units_of.(c, class, nil)
      {row, _place} -> units_of.(c, class, Map.get(row, :project))
    end
  end

  # Where a heavy run on another host works: an agent's place, or, for a run no agent asks for
  # (the app's own, F-304), the wrapper's folder when it is one the framework knows, the ones
  # the trust rule names (F-286): a configured project's checkout or a worktree under the home.
  defp run_place(w, known, agent, cwd) do
    case Sessions.Agents.get(w.agents, agent) do
      nil -> Runs.folder(known, cwd)
      _agent -> Sessions.Agents.place(w.agents, agent)
    end
  end

  # Each project's checkout path, whose last folder names its own tree in every copy (F-615).
  defp checkouts(c) do
    for {name, data} <- c.projects, into: %{}, do: {name, Mains.project(c.home, name, data).repo}
  end

  # Each project's setup steps in its copies (F-617), as `Config.new/1` checked them.
  defp setups(c) do
    for {name, %{copy_setup: setup}} when setup != nil <- c.projects, into: %{}, do: {name, setup}
  end

  # What stays in each project's numbered copies (F-923), as `Config.new/1` checked it.
  defp keeps(c) do
    for {name, %{copy_keep: keep}} when keep != nil <- c.projects, into: %{}, do: {name, keep}
  end

  # How many numbered copies of each project a host keeps (F-923), as `Config.new/1` checked it.
  defp numbers(c) do
    for {name, %{copies: n}} when n != nil <- c.projects, into: %{}, do: {name, n}
  end

  # The folders a run no agent asks for may be placed by, each root resolved once (F-307).
  defp run_known(c) do
    checkouts =
      for {name, data} <- c.projects,
          repo = Mains.project(c.home, name, data).repo,
          into: %{},
          do: {repo, name}

    Runs.known(checkouts, Path.join(c.home, "worktrees"), Map.keys(c.projects))
  end

  # Stall times where the host has them, the kernel's memory-pressure level on macOS; elsewhere
  # no pressure gate, only the static capacities.
  defp pressure(%Config{pressure: nil}, p) do
    cond do
      File.dir?("/proc/pressure") ->
        [source: :psi]

      Programs.os(p) == :darwin and match?({:ok, _}, Programs.fetch(p, :sysctl)) ->
        {:ok, sysctl} = Programs.fetch(p, :sysctl)
        args = ["-n", "kern.memorystatus_vm_pressure_level"]

        read = fn ->
          Scheduler.Pressure.sysctl(Shell.run(p.host, sysctl, args, timeout: 5_000))
        end

        [source: {:level, read}, name: "sysctl kern.memorystatus_vm_pressure_level"]

      true ->
        [source: :none]
    end
  end

  defp pressure(%Config{pressure: pressure}, _p), do: pressure

  # What every part that picks an account is handed as its `usable:` (F-207): the framework's
  # check first (prepared, logged in), then the app's, the config's `usable`. An account is
  # usable only if both say so, and the first to refuse is the answer. The app's callback is
  # given the live lookup of the parts, called at each check.
  defp usable(c, w, pid) do
    fn name ->
      with {:ok, account} <- Logins.usable(pid.(:logins), w.accounts, name),
           :ok <- Usable.check(c.usable, name, pid) do
        {:ok, account}
      end
    end
  end

  # The accounts that each pick for a delegate leaves out (F-1074), read at each. It is no part of
  # `usable/3`: a resume reads that too, and a delegate stays on the account it runs on.
  defp kept(c, w, pid),
    do: fn -> Usable.kept(c.usable, pid, fn -> Mains.Work.accounts(w.mains_work) end) end

  # F-642: the commit a delegate's worktree is at as its report or reply goes, which the row
  # names. Through `env`, with the git variables unset, so the caller's own repository is never
  # the one read.
  defp worktree_head(w, path, timeout) do
    with {:ok, %{env: env, git: git}} <- Programs.take(w.programs, [:env, :git]),
         args = Shell.git_env() ++ [git, "-C", path, "rev-parse", "--verify", "-q", "HEAD"],
         {:ok, %{status: 0, output: out}} <-
           Shell.run(w.programs.host, env, args, timeout: timeout) do
      {:ok, String.trim(out)}
    end
  end

  # `claude auth status` on an account, with the launch's own environment (F-181): what
  # `Logins` checks before a start or a resume. Bounded, as every run is.
  defp auth_status(c, w, name) do
    with {:ok, account} <- Accounts.ready(w.accounts, name),
         {:ok, %{argv: argv, env: env}} <-
           ClaudeCLI.auth_status(account,
             claude: c.claude,
             env: c.env,
             tool_timeout: c.tool_timeout
           ),
         {:ok, %{env: env_program}} <- Programs.take(w.programs, [:env]) do
      vars = Enum.map(env, fn {k, v} -> "#{k}=#{v}" end)
      Shell.run(w.programs.host, env_program, ["-i" | vars] ++ argv, timeout: 30_000)
    end
  end

  # The run of Claude Code that renews an account's login (F-891), on the launch's own environment.
  # Its stdin is empty, as in the recording that chose it.
  defp renew_login(c, w, name) do
    opts = [claude: c.claude, env: c.env, tool_timeout: c.tool_timeout]

    with {:ok, account} <- Accounts.ready(w.accounts, name),
         {:ok, %{argv: argv, env: env}} <- ClaudeCLI.renew(account, opts),
         {:ok, %{env: env_program, sh: sh}} <- Programs.take(w.programs, [:env, :sh]) do
      vars = Enum.map(env, fn {k, v} -> "#{k}=#{v}" end)
      closed = [sh, "-c", ~S(exec "$@" < /dev/null), "caf-renew"]
      Shell.run(w.programs.host, env_program, ["-i" | vars] ++ closed ++ argv, timeout: 60_000)
    end
  end

  # `claude auth login` on an account, with the launch's own environment (F-482): `Logins` runs it
  # in a window of its own. Not `Accounts.ready/2`: an account never prepared may log in too.
  defp auth_login(c, w, name) do
    with {:ok, dir} <- Accounts.config_dir(w.accounts, name),
         {:ok, %{argv: argv, env: env}} <-
           ClaudeCLI.auth_login(Accounts.Account.at(name, dir),
             claude: c.claude,
             env: c.env,
             tool_timeout: c.tool_timeout
           ),
         {:ok, %{env: env_program}} <- Programs.take(w.programs, [:env]) do
      {:ok, [env_program, "-i" | Enum.map(env, fn {k, v} -> "#{k}=#{v}" end)] ++ argv}
    end
  end

  # The shell a login's window runs its command under; nil leaves `login_start` refused.
  defp login_sh(programs) do
    case Programs.fetch(programs, :sh) do
      {:ok, sh} -> sh
      _ -> nil
    end
  end

  # The release an agent's session runs, which `screen` reads its capture with (F-447).
  defp agent_release(agents, name) do
    case Sessions.Agents.get(agents, name) do
      %{release: release} -> release
      nil -> nil
    end
  end

  defp issue(mcp, agent, opts \\ [])
  defp issue(nil, _agent, _opts), do: {:refused, :no_mcp}
  defp issue(mcp, agent, opts), do: MCP.issue(mcp, agent, opts)

  # A token that stays is refused all the same, and the tree's next start tidies it again.
  defp tidy_tokens(mcp, agents) do
    failed = Enum.reject(MCP.tidy(mcp, agents), &(elem(&1, 1) in [:removed, :kept]))

    if failed != [] do
      some = inspect(Enum.take(failed, 5))
      Logger.warning("caf: #{length(failed)} tokens of runs that are over stay, such as #{some}")
    end
  end

  defp owner_ended(services, owner) do
    case Services.owner_ended(services, owner) do
      {:ok, _} -> :ok
      other -> Logger.warning("caf: services of #{owner}, who ended: #{inspect(other)}")
    end
  end

  # A table the supervisor took with it reads as no process: a cue must not raise.
  defp lookup(tab, key) do
    case :ets.lookup(tab, key) do
      [{^key, pid}] -> pid
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  # F-895: a tree start declares the config, and says so when that replaces an act.
  defp declare(c) do
    at = %{db: home_db(c), host: c.workstation}
    now = System.os_time(:millisecond)
    Accounts.Declared.start(at, c.claude_settings, c.claude_settings_by_kind, now)
  end

  # What an account's files are written from, at a tree start and at an act.
  defp account_data(c, programs, secret, declared) do
    tools = [:pre_tool_use | Config.hooks(c) -- [:pre_tool_use]]
    intake = %{port: c.ports.intake, secret: secret, secret_file: c.secret_file, tools: tools}
    # On a node the tool hook refuses a call that gets no word (F-891).
    intake = Map.put(intake, :closed, c.role == :node)
    # F-433: the shared settings go under the framework's own, which `Accounts` puts over them.
    %{
      programs: programs,
      intake: intake,
      settings: Accounts.Declared.settings(declared, c.claude_settings),
      by_kind: c.claude_settings_by_kind,
      # F-895: the rows of the keys written into each account's own `settings.json`.
      live: %{
        db: home_db(c),
        host: c.workstation,
        rev: declared.rev,
        taken_back: &Settings.Table.take_back(&1, c.workstation, &2, &3)
      }
    }
  end

  # The secret is read again for each write: the supervisor keeps none (F-878).
  defp settings(c, w, notify) do
    write = fn account, declared ->
      with {:ok, secrets} <- Intake.secrets(c.secret_file, c.previous_secret) do
        data = account_data(c, w.programs, Intake.Secrets.current(secrets), declared)
        Accounts.apply_declared(w.accounts, account, data)
      end
    end

    [
      db: home_db(c),
      host: c.workstation,
      accounts: w.accounts,
      names: c.accounts,
      write: write,
      check: &Config.shared_settings/1,
      notify: notify,
      name: {:via, Elixir.Registry, {names(c.instance), :settings}}
    ]
  end

  defp prepare(c, accounts, programs, secret, declared) do
    data = account_data(c, programs, secret, declared)

    Enum.reduce_while(c.accounts, :ok, fn a, :ok ->
      case Accounts.prepare(accounts, a, data) do
        {:ok, _} -> {:cont, :ok}
        other -> {:halt, other}
      end
    end)
  end

  # The home's own database: a node keeps all it stores in its one file (F-891).
  defp home_db(%Config{role: :node} = c), do: Config.path(c, Places.node_db())
  defp home_db(c), do: Config.path(c, Places.caf_db())

  # F-696: `unit_git`, with the tool home's git environment, each agent's row, its project's
  # trunk and remote, and F-689's checks for a removal. `Sessions` starts before `MCP`.
  defp unit_git(c, programs, pid, w) do
    remove = fn name ->
      Sessions.tidy(pid.(:sessions), scope: {:names, [name]}, dry: false, timeout: 60_000)
    end

    with {:ok, git} <-
           UnitGit.new(
             programs: programs,
             env: c.env.tools,
             acts: pid.(:acts),
             row: &Sessions.Agents.get(w.agents, &1),
             project: &tidy_project(c, &1),
             remove: remove
           ),
         do: {:ok, {UnitGit, git}}
  end

  # F-697, F-705: `kill_own`'s checker, over the holder the agents are held by, and `Jobs` for a
  # run by id. `Own.new/2` never refuses: on a host with no systemd user scope each pid is
  # refused `:unsupported` at the call, and a run by id still works.
  defp own(w, pid) do
    runs = {Runs.Follow, pid.(:runs_follow)}
    {:ok, own} = Own.new(w.holder, jobs: {Jobs, pid.(:jobs)}, runs: runs)
    {Own, own}
  end

  # F-888. The wake goes into a running turn at its next tool call. Its `ps` has less time than
  # `Waits` gives a read, so a slow one is that read's answer.
  defp waits_part(c, w, notify, pid) do
    {mailbox, jobs, follow} = {pid.(:mailbox), pid.(:jobs), pid.(:runs_follow)}
    {services, host} = {pid.(:services), w.programs.host}

    with {:ok, %{env: env, ps: ps}} <- Programs.take(w.programs, [:env, :ps]) do
      opts = [env: env, ps: ps, timeout: 4_000]

      kinds =
        Waits.Kinds.new(%{
          run: &Runs.Follow.row(follow, &1),
          job: &Jobs.read(jobs, &1),
          started: &Holder.Process.started(host, &1, opts),
          running: &Holder.Process.running(host, &1, [proc: "/proc"] ++ opts),
          service: &Services.look(services, &1, &2, &3, 2_000),
          each: 4_000
        })

      {Waits,
       db: waits_db(c),
       host: c.workstation,
       kinds: Map.merge(Waits.Kind.all(c.wait_kinds), kinds),
       tell: &Mailbox.notify(mailbox, &1, &2, key: &3, mode: :now),
       ended: &{:ok, ended_names(w, {:names, &1})},
       notify: notify,
       name: {:via, Elixir.Registry, {names(c.instance), :waits}}}
    end
  end

  # The file of the held waits' table, named here alone.
  defp waits_db(c), do: home_db(c)

  # F-705: each project's `test_dbs` server, on this host, under `Jobs`' instance name,
  # whose prefixes are `x`'s where an agent's are `a`'s; nil when no project declares one.
  defp test_dbs(c, programs, agents) do
    declared = for {name, %{test_dbs: %{} = d}} <- c.projects, do: {name, d}
    # A node makes its name at its first start, with or without a server.
    instance = if declared != [] or c.role == :node, do: db_instance(c, agents)

    with [_ | _] <- declared,
         {:ok, servers} <- test_db_servers(c.role, declared, programs.host, instance) do
      project_of = fn agent ->
        case Sessions.Agents.get(agents, agent) do
          %{project: project} -> project
          nil -> nil
        end
      end

      {:ok, TestDbs.Projects.new(servers, project_of)}
    else
      [] -> {:ok, nil}
      {:error, reason} -> {:unknown, {:test_dbs, reason}}
      refused -> refused
    end
  end

  # A node makes the name only while it has had no agent. A new one later would leave the databases of
  # the agents before it with no owner.
  defp db_instance(c, agents) do
    dir = Config.path(c, Places.part(:jobs))

    if c.role == :node and Sessions.Agents.rows(agents) != [],
      do: Jobs.Database.kept_instance(dir),
      else: Jobs.Database.instance(dir)
  end

  defp test_db_servers(_role, declared, host, {:ok, instance}),
    do: test_db_servers(declared, host, instance)

  # On a node only the starts of such a project are refused: the others need no name.
  defp test_db_servers(:node, declared, _host, {_, why}),
    do: {:ok, Map.new(declared, fn {name, _} -> {name, {:refused, {:test_dbs, name, why}}} end)}

  defp test_db_servers(_role, _declared, _host, no_name), do: no_name

  defp test_db_servers(declared, host, instance) do
    Enum.reduce_while(declared, {:ok, %{}}, fn {name, d}, {:ok, acc} ->
      case TestDbs.new([host: host, instance: instance] ++ Map.to_list(d)) do
        {:ok, t} -> {:cont, {:ok, Map.put(acc, name, t)}}
        {:refused, why} -> {:halt, {:refused, {:test_dbs, name, why}}}
      end
    end)
  end

  # F-481: the merger `merge` calls, with the home's gh login and each project's `origin` and
  # `trunk`, made only when the app names a check: without one `MCP` refuses every merge itself.
  # F-698: the bumper `deps_bump` calls. Each project's `mix` runs with what its agents' launch
  # gives them, `HOME` and `PATH` under the project's own `env`, so Hex's cache is theirs.
  defp deps_bumper(c, programs, pid) do
    base = Map.reject(%{"HOME" => c.env[:home], "PATH" => c.env[:path]}, &is_nil(elem(&1, 1)))

    projects =
      Map.new(c.projects, fn {name, project} ->
        {name, %{env: Map.merge(base, Map.new(project[:env] || %{}))}}
      end)

    case DepsBump.new(programs: programs, acts: pid.(:acts), projects: projects) do
      {:ok, bump} -> {DepsBump, bump}
      {:refused, _} -> nil
    end
  end

  defp merger(%Config{merge_check: nil}, _programs, _pid), do: {:ok, nil}

  defp merger(%Config{merge_check: {module, opts}} = c, programs, pid) do
    with {:ok, merge} <-
           Merge.new(
             programs: programs,
             env: c.env.tools,
             acts: pid.(:acts),
             projects:
               Map.new(c.projects, fn {name, project} ->
                 {name, %{origin: project[:origin], trunk: project[:trunk]}}
               end),
             check: &module.merge_check(&1, opts, pid)
           ),
         do: {:ok, {Merge, merge}}
  end

  # Every tool's state lives in the home (F-155): its git config with the author and signing,
  # its ssh files, then the variables that point gh, git, ssh and the XDG directories there, in
  # every launch and every project's environment (git and the setup). A tree that runs no agent
  # has no tool home, and needs neither gh nor ssh-keygen (F-201): its jobs get `env`'s PATH.
  defp tools(%Config{agents: false} = c, _programs), do: no_tools(c)
  defp tools(%Config{role: :node} = c, _programs), do: no_tools(c)

  defp tools(c, programs) do
    projects =
      for {name, git} <- c.git.projects, into: %{} do
        {name, Map.put(git, :checkout, Map.fetch!(c.projects, name).repo)}
      end

    with {:ok, %{ssh: ssh, gh: gh, ssh_keygen: keygen}} <-
           Programs.take(programs, [:ssh, :gh, :ssh_keygen]),
         :ok <-
           ToolHome.prepare(c.home,
             author: c.git.author,
             projects: projects,
             gh: gh,
             ssh_keygen: keygen
           ) do
      tools = ToolHome.env(c.home, ssh)
      named = Map.new(tools)
      projects = Map.new(c.projects, fn {n, p} -> {n, %{p | env: Map.merge(named, p.env)}} end)
      {:ok, %{c | env: Map.put(c.env, :tools, tools), projects: projects}}
    end
  end

  # A tree that lowers what it launches (F-312) needs `nice`, refused here rather than at each
  # launch.
  defp programs(c) do
    lowers? = Enum.any?(Config.nices(c), fn {_, n} -> n > 0 end)

    case Map.fetch(c.programs, :kill) do
      _ when lowers? and not is_map_key(c.programs, :nice) -> {:refused, {:no_program, :nice}}
      {:ok, kill} -> Programs.new(Host.local(c.workstation, kill, scope: c.scope), c.programs)
      :error -> {:refused, {:no_program, :kill}}
    end
  end

  defp holder(c, programs),
    do: Holder.new(programs, Config.path(c, "d"), Config.options(c, :holder, []))

  defp mkdirs(c, dirs) do
    Enum.reduce_while(dirs, :ok, fn dir, :ok ->
      case File.mkdir_p(Config.path(c, dir)) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:unknown, {Config.path(c, dir), reason}}}
      end
    end)
  end

  # Nothing orders an agent on a node yet, so it needs no git, gh or ssh of its own.
  defp no_tools(c), do: {:ok, %{c | env: Map.put(c.env, :tools, [])}}

  # F-351: a reader gives its place at least each half of `Intake`'s `place_stale`, and at
  # most a day apart, so a place goes stale only once the reader has been gone the bound less
  # that. Without a configured bound, the reader's own default (a day) is under half Intake's.
  defp place_every(c) do
    case c.parts[:intake][:place_stale] do
      nil -> []
      bound -> [place_every: max(min(div(bound, 2), 24 * 60 * 60 * 1000), 1)]
    end
  end

  defp token, do: Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
end
