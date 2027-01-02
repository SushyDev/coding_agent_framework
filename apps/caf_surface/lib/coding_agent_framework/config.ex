defmodule CodingAgentFramework.Config do
  @moduledoc """
  What the framework runs with, as data: the embedding app's whole configuration, read by no
  part from the environment, and checked whole by `new/1` before anything starts, each refusal
  naming its key.

  - `home`: the framework home, an absolute path. Every file the app writes is under it:
    `caf.db` (the readers' and writers' tables, `Acts`' among them), `claims.db` (the claims
    an older build kept, which `Acts` takes once and empties), `accounts/`, `d/` (the dtach
    directory, kept short for macOS's 104-byte socket paths), `tmux.sock` (its own tmux
    server), `streams/`, `checkouts/` (each project's checkout), `worktrees/`, `parts/` (the
    tables of `Copies`, `Jobs`, `Services` and `MCP`) and `ws/` (the workstation's copies and
    service logs). It may hold a space, as macOS's `~/Library/Application Support/<app>` does
    (F-169). Its sockets (`tmux.sock`, `d/<agent>.sock`, `ws/jobs/<job>.sock`,
    `ws/services/<key>.sock`) must fit macOS's 103 bytes. A home longer than 93 bytes, where
    `tmux.sock` does not fit, is refused, `{:bad, :home, {:longer_than, 93}}`. So is one longer
    than 69 bytes in a tree that runs services (`agents` is not `false`), `{:bad, :home,
    {:longer_than, 69}}` (F-207): a service's socket is named by a key of fixed length
    (`CodingAgentFramework.Services.socket_key/1`, F-205), so its name needs no room, but the
    socket is 34 bytes after the home, and in a longer home every service start would be
    refused `socket_path_too_long`. The room the home leaves for an agent's name is
    `name_room/1`'s: a delegate's or a main session's start refuses a longer name before any
    row, `{:bad, :name, {:longer_than, n}}` (a 42-byte home leaves an agent 53 bytes; F-169's
    new-2, F-172);
  - `instance`: this framework instance's name, the name the app finds it by
    (`CodingAgentFramework.subscribe/2`), and so unique in the app (a second start of a running
    name is refused): 1 to 100 bytes, no control character;
  - `workstation`: the workstation's host name, and `programs`, the absolute path of each
    program there (`CodingAgentFramework.Programs`);
  - `scope`: the workstation's launcher for what outlives the app (`CodingAgentFramework.Host`,
    F-274): `:none` by default, or `:systemd_user`, where each `dtach -n` holder and the tmux
    server start in a `systemd-run --user --scope` unit of their own, so a stop of the app's
    systemd unit ends neither. It needs `programs` to name `systemd_run` and `systemctl`, the
    host's own `systemd-run` and `systemctl` (which stops a scope an ended agent's children
    kept, F-695): `{:bad, :scope, {:no_program, name}}` without one. A remote host
    names its own, in its `Host`;

        iex> CodingAgentFramework.Config.new(home: "/srv/caf", instance: "a", programs: %{},
        ...>   accounts: [], ports: %{intake: 1, mcp: 2}, claude: "/bin/claude",
        ...>   env: %{path: "/bin"}, user: "me", scope: :systemd_user)
        {:refused, {:bad, :scope, {:no_program, :systemd_run}}}

  - `hosts`: the other hosts, which take jobs and services, name to `%{host: host, dir: dir}`:
    `host` is reached by `Host.ssh/5` under the same name, with the home's
    `ToolHome.ssh_options/1` and, when the host lacks `C.UTF-8`, the `locale:` it has (every
    command there runs in it, F-332), and `dir` is the framework's absolute directory there.
    An entry may name `env`, the environment every program held there runs in, and `ssh_env`,
    a forward's ssh's. Its programs are found when work is placed there
    (`CodingAgentFramework.Hosts`). An entry may say `awake: true` (F-663): its host is kept
    awake while caf's work runs there, with its `caffeinate`, and a host without one takes no
    work; a value that is not a boolean is `{:bad, :hosts, {name, :awake}}`. An entry may name
    `copies_max`, the most copies the host keeps (100 by default), and `copies_floor`, the
    fewest bytes free in its `dir` (20 GiB by default): before a new copy's sync, its run
    evicts the host's copies, oldest last use first, while either is passed (F-667,
    `Hosts.copies/1`); out of shape, `{:bad, :hosts, {name, :copies_max}}` or
    `:copies_floor`. None by default; a host that is not one is refused `{:bad, :hosts,
    {:not_a_host, name}}`;

        iex> mac = CodingAgentFramework.Host.ssh("mac", "/bin/ssh", "mac", "/bin/kill")
        iex> CodingAgentFramework.Config.new(home: "/srv/caf", instance: "a", programs: %{},
        ...>   env: %{path: "/bin"}, agents: false,
        ...>   hosts: %{"mac" => %{host: mac, dir: "/caf", awake: "yes"}})
        {:refused, {:bad, :hosts, {"mac", :awake}}}

        iex> CodingAgentFramework.Config.new(home: "/srv/caf", instance: "a", programs: %{},
        ...>   env: %{path: "/bin"}, agents: false, hosts: %{"mac" => %{dir: "/caf"}})
        {:refused, {:bad, :hosts, {:not_a_host, "mac"}}}

    An entry with `node: %{home: dir, cap: n}`, a pool host's, is a host whose agents a node of its
    own is to run (F-891), at most `n` at once. Without `cap` it has a node and takes no agents. A
    `cap` that is no positive integer is `{:bad, :hosts, {name, {:node, :cap}}}`. `dir` is that node's `home`, an absolute path there: its socket for the link is
    in it (`Link.Listener.path/1`). On any other host, or in another form, it is `{:bad, :hosts,
    {name, :node}}`. A home longer than the node itself would take is `{:bad, :hosts, {name, {:node,
    {:longer_than, 69}}}}`. `lend: names` on such an entry sends the node a copy of each named
    account's login, without the token that renews it (`Logins.Lender`). A `lend` out of shape, on
    another host, or with an account not in `accounts` is `{:bad, :hosts, {name, :lend}}`.

    An entry with `pool: true` is a pool host (F-368): one `Hosts.Beat` reads its room, its
    pressure and its flake revision on the `pool`'s interval, into its row of `host_beats`.
    The `Scheduler` grants a `where: :pool` request from those rows (F-370), and a pool host
    takes no request that names it by `where: %{host: name}`. An entry without it has no beat.
    A pool entry reached as `caf` (`Hosts.declare/1`) keeps its `dir` in caf's home
    (`Host.in_caf_home?/1`), or is refused `{:bad, :hosts, {name, {:dir_outside_caf_home,
    dir}}}`: the module gives caf its home alone (F-375). A pool entry may declare `has:`, the
    labels of what it offers a run, such as `["browser", "postgres"]`, each a non-empty string,
    none by default (F-613); a run whose `needs` name labels goes only to a host that declares
    each one. Labels out of shape, or on a host without `pool: true`, are `{:bad, :hosts,
    {name, :has}}`. A pool entry may declare `runs:`, the most runs it holds at once, a
    positive integer, no limit by default (F-820): the pool grants it no run while that many of
    its leases are unreleased, whatever its last beat measured. Any other value, or one on a
    host without `pool: true`, is `{:bad, :hosts, {name, :runs}}`. A pool entry may declare
    `quiet:`, windows of local time in which the
    pool grants it no new run, `[%{from: "00:00", to: "08:30", tz: "Area/City"}]` (F-621,
    `Pool.Quiet`; a window may cross midnight), none by default. Its zone is resolved by
    `time_zone_database/0`. A window out of shape, or on a host without `pool: true`, is
    `{:bad, :quiet, {name, why}}`, `why` as `Pool.Quiet.check/2` names it, or `:not_member`;

        iex> host_a = CodingAgentFramework.Host.ssh("host_a", "/bin/ssh", "host_a", "/bin/kill")
        iex> night = %{from: "00:00", to: "08:30", tz: "Etc/UTC"}
        iex> CodingAgentFramework.Config.new(home: "/srv/caf", instance: "a", programs: %{},
        ...>   env: %{path: "/bin"}, agents: false,
        ...>   hosts: %{"host_a" => %{host: host_a, dir: "/caf", quiet: [night]}})
        {:refused, {:bad, :quiet, {"host_a", :not_member}}}

        iex> mac = CodingAgentFramework.Host.ssh("mac", "/bin/ssh", "mac", "/bin/kill")
        iex> CodingAgentFramework.Config.new(home: "/srv/caf", instance: "a", programs: %{},
        ...>   env: %{path: "/bin"}, agents: false, pool: %{revision: "abc"},
        ...>   hosts: %{"mac" => %{host: mac, dir: "/Users/me/caf", pool: true}})
        {:refused, {:bad, :hosts, {"mac", {:dir_outside_caf_home, "/Users/me/caf"}}}}

  - `workstation_pool` (F-619): the workstation as a pool member, `%{has: labels, quiet:
    windows}` (each optional, none by default; `quiet` as a pool host's, F-621, checked the
    same way under the workstation's name), or nil, the default. Its entry is not in `hosts`: it is
    reached with no ssh and has no beat. A pool run may then be granted the workstation, which
    takes its `job_lease`'s heavy units from the same ledger as its local heavy runs, and its
    wrapper runs it in its own worktree (`Scheduler`'s "The workstation as a member"). Refused
    `{:bad, :workstation_pool, why}`: `:shape`, `:has` for labels out of shape, or
    `:no_pool_host` with no pool host beside it, as it alone is only its local runs;

        iex> CodingAgentFramework.Config.new(home: "/srv/caf", instance: "a", programs: %{},
        ...>   env: %{path: "/bin"}, agents: false, workstation_pool: %{has: ["gpu"]})
        {:refused, {:bad, :workstation_pool, :no_pool_host}}

    `other_hosts: true` lets the workstation take a run that an agent on another host asked for
    too (F-891), when no pool host can take it now; false when left out. **The app decides this,
    as such a run is a command that the other host's agent wrote. It works on the workstation under
    the workstation's own user, with every file of that user in reach.** It runs with the `PATH`
    of `env`, so an empty one is `:no_path` here (one left out is `{:bad, :env}`, as for every
    tree). Any other value than a boolean is `:other_hosts`;

  - `pool`: the pool hosts' beat, `Hosts.pool/1`'s map: `revision`, the flake revision each
    pool host should run, or a list of those it may run while hosts are rebuilt one after the
    other (required once a host has `pool: true`; a host that runs none of them is vetoed),
    and the bounds `interval`, `timeout`, `expiry`, `cpu`, `memory`, `level`, `lost` and
    `whole_after`, each with a default. Refused `{:bad, :pool, key}` naming the first key out of shape;

        iex> CodingAgentFramework.Config.new(home: "/srv/caf", instance: "a", programs: %{},
        ...>   env: %{path: "/bin"}, agents: false, pool: %{interval: 0, revision: "abc"})
        {:refused, {:bad, :pool, :interval}}

  - `accounts`: the Claude accounts' names; required, as `ports` and `claude` are, unless
    `agents: false` (below);
  - `projects`: name to the project, as `CodingAgentFramework.Mains` takes it: its `origin`
    (the repository its stacks land on, which its checkout is cloned from), `trunk`, `setup`,
    `setup_timeout`, `env`, `branches`, `cap` and `dir` (its checkout's directory, by default
    the repository's name, F-156). Its `name`, `dir` and `repo`, the checkout
    `<home>/checkouts/<dir>`, are filled in, so `Sessions` and `Delegates` read it as
    `Mains.project/3` answers it; two projects naming one directory are refused, `{:bad,
    :projects, {:same_dir, dir, names}}`. A project may also declare `copy_setup`, the steps
    that run in a copy's trees after each sync on a job's host, such as `npm ci` in a sibling's
    folder (F-617, its shape in `CodingAgentFramework.Copies.Setup`); one out of shape is
    `{:bad, :copy_setup, {project, why}}`, `why` as `Copies.Setup.check/2` answers it. A project
    may declare `copy_keep`, what stays in a numbered copy that changes worktrees
    (`CodingAgentFramework.Copies.Keep`; without it nothing stays, and each change builds from
    nothing), and `copies`, how many numbered copies of it a host keeps (F-923). That number is no
    limit on runs: with all copies taken a run makes one more, and an eviction takes those above
    the number first. Out of shape they are `{:bad, :copy_keep, {project, why}}` and `{:bad,
    :copies, {project, value}}`. A project may declare `test_dbs`, its agents' test database server (F-705): `%{psql: path, socket:
    dir, port: "5432", timeout: ms}`, the server's own `psql` and its socket's directory, both
    absolute, the port its socket file is named for, and each `psql` run's bound. The server is
    on the workstation. Every agent of the project then launches with `CAF_DB_PREFIX` and may
    call `test_db_reset` (`CodingAgentFramework.TestDbs`). One out of shape is `{:bad, :test_dbs,
    {project, why}}`, `why` the key (`:psql`, `:socket`, `:port`, `:timeout`), `{:unknown,
    key}` or `:not_a_map`;
  - `mains`: the main sessions the app declares, name to project, through `Mains`: the tree
    holds each as a root (no parent), so it can start its first delegate. A project may have
    several. None by default;
  - `main_model`: the model a main session `Mains` starts runs (`--model`); `"opus"` by
    default. A move's resume takes the agent row's;
  - `refused_models`: the models the framework gives no Claude Code (F-915), a list of words such
    as `["fable"]`; none by default. A model with one of them as a part of its name is refused
    `{:model_refused, name}` (`ClaudeCLI.allowed/3`) at a start, a resume, a move, a refresh and
    `set_model`. A word that holds more than letters and digits, such as `opus-5`, could never
    match a part: `{:bad, :refused_models, {:not_letters_and_digits, "opus-5"}}`. A
    `main_model` or a `handover` model that is refused is `{:bad, key, {:model_refused, name}}`.
    A session that runs already is not stopped. A word that Claude Code turns into a model, such as
    `best`, and a person's own `/model` in the terminal are not seen;
  - `replaced_models`: whole ids of older models, each to the id to use in its place (F-1054), such
    as `%{"claude-opus-5-5" => "claude-opus-5-6"}`; `%{}` by default. An old id that is given is
    refused `{:model_replaced, name, new}` where `refused_models` refuses; one that is stored
    launches as the new id, and its act names both. `ClaudeCLI.newest/2` has the rule. A map out of
    shape is `{:bad, :replaced_models, why}` (`ClaudeCLI.bad_replaced_models/2`), and a
    `main_model` or a `handover` model in it `{:bad, key, {:model_replaced, name, new}}`;
  - `permission_modes`: each role's `--permission-mode` (F-227), a map of `main`,
    `interactive` and `headless` to modes `ClaudeCLI.permission_modes/0` lists; a role left out
    keeps its default, `auto` for a main session and an interactive delegate, `manual` for a
    headless one, whose requests then reach the inbox;
  - `operator`: the name the operator acts under (`CodingAgentFramework.Operator`), a person or
    this app acting from outside the tree; `"operator"` by default. It is no agent's name, nor
    `framework`;
  - `ports`: `%{intake: port, mcp: port}` on 127.0.0.1;
  - `git`: `%{author: author, projects: %{project => override}}`, the author every agent
    commits as and signs with, and a project's own (`CodingAgentFramework.ToolHome.prepare/2`,
    F-155); no author by default, when git refuses an agent's commit;
  - `claude` and `env`: what every agent's launch shares (`CodingAgentFramework.ClaudeCLI`); at
    its start the app adds `env`'s `:tools`, where gh, git and ssh keep their state in the home
    (`ToolHome.env/2`), to every launch, every project's `env` and the workstation's jobs and
    services. `env` has a `path` (the `PATH` jobs and launches run with) for every tree, one
    that runs agents too (F-203): `{:bad, :env}` without it;
    `tool_timeout` and `margin`, Claude Code's MCP tool timeout and what `run_delegate` keeps
    under it;
  - `claude_settings`: the Claude Code settings every session the framework starts shares
    (F-433), written into each account's settings files (`Accounts.prepare/3`'s `:settings`),
    so a main session and every delegate start with them. The keys of
    `Accounts.LiveKeys.keys/0` that no kind names go into each account's own `settings.json`
    instead, which running sessions read again (F-895). `cleanupPeriodDays` goes into both, and
    the account's own file is only ever raised to it (F-1053). `claude_settings/0` gives the
    defaults; a key the config names replaces its default, and a key set to nil drops it,
    leaving Claude Code's own default. A session's own launch options still go over them. A
    key the framework writes itself, the ones `ClaudeCLI.Options` refuses an agent
    (`autoContinueAtUsageLimit`, `hooks`, `statusLine`, `remoteControlAtStartup`,
    `disableAllHooks`, `env`, and the `skillOverrides` entry `auto-mode-setup`), is refused by
    name, `{:bad, :claude_settings, {:reserved, key}}`; so is an `autoCompactWindow` that is
    not a whole number of at least 100 000 tokens, which Claude Code would drop without a word,
    `{:bad, :claude_settings, {:autoCompactWindow, value}}`, a `cleanupPeriodDays` that is not a
    whole number of at least 1, `{:bad, :claude_settings, {:cleanupPeriodDays, value}}`, and a
    key of `permissions` that is not a string, `{:bad, :claude_settings, {:bad_key, {"permissions", key}}}`.
    `cleanupPeriodDays` may be set here alone: a kind, an act and an agent's own options may not
    name it (F-1055);

        iex> {:ok, c} = CodingAgentFramework.Config.new(home: "/srv/caf", instance: "a",
        ...>   programs: %{}, accounts: [], ports: %{intake: 1, mcp: 2}, claude: "/bin/claude",
        ...>   env: %{path: "/bin"}, user: "me", claude_settings: %{"autoCompactWindow" => 400_000})
        iex> c.claude_settings["autoCompactWindow"]
        400000
        iex> CodingAgentFramework.Config.new(home: "/srv/caf", instance: "a", programs: %{},
        ...>   accounts: [], ports: %{intake: 1, mcp: 2}, claude: "/bin/claude",
        ...>   env: %{path: "/bin"}, user: "me",
        ...>   claude_settings: %{"autoContinueAtUsageLimit" => false})
        {:refused, {:bad, :claude_settings, {:reserved, "autoContinueAtUsageLimit"}}}

  - `claude_settings_by_kind`: `%{main: settings, delegate: settings}` (F-446, none by
    default), Claude Code settings for one kind of session only, laid over `claude_settings`:
    `main`'s go into each account's main session file, `delegate`'s into its delegate file
    (`Accounts.prepare/3`'s `:by_kind`). Their `permissions` rule lists add to the shared
    ones; any other key replaces the shared one, and a key set to nil drops it from that
    kind's file alone, leaving Claude Code's own default there. A reserved key, whatever its
    value, and any value refused under `claude_settings` are refused named with the kind,
    `{:bad, :claude_settings_by_kind, {kind, why}}`. So is a nil `permissions`, which would drop
    every shared deny rule for the kind, `{kind, :nil_permissions}`; any other kind is
    `{:bad, :claude_settings_by_kind, {:kind, kind}}`;

        iex> CodingAgentFramework.Config.new(home: "/srv/caf", instance: "a", programs: %{},
        ...>   accounts: [], ports: %{intake: 1, mcp: 2}, claude: "/bin/claude",
        ...>   env: %{path: "/bin"}, user: "me",
        ...>   claude_settings_by_kind: %{delegate: %{"hooks" => %{}}})
        {:refused, {:bad, :claude_settings_by_kind, {:delegate, {:reserved, "hooks"}}}}

  - `user`: the OS user's name, which every launch passes as `USER` (the app gives it; no part
    reads it from the environment). Required on macOS, where Claude Code finds the login's
    Keychain item, whose account is the OS user, by `USER` alone: `{:refused, {:bad, :user}}`
    when it is missing there. Optional to `new/1` elsewhere, and for a tree with `agents: false`.
    It is added to `env` as `:user`. Every tree's start needs it: the tree runs only as this
    user, on a home it owns, and `CodingAgentFramework.start_link/1` refuses any other start
    `{:not_caf_user, facts}` (F-467, `CodingAgentFramework.Home.Owner`). The `programs` then
    name `id`, which reads the running user;
  - `operator_user`: the operator's own OS user, which the tree's tmux server lets attach and type
    (F-467). Each new session runs `server-access -a` for it and opens the server's socket to
    its group (`CodingAgentFramework.Tmux.CLI`), so on a workstation the operator reaches
    every agent through that server. Its dtach sockets stay the tree's alone. `nil` by default:
    no other user is admitted. A name other than `user`, else `{:refused, {:bad, :operator_user}}`;
  - `interval`: ms between the reads of the readers that read on a timer.
  - `slow_start`: ms past which a part's start, or the `Tracker`'s first read of a source, is
    logged with its times (F-856); 1 000 by default.
  - `resources`: each resource the `Scheduler` leases, name to capacity; by default
    `%{"seat" => 4, "slot" => 2}`, an agent's seat and a heavy run's slot. Placeholders until
    they are measured on the workstation. Another host's is `{name, host}`, as
    `{"slot", "mac"} => 2`; a job on a host with no slot declared is refused
    `{:lease, {{:unknown_host, host}, _}}` (`Scheduler`, F-292). A pool host's room is the
    pool's alone (F-370), so `{name, host}` for a pool host is `{:bad, :resources, {:pool_host,
    {name, host}}}` (F-624);
  - `lease`: the units a delegate's start asks for; `%{"seat" => 1}` by default;
  - `job_lease`: the units a job asks for, by the class its caller names (`heavy`, `delegate`,
    `landing`); a heavy slot each by default. A landing also takes its project's landing lock,
    `land:<project>`, which the app declares with capacity one for each project, in the same
    gang lease;
  - `nice`: the CPU niceness, 0 to 19, of what the framework launches, by lease class (`main`,
    `landing`, `delegate`, `heavy`), and `default` for what has no class (a service); a class
    left out takes `default` (F-312). A main session runs at `main`'s, a delegate at
    `delegate`'s, a job and a heavy run at their lease's class's, each from its first
    instruction, so all they start inherit it. The app's own node is never changed, so it keeps
    its share of the CPU however busy the agents are. `%{default: 10}` by default, the
    recommended value; `%{default: 0}` launches at the app's own niceness. A tree that lowers
    anything needs `programs` to name `nice` (`{:refused, {:no_program, :nice}}` at its start).
    The old class `builder` as a key of `nice` or `job_lease`, of the `Scheduler`'s
    `queue_bound` or `max_wait` under `parts`, or as a `heavy` entry's `class` is refused
    `{:bad, at, {:renamed, :builder, :delegate}}`, `at` the option (F-552).
    A value outside 0 to 19, or a key that is not a class, is refused;

        iex> {:ok, c} = CodingAgentFramework.Config.new(home: "/srv/caf", instance: "a",
        ...>   programs: %{}, env: %{path: "/bin"}, agents: false, nice: %{heavy: 19})
        iex> {CodingAgentFramework.Config.nice(c, :heavy), CodingAgentFramework.Config.nice(c, :main)}
        {19, 10}
        iex> CodingAgentFramework.Config.new(home: "/srv/caf", instance: "a", programs: %{},
        ...>   env: %{path: "/bin"}, agents: false, nice: %{default: 20})
        {:refused, {:bad, :nice}}

  - `weight`: the processor weight of a run while it holds a lease (F-1004), by lease class, 101 to 10 000;
    it takes `heavy` and `landing`. `%{}` by default, which changes nothing. An agent's scope has systemd's
    100. A granted run of a named class gets a scope of its own with its weight (`Runs.prepare/5`), and
    `Runs.Weights` takes it back. It needs `scope: :systemd_user`, and `programs` to name `busctl`. On any other
    host, such as a Mac, it does nothing, and the tree says so in its log at its start (`weights/1`). A node
    does not take it: `{:bad, :weight, :node}`;

        iex> CodingAgentFramework.Config.new(home: "/srv/caf", instance: "a", programs: %{},
        ...>   env: %{path: "/bin"}, agents: false, weight: %{heavy: 100})
        {:refused, {:bad, :weight}}

  - `pressure`: how the `Scheduler` reads the host's pressure (`Scheduler.Pressure`), as its
    `pressure:` option; nil by default, which reads stall times where the host has them
    (`/proc/pressure`) and nothing elsewhere;
  - `tool_hooks`: the app's hook callbacks as data, `{module, opts}` (F-195): the module
    implements `CodingAgentFramework.ToolHooks`' callback for each hook it takes,
    `pre_tool_use/3`, `post_tool_use/3` and `stop/3`, each given the event, `opts` and the
    same live `part` lookup an extension's tool has. `opts` is data, as an extension's is. Every
    account's settings name the `PreToolUse` hook, since the framework's own callback
    (`Mover.pre_tool_use/2`, a move's drain) decides first and hands any other call to the
    app's; `post_tool_use` adds its hook when the module has it, and may replace what the
    model reads of a call's output (`{:replace, response}`, F-197); `stop` holds each turn's end
    for the app (the `Stop` hold, with its cap and pauses). None by default. A callback may
    correct a call rather than refuse it (`Intake`'s `{:allow, updated_input: map,
    additional_context: text}`). Whatever it answers short of a deny, a background `Bash` command
    without its stdin closed is denied with the exact command to send (`Intake.Background`,
    always on). The old form, a map of
    functions, is refused, `{:refused, {:bad, :tool_hooks, {:not_tool_hooks, value}}}`, as a
    module with none of the callbacks is; options that hold a function, pid, port or reference
    `{:not_data, module}`, and options that hold a struct (this config among them: the hooks
    reach the instance by its name, as `CodingAgentFramework.agent_rows/1` takes it) `{:not_data,
    module, {:struct, struct}}`;

        Config.new(..., tool_hooks: {App.Hooks, proxy: "the board"})
        #=> {:ok, %Config{tool_hooks: {App.Hooks, [proxy: "the board"]}}}
        Config.new(..., tool_hooks: %{pre_tool_use: fn _ -> :pass end})
        #=> {:refused, {:bad, :tool_hooks, {:not_tool_hooks, %{pre_tool_use: #Function<…>}}}}

  - `usable`: which accounts the app lets a start or a resume use, as data, `{module, opts}`
    (F-207, `CodingAgentFramework.Usable`): the module's `usable?(account, opts, part)` answers `true`
    or `{false, reason}`, and the tree hands it to every part that picks an account (`Delegates`,
    `Mains` and the `Mover`) beside the framework's own check (prepared, logged in): an account
    is usable only if both say so. A refused account reads in the pick's refusal as
    `{:refused, {:app, reason}}`. The module's optional `share?(opts, part)` answers whether
    delegates may use the accounts the main sessions have (F-1074), true without it.
    `opts` is data, as `tool_hooks`' are. None by default: the framework's check alone. A function in its place is refused, `{:refused, {:bad, :usable,
    {:not_usable, value}}}`, as is a module without `usable?/3`; options that hold a function,
    pid, port or reference `{:not_data, module}`, and a struct `{:not_data, module, {:struct,
    struct}}`;

        Config.new(..., usable: {App.Accounts, flagged: ["side"]})
        #=> {:ok, %Config{usable: {App.Accounts, [flagged: ["side"]]}}}
        Config.new(..., usable: fn account -> account != "side" end)
        #=> {:refused, {:bad, :usable, {:not_usable, #Function<…>}}}

  - `account_check`: whether the app lets a main session start on the account a move or a
    refresh would take it to (F-849), as data, `{module, opts}`: the module implements
    `CodingAgentFramework.AccountCheck`'s `check/3`, and the `Mover` asks it of the target
    before it stops the old process. A no fails the act `{:check, to, why}`, nothing touched.
    None by default: nothing is asked. A function in its place, or a module without
    `check/3`, is refused `{:refused, {:bad, :account_check, {:not_account_check, value}}}`;
    its options as `usable`'s are;

  - `merge_check`: whether a main session's `merge` of a pull request may happen (F-481), as
    data, `{module, opts}`: the module implements `CodingAgentFramework.Merge`'s
    `merge_check/3`, given the caller, its project, the repository, the pull request's number
    and the head read, `opts` and the live `part` lookup, and answers `:ok` or `{:refused,
    reason}`. The app checks there what its own records hold: the unit's proofs, its review, a
    person's approval. None by default: every merge is then refused `:no_merge_check`. A
    function in its place, or a module without `merge_check/3`, is refused `{:refused, {:bad,
    :merge_check, {:not_merge_check, value}}}`; its options as `usable`'s are;

  - `wait_kinds`: what an agent may wait for with `hold_wait` beside the framework's own `run`,
    `job`, `pid`, `line` and `service` (F-888), as data by name, `%{"landing" => {module, opts}}`: the module
    implements `CodingAgentFramework.Waits.Kind`. None by default. One out of shape is refused
    `{:refused, {:bad, :wait_kinds, {name, why}}}`, `why` being `:name`, `:taken` (a kind of the
    framework's), `{:not_wait_kind, value}`, `{:needs, module, names}` (no list of names, or
    names of other kinds) or `{:raised, module, message}`; its options as `usable`'s are;

  - `cuts`: which background commands of the app only wait, so a move may end them (F-888), as data,
    `{module, opts}`: the module implements `CodingAgentFramework.Backgrounds.Cuts`. None by
    default: only a heavy command that the framework wrapped whole may be known to wait. Its
    `results/2`, when it has one, writes the results of a run whose script a move cut. A module
    without `cut/2`, or anything else in its place, is refused `{:refused, {:bad, :cuts, {:not_cuts,
    value}}}`; its options as `usable`'s are;

  - `heavy`: the app's heavy commands (F-171), each `%{match: regex_or_string, class: class}`
    as `CodingAgentFramework.Runs` takes them: an agent's `Bash` call whose command matches
    runs under the wrapper `<home>/bin/caf-run`, which takes a lease of that class (`heavy`,
    `delegate` or `landing`, its units the `job_lease` of the class) before it runs. Its
    pattern begins with `^` or `\\A` and is compiled anchored, so every branch matches only at
    the command's start (F-348, F-349). An entry `Runs.heavy/1` refuses is `{:bad, :heavy,
    {reason, i}}`, `i` its index from 0 and `reason` `:entry`, `:regex`, `:unanchored`,
    `:host`, `:forwards`, `:needs` or `:name`, as that function says; a list that is not a
    list is `{:bad, :heavy}`. An entry may carry `needs:`, what its run needs of a pool host
    (`%{os:, host:, whole:, cores:, mem_per_core:, has:, share:}`, each optional), and `name:`, the key
    its runs' history goes by (F-369); both pass through to `Runs`. A label in `needs.has` that
    no pool host declares in its `has:` is `{:bad, :heavy, {:unmet, label, i}}` (F-613): no
    run of the entry could be granted. A pool entry whose `needs.host` and `needs.has` no one
    pool host meets together, though each label is declared by some host, is `{:bad, :heavy,
    {:no_fit, %{host: name | nil, has: labels}, i}}` (F-618), checked by `Pool.Place.declared?/2`
    as the grant does, the workstation among them once it is a member (F-619); the OS, cores
    and memory come from a host's beat, so the config does not check them. An entry with
    `pool: true` and
    no `host` goes to the pool's grant and may carry `db:`, its job's database (F-388); with a
    `host` it is `{:bad, :heavy, {:pool_and_host, i}}`, and a `db` elsewhere `{:db, i}`. It needs
    a pool host, a host of `hosts` with `pool: true`: without one it is `{:bad, :heavy,
    {:no_pool_host, i}}` (F-398), since its every run would be refused `:no_pool`. An entry
    with `host: name`, a host of `hosts`, runs its match there as a job in the agent's copy,
    under that host's slot (`{"slot", name}` in `resources`), its output streamed back and its
    exit code the wrapper's (F-296); a host not declared is `{:bad, :heavy, {:no_host,
    name}}`. `host: ["mac", "ws"]` names hosts in order of preference, the workstation by its
    `workstation` name: the run goes to the first that the operator does not hold and `Hosts`
    does not hold away or lacking, and to the next once when its placement finds the host away
    (F-304, F-624). A host it names may not be a pool host, which takes only pool requests:
    such an entry is `{:bad, :heavy, {:pool_host, name, i}}` (F-624). Such an entry may
    name `forwards:`, its job's forwards, as `Jobs.run/6` takes them (F-334); a shape it cannot
    read is `{:bad, :heavy, {:forwards, i}}`. None by default;
  - `extensions`: the app's bundles as data, each `{module, opts}` (F-188): the tree calls the
    module's `bundle(opts, part)` (`CodingAgentFramework.Extension`'s callback) and serves the
    bundle, `%{name, scope, tools}`, on the agents' MCP endpoint beside the framework's tools.
    `part` answers a part's process by its key (`CodingAgentFramework.parts/1`'s), looked up
    when it is called, so a tool reaches the live part after a restart. `opts` is data: a
    function, pid, port or reference in it is refused. Checked here, the bundles made with a
    `part` that answers nil, with `MCP.extensions/3`, so a clash or a slow tool refuses the
    config, `{:refused, {:bad, :extensions, reason}}`. None by default;

        defmodule App.Board do
          @behaviour CodingAgentFramework.Extension

          @impl true
          def bundle(opts, part) do
            tool = %{name: "board_cards", description: "The board's cards.",
              schema: %{type: "object"},
              call: fn caller, _args -> App.cards(part.(:mailbox), opts[:board], caller) end}

            %{name: "board", scope: %{roles: [:main]}, tools: [tool]}
          end
        end

        Config.new(..., extensions: [{App.Board, board: "web"}])
        #=> {:ok, %Config{extensions: [{App.Board, [board: "web"]}]}}
        Config.new(..., extensions: [{App.Board, board: fn -> "web" end}])
        #=> {:refused, {:bad, :extensions, {:not_data, App.Board}}}

  - `loaded`: `%{main: [name], delegate: [name]}`, the MCP tools an agent has loaded from its
    start, the framework's or the extensions' (F-1082; `CodingAgentFramework.MCP.start_link/1`,
    `:loaded`). Name the few tools that nearly every turn uses: each schema is in the cached
    start of every call. A changed list costs one cache write in each running session at its
    next reload. Checked here with `MCP.loaded/2`: a name no tool has, a renamed one, a list
    that is not of strings or an unknown key is `{:refused, {:bad, :loaded, reason}}`. No tool
    by default;
  - `widget_rules`: the app's widget rules as data, `{module, opts}` (F-478,
    `CodingAgentFramework.WidgetRules`), called at read time for every call whose result a
    read holds (`Transcripts.Shows`). The module's `rules(pair, context, opts)` takes `pair`,
    `%{tool, input, result, is_error, tool_use_id, at}`, and `context`, `%{agent, session,
    project, cwd, rules_version}`, and answers `{:ok, specs}`, each `%{kind: "show." <> _,
    data: map}`, or `{:refused, reason}`. The call's entry in `conversation/3`, `look` and
    `transcript` then has those `widgets`, and its `widget_problems` by name. Nothing is
    written. Its `version(opts)` answers the rules' version, any term: an answer is kept by
    the call's id, the module, its options and that version, so rules that answer a new
    version are asked again. A version that raises or runs past the bound is each call's
    problem, `{:version, why}`. A function in its place is refused, `{:refused, {:bad,
    :widget_rules, {:not_widget_rules, value}}}`, as is a module without both callbacks;
    options that are not data as `tool_hooks`' are. None by default;

        Config.new(..., widget_rules: {App.Shows, version: 2})
        #=> {:ok, %Config{widget_rules: {App.Shows, [version: 2]}}}

  - `repo_acts`: the git-backed records repos whose acts the `records` verb runs (F-492), name
    to repo, as `CodingAgentFramework.RepoActs.Spec` checks it: the checkout, its
    `remote_branch`, the bounds, the projects that reach it and each act's argv and args. The
    tree starts one `CodingAgentFramework.RepoActs` per repo, the part `{:repo_acts, name}`.
    One out of shape is refused `{:refused, {:bad, :repo_acts, {name, why}}}`. None by
    default;

  - `handover`: the main sessions handed over to a new release, model or account (F-788),
    `%{release:, agents: %{name => %{model:, account:}}, first: [], last: []}`, and with
    `settings: true` restarted in place for declared settings only a start reads (F-895), as
    `CodingAgentFramework.Handover.Config.new/1` checks it. The tree starts
    `CodingAgentFramework.Handover` with it, last. A declaration out of shape is refused
    `{:refused, {:bad, :handover, why}}`. With none, there is no queue at all. Agents only;

  - `node_build`: how a release of the node is built on a host (F-891), `%{project:, command:, out:,
    timeout:, sync:, lease_wait:, cores:}`, as `CodingAgentFramework.Deploy.Build.config/1` checks it;
    `project` is one of `projects`. `CodingAgentFramework.build_node/3` builds it, on a host whose
    entry has a `node:`. One out of shape is refused `{:refused, {:bad, :node_build, why}}`. None by default.
    Agents only;

  - `dialogs`: how a startup dialog is answered (F-140, `Sessions`' `dialog:`), its kind
    (`:trust`, `:imports`, `:add_dir`) to the label of the option to press; a kind not named, or a label
    the dialog does not show, waits on a person (the `dialog` prompt). None by default: every
    dialog waits. A start's menu (`:start_menu`, F-203) has no default and is refused here.
    `dialog/3` is the answer the tree hands `Sessions`;

        iex> {:ok, c} = CodingAgentFramework.Config.new(home: "/srv/caf", instance: "a",
        ...>   programs: %{}, accounts: [], ports: %{intake: 1, mcp: 2}, claude: "/bin/claude",
        ...>   env: %{path: "/bin"}, user: "me", dialogs: %{trust: "Yes, I trust this folder"})
        iex> CodingAgentFramework.Config.dialog(c, :trust, ["No, exit", "Yes, I trust this folder"])
        {:answer, "Yes, I trust this folder"}
        iex> CodingAgentFramework.Config.dialog(c, :imports, ["Yes", "No"])
        :ask

  - `secret_file`: the absolute path of the file that keeps the hooks' secret, which every
    hook, the waiter hook (`Sessions`' `waiter:`, on `ports.intake`) and the heavy commands'
    wrapper post with (`Intake.secret/1`, made at the first start with no access for others).
    The secret itself is never in the config. `<home>/intake.secret` by default;

        iex> {:ok, c} = CodingAgentFramework.Config.new(home: "/srv/caf", instance: "a",
        ...>   programs: %{}, accounts: [], ports: %{intake: 1, mcp: 2}, claude: "/bin/claude",
        ...>   env: %{path: "/bin"}, user: "me")
        iex> c.secret_file
        "/srv/caf/intake.secret"

  - `previous_secret`: the hooks' secret that `secret_file`'s replaced, accepted beside it for a
    declared time (F-878): `%{file: path, until: time}`, the absolute path of its file, another
    than `secret_file`, and a UTC `DateTime`. The sessions that ran across the replacement post
    with it. A start before `until` refuses when the file cannot be read or holds no secret
    (`Intake.secrets/3`); from `until` on it is refused at each post, with no restart, and its
    file is not read. `CodingAgentFramework.replace_secret/1` gives the steps of a replacement.
    nil by default: only the current secret is accepted;

        iex> CodingAgentFramework.Config.new(home: "/srv/caf", instance: "a", programs: %{},
        ...>   accounts: [], ports: %{intake: 1, mcp: 2}, claude: "/bin/claude",
        ...>   env: %{path: "/bin"},
        ...>   user: "me", previous_secret: %{file: "/srv/caf/old.secret", until: nil})
        {:refused, {:bad, :previous_secret}}

  - `restarts`: the tree's restart budget, `%{max_restarts: n, max_seconds: s}` as OTP's
    supervisor takes it: more than `n` restarts in `s` seconds end the tree, and the app's
    supervisor decides. `%{max_restarts: 3, max_seconds: 5}`, OTP's own, by default;

        iex> CodingAgentFramework.Config.new(home: "/srv/caf", instance: "a", programs: %{},
        ...>   accounts: [], ports: %{intake: 1, mcp: 2}, claude: "/bin/claude",
        ...>   env: %{path: "/bin"},
        ...>   user: "me", restarts: %{max_restarts: -1})
        {:refused, {:bad, :restarts}}

  - `parts`: each part's own options, as data, by the part's key in the tree (and `holder`,
    the process holder every part that holds a session shares): the bounds and deadlines the
    parts set by default, which the tree passes over its own wiring. Each is `parts/0`'s:
    `acts` `claims` (the old claims file `Acts` takes once, `<home>/claims.db` by default);
    `holder` `timeout`; `sampler` `interval` (the config's `interval` by default); `intake`
    `deadline`, `tool_deadline`, `waiter_deadline` and `stop_deadline` (each under its hook's
    timeout less the margin `Intake.Plug` waits past it), `beat`, `stop_cap`, and the prune's
    `prune_keep`, `prune_every` and `prune_batch` (a week, a minute and 200 rows, F-341),
    `tool_rows_keep` (a week) and `place_stale` (twice the longer kept span, F-351); `sessions`
    `look` and `poll`; `recoveries` `max_age`, `window` and `end_grace`; `scheduler`
    `queue_bound` and `max_wait` (a count, or a map with every class; `max_wait` is 240 000
    for every class by default, the `landing` class's included, and an app whose landing gates
    queue behind long runs raises the landing's), `age` (or nil), and `short` (F-438, none by
    default): `%{resource: "slot", reserve: 1, under: 1_800_000}` keeps `reserve` units of
    the resource for runs estimated under `under` ms (`Scheduler.Short`), and
    `landing_reserve` (F-672, none by default): `%{resource: "slot", reserve: 1}` keeps
    `reserve` units of the resource for landings (`Scheduler.Reserve`), or for the classes its
    `classes: [:landing, :delegate]` names (F-970: `:landing` among them, and `lease` or
    `job_lease` gives the resource to a class it leaves out); beside a `short` that
    names the same resource, the two reserves must leave a unit of the declared capacity
    (F-680), else `{:scheduler, :landing_reserve}`. Its `lend: %{under: 600_000}` (F-1101, none by
    default) lends a free kept unit to a heavy run estimated under `under` ms while no request the
    unit is kept for waits. And `place_keeps`
    and `place_grace` (F-607): how many times in a row an ended wait's place is kept for an
    ask again under its place key (24 by default, a day of hour-long waits; 0 keeps none) and
    for how long after each wait ends (1 800 000 ms by default). An app that asks again
    itself, as a wrapper looping on `caf-run`, sets `place_keeps` to the same count it loops;
    and `landing_run` (F-668, F-675: the landing grants on a host that pass a heavy run waiting
    there before it has its turn, read from the lease rows, 2 by default) and `hold_grace` (F-668: ms a granted lander row waits
    for a dead holder before it goes back to place 1, 120 000 by default);
    `logins` `max_age`; `records` `prefixes` (each project's key prefix, `%{"app" => "CAT"}`,
    F-430), `table` (an app's status table, `Records.Status.new/1`), `guards` (`{module,
    opts}`, F-558), and the feature kind's `types`, `type_required`, `key_word` and `aliases`
    (`Records.Keys.new/1`, F-578); `mailbox` `take_bound`, `news_bound` (how long a notice that
    needs no answer waits for a row to ride, 900 000 by default, F-1033) and `notify_asks` (a
    boolean, true by default: an ask has
    its asker's main session push it to the operator's phone, F-483); `mains` `clone_timeout` and
    `check_wait` (300 000 by default: how long a waiting start asks again while its account
    checks cannot tell, F-932);
    `delegates` `check_wait`, as for `mains`,
    `idle_bound` (none by default: an idle delegate is not told to its parent), `stall_bound`
    (none by default: a delegate with no tool call and no turn end for that long is not told
    to its parent, F-673) and `end_bound`
    (600 000, 10 minutes, by default: how long a finished delegate whose report was taken stays
    quiet before it ends by itself; an app whose main sessions review a report and queue its
    landing before they message the delegate raises it, F-556), and
    `stay_bound` (3 600 000, an hour, by default: how long a command or a lost login keeps a finished delegate on
    another host before its parent is told, F-891); `mover`
    `timeout`, `stop` and `resume_wait`; `limits` `margin`, `credits`, `bound`, `move_after`, `look_after`, `share` (a number above 0
    and at most 1: the share of an account's weekly allowance at which its agents move, 0.9 by
    default, F-686) and `share_cap` (share moves open at once, 3 by default);
    `stuck_backgrounds` `quiet`; `hooks_silent` `bound` and `slack`; `interventions` `person` (the actor of a
    person's interventions, `"person"` by default), `settle` and `slack`; `registry`,
    `transcripts` and `stream` `timeout`; `registry` `follow` (F-731: ms to its next read while a
    turn is in flight, 1 s by default, at most 60 s; a test tree sets it short); `stream` `wake`; `mcp` `cap`; `services`
    `follow_poll` (F-710: how often each service that follows a branch fetches its head, 120 000
    ms by default; a `merge` call wakes the services that follow its trunk at once); `intake_http` and `mcp_http`
    `shutdown_timeout`, how long a listener waits on its open connections at a stop before it
    ends them (5 s by default; about 500 ms is enough, since a stop ends a held hook either
    way, F-314), and `fd`, a listening socket the app holds open across a restart of its node
    (systemd's `LISTEN_FDS`, launchd's `Sockets`) for the listener to take in place of opening
    its own (none by default, F-413): it must be bound to 127.0.0.1 on the listener's port in
    `ports`, or the start is refused `{:refused, {:fd_not_loopback, part, {ip, port}}}`, and one
    the node cannot listen on is refused `{:refused, {:fd_unusable, part, reason}}`; a
    listener its supervisor restarts takes the same fd again; `intake_drain` `timeout`, how long a stop's drain waits for each held hook's
    pass to be written before the listener goes (2 s by default, F-335), and the bound of the
    scheduler's drain's call at a stop too (F-340) and of the remote runs' drain's wait for
    each followed stream's end (F-354); `prompts` `tool_input_bound`, the most
    bytes of a held permission's input as JSON its prompt's `tool_input` carries (a count,
    16 384 by default, F-345); `refusals` `tool_input_bound`, the same bound of a refused
    call's `tool_input` (F-381); `tracker` `open_work`, `[until_flags: [{program, flag}]]`
    (F-446, each a string that is not empty; `Tracker.start_link/1`), and `load_timeout`, the bound
    of each source's first read (60 s by default, F-866). Each is ms but for a
    count, a boolean, a name, an fd and the shapes named above. An option not named is the
    part's own default. A part or option it does not know, or a value out of shape, is refused
    naming both, `{:refused, {:bad, :parts, {part, option}}}`.

        iex> {:ok, c} = CodingAgentFramework.Config.new(home: "/srv/caf", instance: "a",
        ...>   programs: %{}, accounts: [], ports: %{intake: 1, mcp: 2}, claude: "/bin/claude",
        ...>   env: %{path: "/bin"}, user: "me",
        ...>   parts: %{delegates: %{idle_bound: 600_000, end_bound: 7_200_000}})
        iex> CodingAgentFramework.Config.options(c, :delegates, host: "ws")
        [host: "ws", idle_bound: 600_000, end_bound: 7_200_000]
        iex> CodingAgentFramework.Config.new(home: "/srv/caf", instance: "a", programs: %{},
        ...>   accounts: [], ports: %{intake: 1, mcp: 2}, claude: "/bin/claude",
        ...>   env: %{path: "/bin"}, user: "me", parts: %{delegates: %{end_bound: "2h"}})
        {:refused, {:bad, :parts, {:delegates, :end_bound}}}
        iex> CodingAgentFramework.Config.new(home: "/srv/caf", instance: "a", programs: %{},
        ...>   accounts: [], ports: %{intake: 1, mcp: 2}, claude: "/bin/claude",
        ...>   env: %{path: "/bin"},
        ...>   user: "me", parts: %{intake: %{tool_deadline: 9_000}})
        {:refused, {:bad, :parts, {:intake, :tool_deadline}}}

  - `remedies`: the healer's allow-list (F-182, `CodingAgentFramework.Watch`), symptom kind to
    `%{remedy: remedy | nil, cap: count}`: the one remedy the healer may take for that kind
    (nil for a symptom only shown), and how many of them in one `remedy_bound` (ms, an hour by
    default). By default `Watch.default_remedies/0`, the healer's two acts. The list narrows
    alone (a remedy whose verify failed is dropped) and widens only by the operator, each act a
    row, so a restart never reads this again over them. A list of the app's own replaces the
    default one. A healing kind that it leaves out is not allowed, and is never added. The instance
    adds each default kind with no remedy that it lacks, such as `stuck_link` and `host_down`, since
    those are only shown (F-958). An entry of the list's own is kept, also when it gives such a kind
    a remedy;
  - `tidy`: when the tidy pass over the worktrees runs (F-689, `Sessions.tidy/2`), `%{at: at, cap:
    n}`: `at` `:asked` (by default: only when the operator asks, `CodingAgentFramework.tidy_worktrees/2`)
    or `:ends` (a pass at each sweep `Ends` asks, at an agent's end and a tree's start), and `cap`
    the trees one pass reads (20 by default); with `:ends`, an optional `retry`, the ms a pass put
    off by a held heavy lease or a busy store waits before it tries again (60 000 by default);
  - `viewer`: the size every viewer opens at, `{columns, rows}`: the one the tree hands both
    `Sessions` (a viewer's first open) and `Recoveries` (a lost one reopened), so the two never
    draw at different sizes (F-188's new-2). `{200, 50}` by default;

        iex> CodingAgentFramework.Config.new(home: "/srv/caf", instance: "a", programs: %{},
        ...>   accounts: [], ports: %{intake: 1, mcp: 2}, claude: "/bin/claude",
        ...>   env: %{path: "/bin"},
        ...>   user: "me", viewer: {0, 50})
        {:refused, {:bad, :viewer}}

  - `press_see`: ms a press of a dialog's option, or a typed write, waits for the screen to
    show its keys, each read of it (F-242, from F-238's new-1): the `see:` the tree's `Inlet`
    starts with, and only that: the tree computes the press bound from it once
    (`Inlet.press_bound_at/2`) and gives it to `Sessions` and to each caller of a press (F-245,
    F-828, F-828b).
    The program redraws on the host's loaded
    cores, and a press whose read back passes this is unknown, for a person to press again.
    10 000 by default: five times the 2 s that the real program passed at load 30 on 15 cores,
    and four times the longest whole press the stand-in took at load 50 (F-242's note). A read
    ends as soon as the screen shows the keys, so the bound costs only a press that fails;

        iex> CodingAgentFramework.Config.new(home: "/srv/caf", instance: "a", programs: %{},
        ...>   accounts: [], ports: %{intake: 1, mcp: 2}, claude: "/bin/claude",
        ...>   env: %{path: "/bin"},
        ...>   user: "me", press_see: 0)
        {:refused, {:bad, :press_see}}

  - `role`: `:node` for the one framework process of another host (F-891), `:instance` by
    default. A node starts `node_parts/0` and nothing that decides for the whole instance. It
    keeps its one database, `node.db`, in a home of its own: a node on an instance's home, or an
    instance on a node's, is refused `{:home_kind, recorded}`. It takes the accounts of its host
    and tells the instance of their logins. Its config needs `home`, `instance`, `programs`,
    `env`, `user`, `accounts`, `claude`, `ports`, and `commit`; its
    `workstation` is its own host's name. A key that only an instance reads is refused by name.
    Its `tool_hooks` decide its agents' tool calls there, and a call with no word is refused. A
    command of its `heavy` list runs on its own host, under a lease of the instance
    (`CodingAgentFramework.NodeRules`), so the hosts its entries name are not checked, and the app may give the instance's own list. Of its `projects` it reads
    `setup`, `setup_timeout` and `env`, and each must have all three: the commands that run in a new worktree
    there before its first agent. A command sees the project's `env` alone. It must bear being run twice, and
    print no secret, as the end of its output is in the refusal of a start. One out of shape is `{:bad,
    :projects, {project, why}}`. It reads `test_dbs` too, where a project has it: the server of that host,
    on which its agents there have their test databases;

        iex> node = [role: :node, home: "/srv/caf-node", instance: "a", programs: %{},
        ...>   env: %{path: "/bin"}, user: "caf", accounts: ["work"], claude: "/bin/claude",
        ...>   ports: %{intake: 1, mcp: 2}, workstation: "mac"]
        iex> CodingAgentFramework.Config.new(node)
        {:refused, {:bad, :commit}}
        iex> {:ok, _} = CodingAgentFramework.Config.new(node ++ [commit: "abc", runs_with: "3-aa"])
        iex> CodingAgentFramework.Config.new(node ++ [commit: "abc", mains: %{}])
        {:refused, {:bad, :mains}}

  - `commit`: the app's build, as text, which the two ends of a link compare (`Link`). A node
    needs it, and so does an instance with a host that has a node.
  - `runs_with`: what an instance and a node must have the same for a start or a resume on that node, a
    text that the app makes and gives to both. Make it from the framework's version and a digest of
    all that the node's release reads: its code, its tools and its settings. The framework only compares
    it. Without it the commits are compared, so each deploy closes a node to starts until it is switched. An
    empty one is `{:bad, :runs_with}`.
  - `lent`: a node's accounts whose login there is a copy its instance sends (F-891), none by
    default. Such a login waits when its copy ended, and is never a `login` prompt. A name not in
    `accounts`, or the key on an instance, is `{:bad, :lent}`.
  - `agents`: `false` for a tree that runs no agent (F-195): it starts only the parts a lease
    needs, `agentless/0`'s, the reaper, the instance's `Registry`, `Cues`, `Acts`, the
    `Scheduler`, the `Tracker`, `Copies` and `Jobs`, and none that runs or reads an agent: no
    tmux server, no account's settings, no hooks, no endpoints, and no tool home
    (`ToolHome.prepare/2` is not run, so its jobs run with `env`'s `path` alone). Its
    `Scheduler` asks only a job's owner, `Jobs`, about a lease. A home keeps this kind for its
    life (F-214): the first start records it, and `start_link/1` of the other kind on that home
    answers `{:refused, {:home_kind, recorded}}` (`CodingAgentFramework.home_kind/1` reads it).
    `true` by default. Such a config
    needs only what that tree reads (F-201): `home`, `instance`, `programs` and `env` with its
    `path`, which `Jobs` reads (`{:bad, :env}` without it). `accounts`, `ports`, `claude` and
    `user`, which only the agents' parts read, may be left out there, on macOS too. A key only
    an agent's part reads, `usable`, `tool_hooks`, `extensions`, `loaded` or `dialogs`, is refused there
    if it is given at all, empty or not, `{:bad, key}` (F-209): no part would read it, and an app
    that sets `usable` would believe a start is guarded;

        iex> {:ok, c} = CodingAgentFramework.Config.new(home: "/srv/caf", instance: "a",
        ...>   programs: %{}, env: %{path: "/bin"}, agents: false)
        iex> {c.accounts, c.ports, c.claude}
        {[], nil, nil}
        iex> CodingAgentFramework.Config.new(home: "/srv/caf", instance: "a", programs: %{},
        ...>   env: %{path: "/bin"}, agents: false, usable: {App.Accounts, []})
        {:refused, {:bad, :usable}}
        iex> CodingAgentFramework.Config.new(home: "/srv/caf", instance: "a", programs: %{},
        ...>   env: %{}, agents: false)
        {:refused, {:bad, :env}}

  - `restart_wait`: ms a start waits for an instance of its name that is still exiting
    (`CodingAgentFramework.start_link/1`), so a parent's restart of a tree just killed is not
    refused while the old one ends; 5,000 by default, and never `:infinity`;

        iex> CodingAgentFramework.Config.new(home: "/srv/caf", instance: "a", programs: %{},
        ...>   accounts: [], ports: %{intake: 1, mcp: 2}, claude: "/bin/claude",
        ...>   env: %{path: "/bin"},
        ...>   user: "me", restart_wait: :infinity)
        {:refused, {:bad, :restart_wait}}

  - `sync_bound`: ms each sync of a run on another host may take before it is refused (F-711,
    `Runs.Plug`), `%{usual: 60_000, first: 240_000}` by default. `first` bounds a sync to a
    copy with no sync completed on its host yet, which sends every object and file; `usual`
    bounds every other. Each is a positive integer, `usual` at most `first`, and `first` at most
    `Runs.first_sync_timeout/0`, which the wrapper's ask outlasts; `:infinity` is refused.

        iex> CodingAgentFramework.Config.new(home: "/srv/caf", instance: "a", programs: %{},
        ...>   accounts: [], ports: %{intake: 1, mcp: 2}, claude: "/bin/claude",
        ...>   env: %{path: "/bin"}, user: "me", sync_bound: %{usual: 60_000, first: :infinity})
        {:refused, {:bad, :sync_bound}}

  - `hold_bound`: ms a run's numbered copy on another host stays its own once nobody works for the
    run and no job of it is open (F-923, `Jobs.hold/4`), 30 minutes by default. For that long the
    files of a run whose caller died can still be fetched. A positive integer; `:infinity` is
    refused.

        iex> CodingAgentFramework.Config.new(home: "/srv/caf", instance: "a", programs: %{},
        ...>   accounts: [], ports: %{intake: 1, mcp: 2}, claude: "/bin/claude",
        ...>   env: %{path: "/bin"}, user: "me", hold_bound: :infinity)
        {:refused, {:bad, :hold_bound}}

  - `run_timeout_bound`: ms, the longest run timeout a heavy run on another host or the pool
    may name with `caf-run --timeout` (F-734, `Runs.Plug`'s `max_timeout:`); a longer one is
    refused `bad_timeout` and nothing runs. `Runs.max_timeout/0`, a day, by default; a
    positive integer, never `:infinity`. A pool run's timeout must also fit the pool's `lost`.

        iex> CodingAgentFramework.Config.new(home: "/srv/caf", instance: "a", programs: %{},
        ...>   accounts: [], ports: %{intake: 1, mcp: 2}, claude: "/bin/claude",
        ...>   env: %{path: "/bin"}, user: "me", run_timeout_bound: :infinity)
        {:refused, {:bad, :run_timeout_bound}}

  - `undeclared_cues`: what becomes of a cue whose topic no part declares it writes
    (`CodingAgentFramework.Cues.notify/3`): `:route` by default, handed on as any other, or
    `:raise`, which the framework's own tests set, so a part that writes such a topic fails
    them.

      iex> {:ok, c} = CodingAgentFramework.Config.new(home: "/srv/caf", instance: "a",
      ...>   programs: %{kill: "/bin/kill"}, accounts: ["work"], ports: %{intake: 4790, mcp: 4791},
      ...>   claude: "/bin/claude", env: %{home: "/srv/caf", path: "/bin"}, user: "me")
      iex> {c.workstation, c.hosts, c.projects}
      {"ws", %{}, %{}}
      iex> CodingAgentFramework.Config.new(home: "caf")
      {:refused, {:bad, :home}}
  """

  alias CodingAgentFramework.{
    AccountCheck,
    Backgrounds,
    ClaudeCLI,
    Copies,
    Handover,
    Host,
    Hosts,
    Mains,
    MCP,
    Merge,
    RepoActs,
    Runs,
    Services,
    ToolHooks,
    Usable,
    Watch,
    Waits,
    WidgetRules
  }

  alias CodingAgentFramework.Accounts.KeepChats
  alias CodingAgentFramework.Deploy.Build
  alias CodingAgentFramework.Mains.Checkout
  alias CodingAgentFramework.Pool.{Place, Quiet}
  alias CodingAgentFramework.Scheduler.{Queue, Reserve, Short}
  alias CodingAgentFramework.Sessions.{Dialog, Worktree}

  @enforce_keys [:home, :instance, :programs, :env]
  # What only a tree that runs agents reads, so a config with `agents: false` may leave it out
  # (F-201).
  @agent_keys [:accounts, :ports, :claude]
  # What only an agent's part reads, so a config with `agents: false` that sets it is refused
  # (F-209): an app that sets `usable` there would believe a start is guarded.
  @agent_only [
    :usable,
    :account_check,
    :tool_hooks,
    :extensions,
    :loaded,
    :merge_check,
    :wait_kinds,
    :cuts,
    :dialogs,
    :widget_rules,
    :repo_acts,
    :permission_modes,
    :refused_models,
    :replaced_models,
    :claude_settings,
    :claude_settings_by_kind,
    :sync_bound,
    :hold_bound,
    :run_timeout_bound,
    :previous_secret,
    :handover,
    :node_build
  ]
  # F-891: all a node reads. Any other key would be read nowhere there, so it is refused.
  @node_keys [
    :projects,
    :role,
    :commit,
    :runs_with,
    :lent,
    :home,
    :instance,
    :workstation,
    :programs,
    :env,
    :extensions,
    :loaded,
    :margin,
    :user,
    :accounts,
    :claude,
    :claude_settings,
    :claude_settings_by_kind,
    :tool_hooks,
    :heavy,
    :ports,
    :scope,
    :secret_file,
    :tool_timeout,
    :nice,
    :weight,
    :refused_models,
    :replaced_models,
    :restarts,
    :restart_wait,
    :slow_start,
    :parts,
    :undeclared_cues
  ]
  # F-433, the operator's decision of 2026-12-04, each name read from Claude Code 2.1.322's
  # settings schema: compact at 300k tokens of context, not the model's own point; the word
  # `ultracode` in a prompt starts no workflow; no session quality survey, whose digit keys a
  # typed message could answer; and no recap of the session at a person's return, a request
  # nobody reads.
  @claude_settings %{
    "autoCompactWindow" => 300_000,
    "workflowKeywordTriggerEnabled" => false,
    "feedbackSurveyRate" => 0,
    "awaySummaryEnabled" => false,
    # F-1053, the operator's rule: no chat is deleted. Claude Code's own default is 30 days, and
    # its docs name 3650 for long keeping.
    "cleanupPeriodDays" => 3650
  }
  # Claude Code 2.1.322 takes no smaller window (its schema's floor, and the docs').
  @least_window 100_000
  # An agent's seat and a heavy run's slot, placeholders until measured on the workstation.
  @resources %{"seat" => 4, "slot" => 2}
  @lease %{"seat" => 1}
  @job_lease %{heavy: %{"slot" => 1}, delegate: %{"slot" => 1}, landing: %{"slot" => 1}}
  @time_zone_database Tz.TimeZoneDatabase
  defstruct [
    :home,
    :instance,
    :programs,
    :env,
    accounts: [],
    ports: nil,
    claude: nil,
    claude_settings: @claude_settings,
    claude_settings_by_kind: %{},
    user: nil,
    operator_user: nil,
    workstation: "ws",
    scope: :none,
    hosts: %{},
    workstation_pool: nil,
    pool: nil,
    projects: %{},
    mains: %{},
    git: %{author: nil, projects: %{}},
    main_model: "opus",
    refused_models: [],
    replaced_models: %{},
    permission_modes: %{},
    operator: "operator",
    tool_timeout: 3_600_000,
    margin: 60_000,
    interval: 2_000,
    slow_start: 1_000,
    resources: @resources,
    lease: @lease,
    job_lease: @job_lease,
    nice: %{default: 10},
    weight: %{},
    pressure: nil,
    tool_hooks: nil,
    usable: nil,
    account_check: nil,
    merge_check: nil,
    wait_kinds: %{},
    cuts: nil,
    heavy: [],
    extensions: [],
    loaded: %{},
    dialogs: %{},
    widget_rules: nil,
    repo_acts: %{},
    handover: nil,
    node_build: nil,
    secret_file: nil,
    previous_secret: nil,
    restarts: %{max_restarts: 3, max_seconds: 5},
    parts: %{},
    remedies: Watch.default_remedies(),
    remedy_bound: 3_600_000,
    tidy: %{at: :asked, cap: 20},
    viewer: {200, 50},
    press_see: 10_000,
    agents: true,
    role: :instance,
    commit: nil,
    runs_with: nil,
    lent: [],
    restart_wait: 5_000,
    sync_bound: %{usual: Runs.sync_timeout(), first: Runs.first_sync_timeout()},
    run_timeout_bound: Runs.max_timeout(),
    hold_bound: 30 * 60_000,
    undeclared_cues: :route
  ]

  @type t :: %__MODULE__{}

  # The parts a lease needs (F-195): the reaper every command runs under, the instance's
  # `Registry` and `Cues`, `Acts` (where a part's crash is recorded), the `Tracker`, the
  # `Scheduler`, and `Hosts`, `Copies` and `Jobs`, whose jobs take its leases.
  @agentless [:reaper, :names, :cues, :acts, :tracker, :scheduler, :hosts, :copies, :jobs]

  # The parts of the tree's first list a node starts, then its own (F-891). The rest of that list
  # joins as the units that give a node its agents build it.
  @node_parts [:reaper, :names, :cues, :acts, :stream, :logins, :intake, :intake_http] ++
                [
                  :intake_drain,
                  :registry,
                  :transcripts,
                  :sessions,
                  :link,
                  :reads,
                  :calls,
                  :node_runs,
                  :mcp,
                  :mcp_http,
                  :orders,
                  :node_prompts
                ] ++
                [:node_ends, :ends, :login_facts, :login_events, :once_ends, :listener]

  # macOS cuts a unix socket path at 103 bytes (`Holder`). The tmux server's socket,
  # `<home>/tmux.sock`, is the one whose name is fixed, and tmux would fail on it only at its
  # first command: 103 - 10.
  @max_home 93
  # What a socket path holds beside the home and the name: `/d/<agent>.sock`.
  @socket 103
  @agent_around byte_size("/d/.sock")
  # A service's socket, `<home>/ws/services/<key>.sock` (F-205), 34 bytes after the home: the
  # key's length is `Services.socket_key/1`'s, taken from it so the two never drift.
  @services_around byte_size("/ws/services/.sock") + byte_size(Services.socket_key(""))

  @doc """
  A config from a keyword list or map, checked whole: answers `{:ok, config}`, or
  `{:refused, {:bad, key}}` for the first key out of shape (a key it does not know included),
  `{:refused, {:bad, :home, {:longer_than, 69}}}` (93 for a tree with `agents: false`),
  `{:refused, {:bad, :usable, reason}}`, `{:refused, {:bad, :extensions, reason}}` with the
  extensions' own refusal, or `{:refused, {:bad, :loaded, reason}}`.

      iex> CodingAgentFramework.Config.new(home: "/srv/caf", instance: "a", programs: %{},
      ...>   accounts: [], ports: %{intake: 1, mcp: 2}, claude: "/bin/claude", user: "me",
      ...>   env: %{path: "/bin"},
      ...>   tool_hooks: {Enum, []})
      {:refused, {:bad, :tool_hooks, {:not_tool_hooks, {Enum, []}}}}
      iex> CodingAgentFramework.Config.new(home: "/srv/caf", instance: "a", programs: %{},
      ...>   accounts: [], ports: %{intake: 1, mcp: 2}, claude: "/bin/claude", user: "me",
      ...>   env: %{path: "/bin"},
      ...>   usable: {Enum, []})
      {:refused, {:bad, :usable, {:not_usable, {Enum, []}}}}
      iex> CodingAgentFramework.Config.new(home: "/srv/caf", instance: "a", programs: %{},
      ...>   accounts: [], ports: %{intake: 1, mcp: 2}, claude: "/bin/claude", user: "me",
      ...>   env: %{path: "/bin"},
      ...>   extensions: [%{name: "board"}])
      {:refused, {:bad, :extensions, {:not_an_extension, %{name: "board"}}}}
      iex> CodingAgentFramework.Config.new(home: "/" <> String.duplicate("a", 69))
      {:refused, {:bad, :home, {:longer_than, 69}}}
      iex> CodingAgentFramework.Config.new(home: "/" <> String.duplicate("a", 93), agents: false)
      {:refused, {:bad, :home, {:longer_than, 93}}}
  """
  @spec new(keyword | map) :: {:ok, t} | {:refused, {:bad, atom} | {:bad, atom, term}}
  def new(fields) do
    fields = Map.new(fields)
    agents? = Map.get(fields, :agents, true) != false
    node? = fields[:role] == :node
    required = if agents?, do: @enforce_keys ++ @agent_keys, else: @enforce_keys
    required = if node?, do: required ++ [:user, :commit], else: required
    missing = Enum.find(required, &(not Map.has_key?(fields, &1)))
    unknown = Enum.find(Map.keys(fields), &(not Map.has_key?(__MODULE__.__struct__(), &1)))

    # A node runs no heavy command, so its list needs none of the hosts that its entries name.
    placed = if node?, do: Map.delete(fields, :heavy), else: fields

    unread =
      cond do
        node? -> Enum.find(Map.keys(fields), &(&1 not in @node_keys))
        agents? -> nil
        true -> Enum.find(@agent_only, &Map.has_key?(fields, &1))
      end

    cond do
      not (is_binary(fields[:home]) and Path.type(fields[:home]) == :absolute) ->
        {:refused, {:bad, :home}}

      # The tree's own bound, the nearer of its sockets (F-207): a home that no service can start
      # in is refused here, not at each service's start.
      byte_size(fields.home) > max_home(agents?) ->
        {:refused, {:bad, :home, {:longer_than, max_home(agents?)}}}

      missing ->
        {:refused, {:bad, missing}}

      unknown ->
        {:refused, {:bad, unknown}}

      unread ->
        {:refused, {:bad, unread}}

      Map.get(fields, :role, :instance) not in [:instance, :node] ->
        {:refused, {:bad, :role}}

      not commit?(fields, node?) ->
        {:refused, {:bad, :commit}}

      Map.get(fields, :runs_with) != nil and not typed?(:name, fields.runs_with) ->
        {:refused, {:bad, :runs_with}}

      not lent?(Map.get(fields, :lent, []), fields, node?) ->
        {:refused, {:bad, :lent}}

      agents? and not ports?(fields.ports) ->
        {:refused, {:bad, :ports}}

      # Every tree runs jobs with the PATH of `env` (F-201), and one that runs agents reads it
      # in its supervisor's `init` too (F-203).
      not match?(%{path: path} when is_binary(path), fields.env) ->
        {:refused, {:bad, :env}}

      not instance?(fields.instance) ->
        {:refused, {:bad, :instance}}

      not operator?(fields) ->
        {:refused, {:bad, :operator}}

      (bad = bad_tool_hooks(Map.get(fields, :tool_hooks))) != nil ->
        {:refused, {:bad, :tool_hooks, bad}}

      (bad = bad_usable(Map.get(fields, :usable))) != nil ->
        {:refused, {:bad, :usable, bad}}

      (bad = bad_account_check(Map.get(fields, :account_check))) != nil ->
        {:refused, {:bad, :account_check, bad}}

      (bad = bad_merge_check(Map.get(fields, :merge_check))) != nil ->
        {:refused, {:bad, :merge_check, bad}}

      (bad = bad_wait_kinds(Map.get(fields, :wait_kinds, %{}))) != nil ->
        {:refused, {:bad, :wait_kinds, bad}}

      (bad = ClaudeCLI.bad_model_words(Map.get(fields, :refused_models, []))) != nil ->
        {:refused, {:bad, :refused_models, bad}}

      (bad = bad_replaced(fields)) != nil ->
        {:refused, {:bad, :replaced_models, bad}}

      (bad = bad_model(fields)) != nil ->
        {:refused, bad}

      (bad = bad_cuts(Map.get(fields, :cuts))) != nil ->
        {:refused, {:bad, :cuts, bad}}

      not permission_modes?(Map.get(fields, :permission_modes, %{})) ->
        {:refused, {:bad, :permission_modes}}

      (bad = bad_claude_settings(Map.get(fields, :claude_settings, %{}))) != nil ->
        {:refused, {:bad, :claude_settings, bad}}

      (bad = bad_by_kind(Map.get(fields, :claude_settings_by_kind, %{}))) != nil ->
        {:refused, {:bad, :claude_settings_by_kind, bad}}

      not is_boolean(Map.get(fields, :agents, true)) ->
        {:refused, {:bad, :agents}}

      not match?(n when is_integer(n) and n > 0, Map.get(fields, :restart_wait, 5_000)) ->
        {:refused, {:bad, :restart_wait}}

      not match?(n when is_integer(n) and n > 0, Map.get(fields, :run_timeout_bound, 1)) ->
        {:refused, {:bad, :run_timeout_bound}}

      not match?(n when is_integer(n) and n > 0, Map.get(fields, :hold_bound, 1)) ->
        {:refused, {:bad, :hold_bound}}

      not sync_bound?(Map.get(fields, :sync_bound, %{usual: 1, first: 1})) ->
        {:refused, {:bad, :sync_bound}}

      not user?(fields, agents?) ->
        {:refused, {:bad, :user}}

      not operator_user?(fields) ->
        {:refused, {:bad, :operator_user}}

      # F-552: the lease class `builder` is `delegate`, with no alias. An option still keyed by
      # the old name is refused naming the new one, not read as an unknown class.
      (at = builder_class(fields)) != nil ->
        {:refused, {:bad, at, {:renamed, :builder, :delegate}}}

      # F-348, F-349: each heavy refusal names its entry, so it passes through as it is.
      not match?({:ok, _}, heavy = Runs.heavy(Map.get(fields, :heavy, []))) ->
        heavy

      Map.get(fields, :undeclared_cues, :route) not in [:route, :raise] ->
        {:refused, {:bad, :undeclared_cues}}

      Map.get(fields, :scope, :none) not in Host.scopes() ->
        {:refused, {:bad, :scope}}

      Map.get(fields, :scope) == :systemd_user and not is_map_key(fields.programs, :systemd_run) ->
        {:refused, {:bad, :scope, {:no_program, :systemd_run}}}

      Map.get(fields, :scope) == :systemd_user and not is_map_key(fields.programs, :systemctl) ->
        {:refused, {:bad, :scope, {:no_program, :systemctl}}}

      (bad = bad_hosts(Map.get(fields, :hosts, %{}), Map.get(fields, :workstation, "ws"))) != nil ->
        {:refused, {:bad, :hosts, bad}}

      (bad = bad_lend(fields)) != nil ->
        {:refused, {:bad, :hosts, {bad, :lend}}}

      (bad = bad_pool(fields)) != nil ->
        {:refused, {:bad, :pool, bad}}

      (bad = bad_workstation_pool(fields)) != nil ->
        {:refused, {:bad, :workstation_pool, bad}}

      (bad = bad_quiet(fields)) != nil ->
        {:refused, {:bad, :quiet, bad}}

      # A heavy command placed on a host runs only on one the config declares (F-296).
      (bad = heavy_host(placed)) != nil ->
        {:refused, {:bad, :heavy, {:no_host, bad}}}

      # A pool host takes only pool requests (F-370), so a host order or a host's resource
      # naming one would be refused `pool_host` at every lease (F-623's new-1, F-624).
      (bad = heavy_pool_host(placed)) != nil ->
        {name, i} = bad
        {:refused, {:bad, :heavy, {:pool_host, name, i}}}

      (bad = pool_host_resource(fields)) != nil ->
        {:refused, {:bad, :resources, {:pool_host, bad}}}

      # A pool entry with no pool host to grant it would be refused at every run (F-396's
      # new-1), so the config is refused at start.
      (i = no_pool_host(placed)) != nil ->
        {:refused, {:bad, :heavy, {:no_pool_host, i}}}

      (unmet = unmet(placed)) != nil ->
        {label, i} = unmet
        {:refused, {:bad, :heavy, {:unmet, label, i}}}

      (no_fit = no_fit(placed)) != nil ->
        {needs, i} = no_fit
        {:refused, {:bad, :heavy, {:no_fit, needs, i}}}

      Watch.check_remedies(Map.get(fields, :remedies, %{})) != :ok ->
        {:refused, {:bad, :remedies}}

      not match?(n when is_integer(n) and n > 0, Map.get(fields, :remedy_bound, 1)) ->
        {:refused, {:bad, :remedy_bound}}

      not match?(
        %{at: at, cap: n} when at in [:asked, :ends] and is_integer(n) and n > 0,
        Map.get(fields, :tidy, %{at: :asked, cap: 20})
      ) or
          not match?(
            r when r == nil or (is_integer(r) and r > 0),
            Map.get(Map.get(fields, :tidy, %{}), :retry)
          ) ->
        {:refused, {:bad, :tidy}}

      not match?(
        {c, r} when is_integer(c) and c > 0 and is_integer(r) and r > 0,
        Map.get(fields, :viewer, {200, 50})
      ) ->
        {:refused, {:bad, :viewer}}

      not match?(n when is_integer(n) and n > 0, Map.get(fields, :press_see, 1)) ->
        {:refused, {:bad, :press_see}}

      not nice?(Map.get(fields, :nice, %{})) ->
        {:refused, {:bad, :nice}}

      node? and is_map_key(fields, :weight) ->
        {:refused, {:bad, :weight, :node}}

      not Runs.weight?(Map.get(fields, :weight, %{})) ->
        {:refused, {:bad, :weight}}

      Map.get(fields, :weight, %{}) != %{} and Map.get(fields, :scope) == :systemd_user and
          not is_map_key(fields.programs, :busctl) ->
        {:refused, {:bad, :weight, {:no_program, :busctl}}}

      not dialogs?(Map.get(fields, :dialogs, %{})) ->
        {:refused, {:bad, :dialogs}}

      (bad = bad_widget_rules(Map.get(fields, :widget_rules))) != nil ->
        {:refused, {:bad, :widget_rules, bad}}

      (bad = bad_repo_acts(Map.get(fields, :repo_acts, %{}))) != nil ->
        {:refused, {:bad, :repo_acts, bad}}

      (bad = bad_handover(Map.get(fields, :handover))) != nil ->
        {:refused, {:bad, :handover, bad}}

      (bad = bad_node_build(Map.get(fields, :node_build), Map.get(fields, :projects, %{}))) != nil ->
        {:refused, {:bad, :node_build, bad}}

      not secret_file?(Map.get(fields, :secret_file)) ->
        {:refused, {:bad, :secret_file}}

      not previous_secret?(fields) ->
        {:refused, {:bad, :previous_secret}}

      not restarts?(Map.get(fields, :restarts, %{max_restarts: 3, max_seconds: 5})) ->
        {:refused, {:bad, :restarts}}

      not is_map(Map.get(fields, :parts, %{})) ->
        {:refused, {:bad, :parts}}

      (bad = bad_part(Map.get(fields, :parts, %{}), resources(fields), leases(fields))) != nil ->
        {:refused, {:bad, :parts, bad}}

      true ->
        fields = Map.update(fields, :nice, %{default: 10}, &Map.merge(%{default: 10}, &1))
        fields = Map.update(fields, :claude_settings, @claude_settings, &with_defaults/1)
        c = struct!(__MODULE__, fields)
        c = if c.user && is_map(c.env), do: %{c | env: Map.put(c.env, :user, c.user)}, else: c
        c = %{c | secret_file: c.secret_file || path(c, "intake.secret")}

        with {:ok, bundles} <- extensions(c, fn _key -> nil end),
             :ok <- loaded(c, bundles) do
          # A node keeps no checkout that a project names.
          filled = if node?, do: %{}, else: c.projects
          projects = Map.new(filled, fn {n, p} -> {n, Mains.project(c.home, n, p)} end)

          # Two projects in one checkout directory (F-156).
          same = Checkout.same_dir(projects)

          cond do
            node? ->
              node_projects(c)

            same ->
              {dir, names} = same
              {:refused, {:bad, :projects, {:same_dir, dir, names}}}

            bad = bad_copies(projects, :copy_setup, &Copies.Setup.check/2) ->
              {:refused, {:bad, :copy_setup, bad}}

            bad = bad_copies(projects, :copy_keep, &Copies.Keep.check/2) ->
              {:refused, {:bad, :copy_keep, bad}}

            bad = bad_copies(projects, :copies, &Copies.Keep.check_number/2) ->
              {:refused, {:bad, :copies, bad}}

            bad = bad_test_dbs(projects) ->
              {:refused, {:bad, :test_dbs, bad}}

            true ->
              {:ok, %{c | projects: projects}}
          end
        end
    end
  end

  # The first project, by name, whose `key` (`copy_setup`, F-617, `copy_keep` or `copies`, F-923) is out
  # of shape, against its own tree's name, the checkout folder `Mains.project/3` fills in.
  defp bad_copies(projects, key, check) do
    Enum.find_value(Enum.sort(projects), fn {name, project} ->
      case check.(Map.get(project, key), project.dir) do
        :ok -> nil
        {:bad, why} -> {name, why}
      end
    end)
  end

  # F-705: a project's test database server, the parts of `TestDbs.new/1` the app names; the
  # tree adds the workstation's host and the instance's eight hex digits.
  defp bad_test_dbs(projects) do
    Enum.find_value(Enum.sort(projects), fn {name, project} ->
      case Map.get(project, :test_dbs) do
        nil -> nil
        %{} = dbs -> if key = bad_test_dbs_key(dbs), do: {name, key}
        _ -> {name, :not_a_map}
      end
    end)
  end

  defp bad_test_dbs_key(dbs) do
    absolute? = &(is_binary(&1) and String.starts_with?(&1, "/"))

    checks = [
      psql: absolute?,
      socket: absolute?,
      port: &(is_binary(&1) and &1 =~ ~r/\A[0-9]{1,5}\z/),
      timeout: &(is_integer(&1) and &1 > 0)
    ]

    case Map.keys(dbs) -- Keyword.keys(checks) do
      [] -> Enum.find_value(checks, fn {key, ok?} -> if !ok?.(dbs[key]), do: key end)
      [key | _] -> {:unknown, key}
    end
  end

  @doc """
  The bundles the config's `extensions` make, in order: each module's `bundle(opts, part)`,
  checked whole with `MCP.extensions/3`. `part` answers a part's process by its key, or nil.
  The tree hands it the live lookup when `MCP` starts; `new/1` checks with one that answers
  nil. Answers `{:ok, bundles}` or `{:refused, {:bad, :extensions, reason}}`: `{:not_an_extension,
  entry}` (not a `{module, opts}` whose module has `bundle/2`), `{:not_data, module}` (a
  function, pid, port or reference in its options), `{:raised, module, message}`, or the
  bundles' own refusal.
  """
  @spec extensions(t, (atom -> pid | nil)) :: {:ok, [map]} | {:refused, {:bad, :extensions, term}}
  def extensions(%__MODULE__{} = c, part) do
    with {:ok, bundles} <- bundles(c.extensions, part),
         {:ok, _tools} <- MCP.extensions(bundles, c.tool_timeout, c.margin) do
      {:ok, bundles}
    else
      {:refused, why} -> {:refused, {:bad, :extensions, why}}
    end
  end

  # The bundles passed `MCP.extensions/3` already, which gives their tools' names (F-1082).
  defp loaded(c, bundles) do
    {:ok, tools} = MCP.extensions(bundles, c.tool_timeout, c.margin)

    case MCP.loaded(c.loaded, tools) do
      {:ok, _} -> :ok
      {:refused, why} -> {:refused, {:bad, :loaded, why}}
    end
  end

  defp bundles(entries, part) when is_list(entries) do
    Enum.reduce_while(entries, {:ok, []}, fn entry, {:ok, acc} ->
      case bundle(entry, part) do
        {:ok, b} -> {:cont, {:ok, acc ++ [b]}}
        refused -> {:halt, refused}
      end
    end)
  end

  defp bundles(entries, _part), do: {:refused, {:not_an_extension, entries}}

  defp bundle({module, opts} = entry, part) when is_atom(module) do
    cond do
      not (Code.ensure_loaded?(module) and function_exported?(module, :bundle, 2)) ->
        {:refused, {:not_an_extension, entry}}

      (bad = not_data(opts)) != nil ->
        {:refused, bad_data(module, bad)}

      true ->
        try do
          {:ok, module.bundle(opts, part)}
        rescue
          e -> {:refused, {:raised, module, Exception.message(e)}}
        end
    end
  end

  defp bundle(entry, _part), do: {:refused, {:not_an_extension, entry}}

  # Plain data, what a config file could hold: the first value in `v` that is not, or nil. A
  # struct is not (a `Config` handed as an option, F-201), and is named by its module.
  defp not_data(v) when is_function(v) or is_pid(v) or is_port(v) or is_reference(v), do: v
  defp not_data(%s{}) when is_atom(s), do: {:struct, s}
  defp not_data([h | t]), do: not_data(h) || not_data(t)
  defp not_data(v) when is_tuple(v), do: not_data(Tuple.to_list(v))
  defp not_data(%{} = v), do: Enum.find_value(v, fn {k, x} -> not_data(k) || not_data(x) end)
  defp not_data(_v), do: nil

  defp bad_data(module, {:struct, s}), do: {:not_data, module, {:struct, s}}
  defp bad_data(module, _v), do: {:not_data, module}

  @doc """
  The answer the config's `dialogs` gives startup dialog `kind` showing `options`, as
  `Sessions`' `dialog:` callback answers: `{:answer, label}` for the label it names when the
  dialog shows it, else `:ask` (a person answers).
  """
  @spec dialog(t, Dialog.kind(), [String.t()]) :: {:answer, String.t()} | :ask
  def dialog(%__MODULE__{dialogs: dialogs}, kind, options) do
    label = Map.get(dialogs, kind)
    if label in options, do: {:answer, label}, else: :ask
  end

  defp dialogs?(d) do
    is_map(d) and
      Enum.all?(d, fn {kind, label} ->
        kind in Dialog.preset_kinds() and is_binary(label) and label != "" and
          not (label =~ ~r/[[:cntrl:]]/)
      end)
  end

  @doc """
  The CPU niceness the config's `nice` gives what is launched for lease class `class`, or for
  what has no class (`nil`): the class's own, else `default` (F-312).
  """
  @spec nice(t, atom | nil) :: 0..19
  def nice(%__MODULE__{nice: nice}, class), do: Map.get(nice, class, nice.default)

  @doc """
  Every class's niceness and the default, as `Jobs` and `Runs` take them (`nice:`).

      iex> {:ok, c} = CodingAgentFramework.Config.new(home: "/srv/caf", instance: "a",
      ...>   programs: %{}, env: %{path: "/bin"}, agents: false, nice: %{heavy: 15})
      iex> CodingAgentFramework.Config.nices(c)
      %{delegate: 10, default: 10, heavy: 15, landing: 10, main: 10}
  """
  @spec nices(t) :: %{atom => 0..19}
  def nices(%__MODULE__{} = c),
    do: Map.new([:default | Queue.classes()], &{&1, nice(c, &1)})

  @doc """
  The processor weights of the runs that hold a lease, as `Runs` takes them (`weight:`), or that this host has
  none: only a scope of the user's systemd has a weight.

      iex> fields = [home: "/srv/caf", instance: "a", env: %{path: "/bin"}, agents: false,
      ...>   programs: %{systemd_run: "/r", systemctl: "/c", busctl: "/b"}, weight: %{heavy: 200}]
      iex> {:ok, c} = CodingAgentFramework.Config.new([scope: :systemd_user] ++ fields)
      iex> CodingAgentFramework.Config.weights(c)
      {:ok, %{heavy: 200}}
      iex> {:ok, c} = CodingAgentFramework.Config.new(fields)
      iex> CodingAgentFramework.Config.weights(c)
      {:unsupported, {:scope, :none}}
  """
  @spec weights(t) :: {:ok, %{atom => 101..10_000}} | {:unsupported, {:scope, atom}}
  def weights(%__MODULE__{weight: weight, scope: scope})
      when weight == %{} or scope == :systemd_user,
      do: {:ok, weight}

  def weights(%__MODULE__{scope: scope}), do: {:unsupported, {:scope, scope}}

  # Each class's niceness and the default's, each 0 to 19: lowering needs no privilege, and
  # raising would.
  defp nice?(nice) when is_map(nice),
    do:
      Enum.all?(nice, fn {k, n} ->
        k in [:default | Queue.classes()] and is_integer(n) and n in 0..19
      end)

  defp nice?(_nice), do: false

  # The first option that names the old lease class `builder`: a class-keyed map (`nice`,
  # `job_lease`, the `Scheduler`'s `queue_bound` and `max_wait` under `parts`) or a heavy
  # entry's `class`. Nil when none does.
  defp builder_class(fields) do
    scheduler = with %{scheduler: %{} = opts} <- Map.get(fields, :parts, %{}), do: opts

    keyed =
      [nice: Map.get(fields, :nice), job_lease: Map.get(fields, :job_lease)] ++
        for(
          key <- [:queue_bound, :max_wait],
          is_map(scheduler),
          do: {{:parts, :scheduler, key}, scheduler[key]}
        )

    heavy = Map.get(fields, :heavy, [])

    cond do
      at =
          Enum.find_value(keyed, fn {at, map} ->
            is_map(map) and is_map_key(map, :builder) and at
          end) ->
        at

      is_list(heavy) and Enum.any?(heavy, &match?(%{class: :builder}, &1)) ->
        :heavy

      true ->
        nil
    end
  end

  defp secret_file?(nil), do: true
  defp secret_file?(path), do: path?(path)

  # The same file under both keys would be no replacement: refused, not read twice.
  defp previous_secret?(fields) do
    current = Map.get(fields, :secret_file) || Path.join(fields.home, "intake.secret")

    case Map.get(fields, :previous_secret) do
      nil ->
        true

      %{file: file, until: %DateTime{time_zone: "Etc/UTC"}} = previous ->
        map_size(previous) == 2 and path?(file) and Path.expand(file) != Path.expand(current)

      _ ->
        false
    end
  end

  defp path?(path), do: is_binary(path) and Path.type(path) == :absolute

  defp restarts?(%{max_restarts: n, max_seconds: s} = r) when map_size(r) == 2,
    do: is_integer(n) and n >= 0 and is_integer(s) and s > 0

  defp restarts?(_r), do: false

  # Each part's own options an app may set, by type: ms (a positive integer, `{:ms, below}`
  # under a bound), a count, a path, or one by class. `Intake`'s deadlines stay under each
  # hook's timeout (600 s and 10 s, `Intake.hooks/4`; `Intake.waiter_hook/5`'s 7,200 s) less
  # the margin `Intake.Plug` waits past them (5 s, 1.5 s, 5 s, 5 s).
  @parts %{
    acts: [claims: :path],
    holder: [timeout: :ms],
    sampler: [interval: :ms],
    intake: [
      deadline: {:ms, 595_000},
      tool_deadline: {:ms, 8_500},
      waiter_deadline: {:ms, 7_195_000},
      stop_deadline: {:ms, 595_000},
      beat: :ms,
      stop_cap: :count,
      prune_keep: :ms,
      prune_every: :ms,
      prune_batch: :count,
      tool_rows_keep: :ms,
      place_stale: :ms
    ],
    sessions: [look: :ms, poll: :ms],
    recoveries: [max_age: :ms, window: :ms, end_grace: :ms],
    scheduler: [
      queue_bound: :by_class,
      max_wait: :by_class,
      age: :ms_or_nil,
      short: :short,
      landing_reserve: :landing_reserve,
      place_keeps: :count_or_zero,
      place_grace: :ms,
      landing_run: :count,
      hold_grace: :ms
    ],
    logins: [max_age: :ms],
    login_facts: [again_after: :ms],
    once_ends: [every: :ms],
    records: [
      prefixes: :prefixes,
      table: :status_table,
      guards: :module_opts,
      types: :record_types,
      type_required: :boolean,
      key_word: :key_word,
      aliases: :key_words
    ],
    mailbox: [
      take_bound: :ms,
      news_bound: :ms,
      switch_wait: :ms,
      switch_read_back: :ms,
      switch_fresh: :ms,
      notify_asks: :boolean
    ],
    prompts: [tool_input_bound: :count],
    refusals: [tool_input_bound: :count],
    mains: [clone_timeout: :ms, check_wait: :ms],
    delegates: [
      idle_bound: :ms,
      stall_bound: :ms,
      end_bound: :ms,
      stay_bound: :ms,
      check_wait: :ms
    ],
    mover: [timeout: :ms, stop: :ms, resume_wait: :ms],
    limits: [
      margin: :ms,
      credits: :ms,
      bound: :count,
      move_after: :ms,
      look_after: :ms,
      share: :share,
      share_cap: :count
    ],
    stuck_backgrounds: [quiet: :ms],
    hooks_silent: [bound: :ms, slack: :ms],
    interventions: [person: :name, settle: :ms, slack: :ms],
    # F-731: the Registry's next read while a turn is in flight, 1 s by default, at most 60 s.
    registry: [timeout: :ms, follow: {:ms, 60_001}],
    transcripts: [timeout: :ms],
    stream: [timeout: :ms, wake: :ms],
    mcp: [cap: :ms],
    services: [follow_poll: :ms],
    intake_http: [shutdown_timeout: :ms, fd: :fd],
    intake_drain: [timeout: :ms],
    mcp_http: [shutdown_timeout: :ms, fd: :fd],
    tracker: [open_work: :open_work, load_timeout: :ms]
  }

  @doc """
  Each part's options the config's `parts` may set, by the part's key, each with its type.

      iex> CodingAgentFramework.Config.parts()[:holder]
      [timeout: :ms]
  """
  @spec parts() :: %{atom => keyword}
  def parts, do: @parts

  @doc """
  The options the tree starts part `key` with: its own wiring `opts`, and over it the
  config's `parts` for that key.

  The order is fixed: the wiring `opts` the config does not set, in their own order, then the
  config's options in the order `parts/0` declares them for the part, then any it does not
  declare, sorted by name. A map lists atom keys in the order the VM made the atoms, so the
  order is never taken from the map.

      iex> {:ok, c} = CodingAgentFramework.Config.new(home: "/srv/caf", instance: "a",
      ...>   programs: %{}, accounts: [], ports: %{intake: 1, mcp: 2}, claude: "/bin/claude",
      ...>   env: %{path: "/bin"}, user: "me", parts: %{sampler: %{interval: 500}})
      iex> CodingAgentFramework.Config.options(c, :sampler, db: "caf.db", interval: 2_000)
      [db: "caf.db", interval: 500]
      iex> {:ok, c} = CodingAgentFramework.Config.new(home: "/srv/caf", instance: "a",
      ...>   programs: %{}, accounts: [], ports: %{intake: 1, mcp: 2}, claude: "/bin/claude",
      ...>   env: %{path: "/bin"}, user: "me", parts: %{mover: %{resume_wait: 3, timeout: 1}})
      iex> CodingAgentFramework.Config.options(c, :mover, db: "caf.db")
      [db: "caf.db", timeout: 1, resume_wait: 3]
  """
  @spec options(t, atom, keyword) :: keyword
  def options(%__MODULE__{parts: parts}, key, opts) do
    declared = Keyword.keys(Map.get(@parts, key, []))
    # Declared options sort by their place in `parts/0`, the rest after them by name.
    place = fn {name, _value} ->
      {Enum.find_index(declared, &(&1 == name)) || length(declared), name}
    end

    Keyword.merge(opts, Enum.sort_by(Map.get(parts, key, %{}), place))
  end

  # The first part or `{part, option}` out of shape, or nil.
  defp bad_part(parts, resources, leases) do
    Enum.find_value(parts, fn {part, opts} ->
      allowed = Map.get(@parts, part)

      cond do
        allowed == nil or not is_map(opts) ->
          part

        bad = Enum.find(opts, fn {k, v} -> not typed?(Keyword.get(allowed, k), v) end) ->
          {part, elem(bad, 0)}

        # F-680: the two reserves on one resource leave a unit for a long heavy run. F-970: the
        # classes the kept units serve are not all that take the resource.
        part == :scheduler and
            not (Reserve.shape?(opts[:landing_reserve], opts[:short], resources) and
                     Reserve.others?(opts[:landing_reserve], leases)) ->
          {part, :landing_reserve}

        true ->
          nil
      end
    end)
  end

  defp typed?(:ms, v), do: is_integer(v) and v > 0
  defp typed?({:ms, below}, v), do: typed?(:ms, v) and v < below
  defp typed?(:count, v), do: is_integer(v) and v > 0
  defp typed?(:count_or_zero, v), do: is_integer(v) and v >= 0
  defp typed?(:share, v), do: is_number(v) and v > 0 and v <= 1
  defp typed?(:boolean, v), do: is_boolean(v)
  # `:gen_tcp` reads a negative fd as none and opens a socket of its own (F-413).
  defp typed?(:fd, v), do: is_integer(v) and v >= 0
  defp typed?(:path, v), do: path?(v)
  defp typed?(:name, v), do: is_binary(v) and String.trim(v) != ""

  # A record key's prefix is uppercase letters and digits, so `CAT-FEAT-12` parses (F-430).
  defp typed?(:prefixes, %{} = v),
    do:
      Enum.all?(v, fn {p, pre} ->
        is_binary(p) and is_binary(pre) and pre =~ ~r/\A[A-Z][A-Z0-9]*\z/
      end)

  defp typed?(:prefixes, _v), do: false

  # F-558: an app's status table, checked as `Records` checks it at its start, and its guards.
  defp typed?(:status_table, v), do: match?({:ok, _}, CodingAgentFramework.Records.Status.new(v))
  defp typed?(:module_opts, {module, _opts}), do: is_atom(module) and module != nil
  defp typed?(:module_opts, _v), do: false

  # F-578: the feature kind's types and words, checked as `Records` checks them at its start.
  defp typed?(:record_types, v), do: CodingAgentFramework.Records.Keys.types?(v)
  defp typed?(:key_word, v), do: CodingAgentFramework.Records.Keys.word?(v)
  defp typed?(:key_words, v), do: CodingAgentFramework.Records.Keys.words?(v)

  # F-446: `Tracker`'s `open_work` holds only `until_flags`, each a program's base name and the
  # flag that takes its whole seconds, neither empty.
  defp typed?(:open_work, v) when is_list(v) do
    flags = if Keyword.keyword?(v), do: Keyword.get(v, :until_flags, []), else: nil

    Keyword.keyword?(v) and Keyword.keys(v) -- [:until_flags] == [] and is_list(flags) and
      Enum.all?(flags, &until_flag?/1)
  end

  defp typed?(:open_work, _v), do: false
  defp typed?(:ms_or_nil, v), do: v == nil or typed?(:ms, v)
  defp typed?(:short, v), do: Short.shape?(v)
  defp typed?(:landing_reserve, v), do: Reserve.shape?(v, nil)

  defp typed?(:by_class, %{} = v),
    do:
      Enum.sort(Map.keys(v)) == Enum.sort(Queue.classes()) and
        Enum.all?(v, &typed?(:ms, elem(&1, 1)))

  defp typed?(:by_class, v), do: typed?(:ms, v)
  defp typed?(nil, _v), do: false

  defp until_flag?({program, flag}) when is_binary(program) and is_binary(flag),
    do: program != "" and flag != ""

  defp until_flag?(_flag), do: false

  # Why `tool_hooks` is out of shape, or nil: a `{module, opts}` whose module has a hook's
  # callback and whose options are data, as an extension's are.
  defp bad_tool_hooks(nil), do: nil

  defp bad_tool_hooks({module, opts} = entry) when is_atom(module) do
    cond do
      ToolHooks.implemented(module) == [] -> {:not_tool_hooks, entry}
      (bad = not_data(opts)) != nil -> bad_data(module, bad)
      true -> nil
    end
  end

  defp bad_tool_hooks(other), do: {:not_tool_hooks, other}

  # Why `usable` is out of shape, or nil: a `{module, opts}` whose module has `usable?/3` and
  # whose options are data, as `tool_hooks`' are. A function in its place is no module.
  defp bad_usable(nil), do: nil

  defp bad_usable({module, opts} = entry) when is_atom(module) do
    cond do
      not Usable.implemented?(module) -> {:not_usable, entry}
      (bad = not_data(opts)) != nil -> bad_data(module, bad)
      true -> nil
    end
  end

  defp bad_usable(other), do: {:not_usable, other}

  # Why `widget_rules` is out of shape, or nil, as `usable` is (F-478).
  defp bad_widget_rules(nil), do: nil

  defp bad_widget_rules({module, opts} = entry) when is_atom(module) do
    cond do
      not WidgetRules.implemented?(module) -> {:not_widget_rules, entry}
      (bad = not_data(opts)) != nil -> bad_data(module, bad)
      true -> nil
    end
  end

  defp bad_widget_rules(other), do: {:not_widget_rules, other}

  # Why `account_check` is out of shape, or nil, as `usable` is (F-849).
  defp bad_account_check(nil), do: nil

  defp bad_account_check({module, opts} = entry) when is_atom(module) do
    cond do
      not AccountCheck.implemented?(module) -> {:not_account_check, entry}
      (bad = not_data(opts)) != nil -> bad_data(module, bad)
      true -> nil
    end
  end

  defp bad_account_check(other), do: {:not_account_check, other}

  # Why `merge_check` is out of shape, or nil: a `{module, opts}` whose module has
  # `merge_check/3` and whose options are data, as `usable`'s are.
  defp bad_merge_check(nil), do: nil

  defp bad_merge_check({module, opts} = entry) when is_atom(module) do
    cond do
      not Merge.implemented?(module) -> {:not_merge_check, entry}
      (bad = not_data(opts)) != nil -> bad_data(module, bad)
      true -> nil
    end
  end

  defp bad_merge_check(other), do: {:not_merge_check, other}

  # The first kind of wait out of shape, `{name, why}`, or nil (F-888).
  defp bad_wait_kinds(%{} = kinds) when not is_struct(kinds) do
    names = Waits.Kinds.names()

    Enum.find_value(kinds, fn {name, entry} ->
      why =
        cond do
          not (is_binary(name) and name != "") -> :name
          name in names -> :taken
          true -> bad_wait_kind(entry, names ++ Map.keys(kinds))
        end

      if why, do: {name, why}
    end)
  end

  defp bad_wait_kinds(other), do: {:not_wait_kinds, other}

  defp bad_wait_kind({module, opts}, names) when is_atom(module) do
    case not_data(opts) do
      nil -> Waits.Kind.problem(module, names)
      bad -> bad_data(module, bad)
    end
  end

  defp bad_wait_kind(other, _names), do: {:not_wait_kind, other}

  # Why the app's say on which commands only wait is out of shape, or nil (F-888).
  defp bad_cuts(nil), do: nil

  defp bad_cuts({module, opts}) when is_atom(module) do
    case not_data(opts) do
      nil -> Backgrounds.Cuts.problem(module)
      bad -> bad_data(module, bad)
    end
  end

  defp bad_cuts(other), do: {:not_cuts, other}

  # The first repo out of shape, `{name, why}`, or nil (F-492).
  defp bad_repo_acts(repos) do
    case RepoActs.Spec.check(repos) do
      :ok -> nil
      {:refused, why} -> why
    end
  end

  defp bad_replaced(fields) do
    replaced = Map.get(fields, :replaced_models, %{})
    ClaudeCLI.bad_replaced_models(replaced, Map.get(fields, :refused_models, []))
  end

  # The first model the config itself names that its `refused_models` refuses (F-915) or its
  # `replaced_models` replaces (F-1054), or nil. A
  # handover out of shape is `bad_handover/1`'s.
  defp bad_model(fields) do
    handed =
      case fields[:handover] && Handover.Config.new(fields.handover) do
        {:ok, config} -> for {_, want} <- Enum.sort(config.agents), do: {:handover, want.model}
        _ -> []
      end

    # The default is judged as a declared one is. A node starts no main session.
    default = if fields[:role] != :node, do: __MODULE__.__struct__().main_model
    main = Map.get(fields, :main_model, default)

    refused = Map.get(fields, :refused_models, [])
    replaced = Map.get(fields, :replaced_models, %{})

    Enum.find_value([{:main_model, main} | handed], fn {key, model} ->
      case ClaudeCLI.allowed(model, refused, replaced) do
        :ok -> nil
        {:refused, why} -> {:bad, key, why}
      end
    end)
  end

  # The first problem of the handover's declaration, or nil (F-788).
  defp bad_handover(nil), do: nil

  defp bad_handover(declared) do
    case Handover.Config.new(declared) do
      {:ok, _config} -> nil
      {:refused, why} -> why
    end
  end

  # The first problem of the node's build, or nil (F-891).
  defp bad_node_build(nil, _projects), do: nil

  defp bad_node_build(declared, projects) do
    case Build.config(declared) do
      {:ok, %{project: name}} when is_map_key(projects, name) -> nil
      {:ok, %{project: name}} -> {:unknown_project, name}
      {:refused, why} -> why
    end
  end

  # The longest home a tree's sockets fit in: a tree that runs agents runs `Services` too.
  # F-711: a first sync longer than the wrapper's ask allows would be cut there, not refused.
  defp sync_bound?(%{usual: usual, first: first} = bound) when map_size(bound) == 2,
    do:
      is_integer(usual) and usual > 0 and is_integer(first) and first >= usual and
        first <= Runs.first_sync_timeout()

  defp sync_bound?(_bound), do: false

  defp max_home(true), do: min(@max_home, @socket - @services_around)
  defp max_home(false), do: @max_home

  @doc """
  The hooks the config's `tool_hooks` take, the ones the accounts' settings name beside the
  framework's `PreToolUse`.

      iex> {:ok, c} = CodingAgentFramework.Config.new(home: "/srv/caf", instance: "a",
      ...>   programs: %{}, accounts: [], ports: %{intake: 1, mcp: 2}, claude: "/bin/claude",
      ...>   env: %{path: "/bin"}, user: "me")
      iex> CodingAgentFramework.Config.hooks(c)
      []
  """
  @spec hooks(t) :: [:pre_tool_use | :post_tool_use | :stop | :session_start]
  def hooks(%__MODULE__{tool_hooks: nil}), do: []
  def hooks(%__MODULE__{tool_hooks: {module, _opts}}), do: ToolHooks.implemented(module)

  @doc """
  The parts a tree with `agents: false` starts, by their keys, in the tree's order: what a
  lease needs, and nothing that runs or reads an agent.

      iex> CodingAgentFramework.Config.agentless()
      [:reaper, :names, :cues, :acts, :tracker, :scheduler, :hosts, :copies, :jobs]
  """
  @spec agentless() :: [atom]
  def agentless, do: @agentless

  @doc """
  The parts a node starts (`role: :node`, F-891), by their keys, in the tree's order: what its
  host's logins and its delegates need, the hooks with their listener and drain, its end of the
  link to the instance, what asks it for rules, calls and leases, what carries out its orders, what tells it of the
  agents' permission requests, what ends a run that an `unknown` end left, what removes the token of a run
  that is over, what tells the instance of the logins, the reader of failed logins, and the reader of
  how a call ended that took a one-time allow.

      iex> CodingAgentFramework.Config.node_parts()
      [:reaper, :names, :cues, :acts, :stream, :logins, :intake, :intake_http, :intake_drain,
       :registry, :transcripts, :sessions, :link, :reads, :calls, :node_runs, :mcp, :mcp_http, :orders,
       :node_prompts, :node_ends, :ends, :login_facts, :login_events, :once_ends, :listener]
  """
  @spec node_parts() :: [atom]
  def node_parts, do: @node_parts

  # What a node reads of a project is its setup, and the server of its agents' test databases.
  defp node_projects(c) do
    Enum.reduce_while(c.projects, {:ok, c}, fn {name, data}, {:ok, c} ->
      with {:ok, setup} <- Worktree.setup(data),
           nil <- bad_test_dbs(%{name => data}) do
        kept = Map.merge(setup, Map.take(data, [:test_dbs]))
        {:cont, {:ok, put_in(c.projects[name], kept)}}
      else
        {:refused, why} -> {:halt, {:refused, {:bad, :projects, {name, why}}}}
        bad -> {:halt, {:refused, {:bad, :test_dbs, bad}}}
      end
    end)
  end

  # Each other host is reached over ssh under its own name, with an absolute directory.
  defp bad_hosts(hosts, _workstation) when not is_map(hosts), do: :not_a_map

  defp bad_hosts(hosts, workstation) do
    Enum.find_value(hosts, fn
      {^workstation, _} ->
        {:workstation, workstation}

      {name, %{host: %Host{name: name, reach: {:ssh, _, _}}, dir: "/" <> _} = decl}
      when not is_map_key(decl, :pool) or is_boolean(decl.pool) ->
        bad_has(name, decl) || bad_runs(name, decl) || bad_awake(name, decl) ||
          bad_node(name, decl) ||
          bad_copies(name, decl) ||
          outside_caf_home(name, Hosts.declare(decl))

      {name, _} ->
        {:not_a_host, name}
    end)
  end

  # F-380's new-5: the module gives caf its home alone, so such a `dir` would fail at the first
  # placement; it is refused at the start instead.
  defp outside_caf_home(name, %{pool: true, host: host, dir: dir}) do
    if Host.caf?(host) and not Host.in_caf_home?(dir), do: {name, {:dir_outside_caf_home, dir}}
  end

  defp outside_caf_home(_name, _decl), do: nil

  # F-663: an `awake` out of type would read as false, and the host would sleep under its work.
  defp bad_awake(name, decl) do
    if Map.get(decl, :awake, false) not in [true, false], do: {name, :awake}
  end

  # F-891: a node runs as the pool module's own user, on the programs that module publishes.
  defp bad_node(_name, decl) when not is_map_key(decl, :node), do: nil

  defp bad_node(name, decl) do
    module? = Map.get(decl, :pool) == true and Host.caf?(decl.host)

    case decl.node do
      %{home: "/" <> _ = home} = node
      when module? and (map_size(node) == 1 or (map_size(node) == 2 and is_map_key(node, :cap))) ->
        # The node's own config refuses a longer one. Its sockets fit under it, the link's too.
        most = max_home(true)
        cap = Map.get(node, :cap, 1)

        cond do
          byte_size(home) > most -> {name, {:node, {:longer_than, most}}}
          not (is_integer(cap) and cap > 0) -> {name, {:node, :cap}}
          true -> nil
        end

      _ ->
        {name, :node}
    end
  end

  # F-891: only a node reads whose login is lent to it.
  defp lent?([], _fields, _node?), do: true
  defp lent?(lent, fields, node?), do: node? and names?(lent, fields.accounts)

  defp names?(some, all), do: is_list(some) and is_list(all) and some -- all == []

  # F-891: a login is lent to a host with a node, whose home is where the copy goes.
  defp bad_lend(fields) do
    accounts = Map.get(fields, :accounts, [])

    Enum.find_value(Map.get(fields, :hosts, %{}), fn
      {name, %{lend: [_ | _] = lent, node: _}} ->
        if not names?(lent, accounts), do: name

      {name, decl} ->
        if is_map_key(decl, :lend), do: name
    end)
  end

  # F-667: a host's copy bounds, as `Hosts.copies/1` checks them.
  defp bad_copies(name, decl) do
    with {:refused, key} <- Hosts.copies(decl), do: {name, key}, else: (_ -> nil)
  end

  # F-613: only the pool's grant reads a host's labels, so a host outside the pool names none.
  defp bad_has(_name, decl) when not is_map_key(decl, :has), do: nil

  defp bad_has(name, decl) do
    if Map.get(decl, :pool) != true or not Place.labels?(decl.has), do: {name, :has}
  end

  # F-820: only the pool's grant reads a host's most runs, so a host outside the pool names none.
  defp bad_runs(_name, decl) when not is_map_key(decl, :runs), do: nil

  defp bad_runs(name, decl) do
    if Map.get(decl, :pool) != true or not (is_integer(decl.runs) and decl.runs > 0),
      do: {name, :runs}
  end

  # The beat's bounds are checked whenever they are given, and needed once a host is a pool
  # host (F-368); `Hosts.pool/1` says what each is.
  defp bad_pool(fields) do
    pool = Map.get(fields, :pool)

    if pool != nil or Hosts.pool_hosts(Map.get(fields, :hosts, %{})) != [] do
      with {:refused, {:pool, key}} <- Hosts.pool(pool), do: key, else: (_ -> nil)
    end
  end

  # F-619: the workstation's labels, and a pool beside it: alone it is only its local runs.
  defp bad_workstation_pool(fields) do
    case Map.get(fields, :workstation_pool) do
      nil ->
        nil

      %{} = ws ->
        cond do
          Map.keys(ws) -- [:has, :quiet, :other_hosts] != [] -> :shape
          not Place.labels?(Map.get(ws, :has, [])) -> :has
          not is_boolean(Map.get(ws, :other_hosts, false)) -> :other_hosts
          ws[:other_hosts] == true and match?(%{env: %{path: ""}}, fields) -> :no_path
          Hosts.pool_hosts(Map.get(fields, :hosts, %{})) == [] -> :no_pool_host
          true -> nil
        end

      _ ->
        :shape
    end
  end

  # F-621: only the pool's grant reads a quiet window, so only a member declares one, and its
  # zone must resolve in the database the tree passes the `Scheduler`.
  defp bad_quiet(fields) do
    hosts =
      for {name, %{quiet: windows} = decl} <- Enum.sort(Map.get(fields, :hosts, %{})),
          do: {name, windows, Map.get(decl, :pool) == true}

    ws =
      case Map.get(fields, :workstation_pool) do
        %{quiet: windows} -> [{Map.get(fields, :workstation, "ws"), windows, true}]
        _ -> []
      end

    Enum.find_value(hosts ++ ws, fn
      {name, _windows, false} ->
        {name, :not_member}

      {name, windows, true} ->
        case Quiet.check(windows, @time_zone_database) do
          :ok -> nil
          {:bad, why} -> {name, why}
        end
    end)
  end

  @doc """
  The zone database the tree resolves a quiet window's zone by (F-621): `Tz.TimeZoneDatabase`,
  passed to the `Scheduler` per instance, never set as `Calendar`'s global one.

      iex> CodingAgentFramework.Config.time_zone_database()
      Tz.TimeZoneDatabase
  """
  @spec time_zone_database() :: module
  def time_zone_database, do: @time_zone_database

  defp heavy_host(fields) do
    known = [Map.get(fields, :workstation, "ws") | Map.keys(Map.get(fields, :hosts, %{}))]
    {:ok, heavy} = Runs.heavy(Map.get(fields, :heavy, []))
    Enum.find_value(heavy, fn %{hosts: hosts} -> Enum.find(hosts || [], &(&1 not in known)) end)
  end

  # `{name, i}` for the first host-ordered entry that names a pool host.
  defp heavy_pool_host(fields) do
    pool = Hosts.pool_hosts(Map.get(fields, :hosts, %{}))
    {:ok, heavy} = Runs.heavy(Map.get(fields, :heavy, []))

    heavy
    |> Enum.with_index()
    |> Enum.find_value(fn {%{hosts: hosts}, i} ->
      with name when name != nil <- Enum.find(hosts || [], &(&1 in pool)), do: {name, i}
    end)
  end

  # The first `{name, host}` resource whose host is a pool host.
  # The declared capacities, or the default's; none when out of shape (refused elsewhere).
  defp resources(fields) do
    case Map.get(fields, :resources, @resources) do
      %{} = resources -> resources
      _not_a_map -> %{}
    end
  end

  # What each class asks for, `{class, units}`: an agent's start by `lease`, a job by `job_lease`.
  defp leases(fields) do
    agent = Map.get(fields, :lease, @lease)
    jobs = Map.get(fields, :job_lease, @job_lease)
    [main: agent, delegate: agent] ++ if(is_map(jobs), do: Enum.to_list(jobs), else: [])
  end

  defp pool_host_resource(fields) do
    pool = Hosts.pool_hosts(Map.get(fields, :hosts, %{}))

    case Map.get(fields, :resources, %{}) do
      %{} = resources ->
        resources
        |> Map.keys()
        |> Enum.sort()
        |> Enum.find(fn
          {_name, host} -> host in pool
          _name -> false
        end)

      _not_a_map ->
        nil
    end
  end

  defp no_pool_host(fields) do
    {:ok, heavy} = Runs.heavy(Map.get(fields, :heavy, []))

    if Hosts.pool_hosts(Map.get(fields, :hosts, %{})) == [] do
      Enum.find_index(heavy, & &1.pool)
    end
  end

  # F-613: a label no pool host declares would leave each run that needs it waiting for its
  # deadline, so the config is refused at start: `{label, i}` for the first such need.
  defp unmet(fields) do
    {:ok, heavy} = Runs.heavy(Map.get(fields, :heavy, []))

    declared =
      fields |> Map.get(:hosts, %{}) |> Hosts.pool_has() |> Map.values() |> List.flatten()

    # F-619: the workstation's labels count once it is a member.
    declared = declared ++ (get_in(fields, [:workstation_pool, :has]) || [])

    heavy
    |> Enum.with_index()
    |> Enum.find_value(fn {entry, i} ->
      with label when label != nil <- Enum.find(entry.needs.has, &(&1 not in declared)),
           do: {label, i}
    end)
  end

  # F-618: a pool entry whose static needs no one pool host meets together would leave each run
  # waiting for its deadline though every label is declared somewhere, so the config is refused
  # at start: `{needs, i}` for the first such entry, `needs` its `host` and `has`. The test is
  # `Place.declared?/2`, the one the grant reads. The OS, cores and memory come from beats, so
  # the grant alone judges them.
  defp no_fit(fields) do
    {:ok, heavy} = Runs.heavy(Map.get(fields, :heavy, []))
    pool = fields |> Map.get(:hosts, %{}) |> Hosts.pool_has()

    # F-619: the workstation, once a member, is judged by its labels as a pool host is.
    pool =
      case Map.get(fields, :workstation_pool) do
        %{} = ws -> Map.put(pool, Map.get(fields, :workstation, "ws"), Map.get(ws, :has, []))
        nil -> pool
      end

    heavy
    |> Enum.with_index()
    |> Enum.find_value(fn {entry, i} ->
      needs = Map.take(entry.needs, [:host, :has])

      if entry.pool and not Enum.any?(pool, &meets?(needs, &1)), do: {needs, i}
    end)
  end

  defp meets?(needs, {name, has}), do: Place.declared?(needs, %{name: name, has: has})

  # A node has the hooks' port alone: the tools' endpoint is the instance's.
  defp ports?(%{intake: i, mcp: m}), do: is_integer(i) and is_integer(m)
  defp ports?(_ports), do: false

  # Hosts out of shape are refused by their own check.
  defp noded?(%{} = hosts), do: Enum.any?(hosts, &match?({_, %{node: _}}, &1))
  defp noded?(_hosts), do: false

  defp commit?(fields, node?) do
    case Map.get(fields, :commit) do
      nil -> not node? and not noded?(Map.get(fields, :hosts))
      commit -> is_binary(commit) and commit != ""
    end
  end

  # A name with no control character; on macOS a tree that runs agents must have it (see `user`
  # above).
  defp user?(fields, agents?) do
    case Map.get(fields, :user) do
      nil -> not agents? or :os.type() != {:unix, :darwin}
      name -> is_binary(name) and name != "" and not (name =~ ~r/[[:cntrl:]]/)
    end
  end

  # Another user than the tree's own: tmux refuses `server-access` for its owner.
  defp operator_user?(fields) do
    case Map.get(fields, :operator_user) do
      nil -> true
      name -> is_binary(name) and name =~ ~r/\A[a-z_][a-z0-9_.-]*\z/ and name != fields[:user]
    end
  end

  defp instance?(name),
    do: is_binary(name) and byte_size(name) in 1..100 and not (name =~ ~r/[[:cntrl:]]/)

  # A map of roles to the modes the pinned Claude Code takes (F-227).
  defp permission_modes?(modes) when is_map(modes) do
    Enum.all?(modes, fn {role, mode} ->
      role in [:main, :interactive, :headless] and mode in ClaudeCLI.permission_modes()
    end)
  end

  defp permission_modes?(_), do: false

  @doc """
  The shared Claude Code settings a config that names no `claude_settings` gives every session
  (F-433): `autoCompactWindow` 300 000, `workflowKeywordTriggerEnabled` false,
  `feedbackSurveyRate` 0, `awaySummaryEnabled` false and `cleanupPeriodDays` 3650 (F-1053).
  `autoContinueAtUsageLimit` true is not among them: `Accounts` writes it itself, whatever the config says ("Usage limits").

      iex> CodingAgentFramework.Config.claude_settings()["autoCompactWindow"]
      300000
  """
  @spec claude_settings() :: %{String.t() => term}
  def claude_settings, do: @claude_settings

  @doc """
  The whole shared settings for `own`, checked as a config's `claude_settings` are and with the
  same defaults under them, or the config's refusal.

      iex> CodingAgentFramework.Config.shared_settings(%{"hooks" => %{}})
      {:refused, {:bad, :claude_settings, {:reserved, "hooks"}}}
  """
  @spec shared_settings(term) :: {:ok, map} | {:refused, term}
  def shared_settings(own) do
    case bad_claude_settings(own) do
      nil -> {:ok, with_defaults(own)}
      bad -> {:refused, {:bad, :claude_settings, bad}}
    end
  end

  # The defaults with the config's keys over them; a key set to nil is dropped.
  defp with_defaults(own) do
    @claude_settings
    |> Map.merge(own)
    |> Map.reject(fn {_key, value} -> value == nil end)
  end

  # Why `claude_settings` is out of shape, or nil. The keys the framework writes are refused as
  # an agent's own options refuse them, by the one list in `ClaudeCLI.Options`.
  defp bad_claude_settings(settings) when is_map(settings) do
    whole = with_defaults(settings)
    # The config's shared settings alone may say how long chats are kept (F-1055).
    bad_settings(settings, Map.delete(whole, KeepChats.key()), whole)
  end

  defp bad_claude_settings(_settings), do: :not_a_map

  # Checks the config's own keys and every key of `settings`, the settings as given (a key set
  # to nil included, so a reserved key is refused whatever its value), and the values `kept`.
  defp bad_settings(own, settings, kept) do
    with nil <- Enum.find_value(Map.keys(own), &if(not is_binary(&1), do: {:bad_key, &1})),
         {:ok, _} <- ClaudeCLI.Options.check(%{settings: settings}),
         nil <- permissions_key(settings),
         nil <- bad_days(Map.fetch(kept, KeepChats.key())) do
      case Map.fetch(kept, "autoCompactWindow") do
        {:ok, n} when not is_integer(n) or n < @least_window -> {:autoCompactWindow, n}
        _ -> nil
      end
    else
      {:refused, {:bad_option, _key, why}} -> why
      bad -> bad
    end
  end

  # Claude Code refuses 0, and a value it does not take leaves its own 30 days.
  defp bad_days({:ok, days}), do: if(not KeepChats.days?(days), do: {:cleanupPeriodDays, days})
  defp bad_days(:error), do: nil

  # Why `claude_settings_by_kind` is out of shape, or nil: a kind other than `:main` or
  # `:delegate`, or a kind's settings refused as `claude_settings` are, named with the kind.
  defp bad_by_kind(kinds) when is_map(kinds) do
    Enum.find_value(kinds, fn
      {kind, settings} when kind in [:main, :delegate] ->
        with why when why != nil <- bad_kind_settings(settings), do: {kind, why}

      {kind, _settings} ->
        {:kind, kind}
    end)
  end

  defp bad_by_kind(_kinds), do: :not_a_map

  # `ClaudeCLI.Options` reads only the string rule keys, so an atom key would pass it unread.
  defp permissions_key(%{"permissions" => %{} = permissions}) do
    Enum.find_value(
      Map.keys(permissions),
      &if(not is_binary(&1), do: {:bad_key, {"permissions", &1}})
    )
  end

  defp permissions_key(_settings), do: nil

  # A kind's own keys only: the shared defaults are checked once, under `claude_settings`. A
  # key set to nil drops the shared one from the kind's file, so its value is checked as
  # absent. A nil `permissions` would drop every shared deny rule for the kind, so it is refused.
  defp bad_kind_settings(%{"permissions" => nil}), do: :nil_permissions

  defp bad_kind_settings(settings) when is_map(settings),
    do:
      bad_settings(settings, settings, Map.reject(settings, fn {_key, value} -> value == nil end))

  defp bad_kind_settings(_settings), do: :not_a_map

  defp operator?(fields) do
    op = Map.get(fields, :operator, "operator")
    is_binary(op) and op not in ["", "framework" | Map.keys(Map.get(fields, :mains, %{}))]
  end

  @doc """
  The room the home leaves for an agent's name, in bytes, so its socket,
  `<home>/d/<agent>.sock`, fits macOS's 103 (F-172). The tree hands it to the parts that start
  agents, `Delegates` and `Mains` (`name_room:`), which refuse a longer name before any row. A
  service's socket is named by a key of fixed length, not its name (F-205).

      iex> {:ok, c} = CodingAgentFramework.Config.new(home: "/" <> String.duplicate("h", 41),
      ...>   instance: "a", programs: %{}, accounts: [], ports: %{intake: 1, mcp: 2},
      ...>   claude: "/bin/claude", env: %{path: "/bin"}, user: "me")
      iex> CodingAgentFramework.Config.name_room(c)
      %{agent: 53}
  """
  @spec name_room(t) :: %{agent: non_neg_integer}
  def name_room(%__MODULE__{home: home}),
    do: %{agent: max(@socket - byte_size(home) - @agent_around, 0)}

  @doc "A path under the home."
  @spec path(t, String.t()) :: String.t()
  def path(%__MODULE__{home: home}, rest), do: Path.join(home, rest)
end
