defmodule CodingAgentFramework.Example.ConfigFile do
  @moduledoc """
  The file the example app starts from (`bin/caf-example <config>`): one JSON object, read and
  checked whole before anything starts, into a `CodingAgentFramework.Config`. A key it
  does not know is refused, so a misspelled key never falls back to a default.

      {
        "home": "/Users/me/caf-e2e",
        "instance": "e2e",
        "accounts": ["one", "two"],
        "ports": {"intake": 4790, "mcp": 4791},
        "projects": {
          "demo": {
            "origin": "/Users/me/caf-e2e-origin/demo.git",
            "trunk": "main",
            "mains": ["demo-main"],
            "branches": "^unit/",
            "cap": 2
          }
        },
        "scheduler": {"resources": {"seat": 4, "slot": 2}},
        "launch": {"user": "me"},
        "git": {"name": "Demo Bot", "email": "1234+me@users.noreply.github.com"}
      }

  - `home` (required): the framework home, an absolute path. Each account's Claude config
    directory is `<home>/accounts/<account>/claude`; `bin/caf-login` logs one in.
  - `accounts` (required): the accounts' names, at least one, each `[a-z0-9][a-z0-9_-]*`.
  - `ports` (required): `intake` and `mcp`, two different ports on 127.0.0.1.
  - `projects`: name to project. A project names its `origin` (the repository its checkout is
    cloned from, never the person's own clone), its `trunk`, the `branches` a delegate's branch
    must match (a regular expression) and `cap` (how many of one parent's delegates at once),
    and optionally `dir` (its checkout's directory under `<home>/checkouts/`, by default the
    repository's name, F-156), `mains` (the main session names it declares), `setup` (argvs, each program
    an absolute path; none by default), `setup_timeout` (ms, 600 000 by default), `env` (the
    environment git and the setup run in, built from nothing, beside the home's tool state; by
    default `HOME` from the environment and `PATH` devenv's programs' directories, then
    `/usr/bin:/bin`) and `git`, an override of the home's `git` author: any of `name`, `email`
    and `signing_key`.
  - `git`: the author every agent commits as (F-155), `name` and `email`, distinct from the
    person, who pushes with their own GitHub login (`bin/caf-login --gh`); and `signing_key`,
    the file name of the key in `<home>/git/` its commits are signed with (`signing_key` by
    default, which `bin/caf-login --git` makes). GitHub shows a commit Verified when that key
    is a signing key of the account and `email` one of its verified emails. Without it, git
    refuses an agent's commit.
  - `scheduler`: `resources` (name to capacity, `seat` 4 and `slot` 2 by default), `lease` (a
    delegate's start, `{"seat": 1}`), `job_lease` (by class `heavy`, `delegate`, `landing`, a
    slot each), and `heavy`, the heavy commands an agent's `Bash` runs under a lease (F-171):
    each `{"match": <regular expression>, "class": "heavy" | "delegate" | "landing"}`, none by
    default. The old class `builder`, as a `job_lease` key or an entry's `class`, is refused
    `{<its path>, {:renamed, :builder, :delegate}}`. The expression is anchored at the command's start (F-348, F-349): it begins with
    `^` or `\\A` and every branch matches only there, so a heredoc or a `grep` that holds its
    words is not taken, and `"^(cd \\\\S+ && )?mix test"` also takes the suite run from another
    directory. An entry `Config.new/1` refuses is `{:bad, :heavy, {reason, i}}`, `i` the index
    in `heavy`: `:regex` for an expression that does not compile, `:unanchored` for one without
    the leading anchor, `:host`, `:forwards` or `:needs` for those keys out of shape, `:name`
    for a `name` that is not a non-empty string. An entry may carry `needs`, what its run needs
    of a pool host (F-369), `{"os": "linux" | "darwin", "host": <name>, "whole": <boolean>,
    "cores": <n>, "mem_per_core": <bytes>, "has": [<label>]}`, each optional. A whole one may
    add `"share": {"cores": <n>, "mem_per_core": <bytes>}` (F-1030, else `:share`). And `name`, the
    key its runs'
    history goes by (its expression by default). A
    landing's lock `land:<project>` is the app's, so no resource may take that name.
    An entry may name `host`, the host its match runs on (the workstation or one of `hosts`), or
    a list of them in order of preference, and `forwards`, the sockets of the workstation its
    job on that host reaches (F-337, `CodingAgentFramework.Runs`): each `{"unix": <path>,
    "env": {...}}` or `{"tcp": {"host": <host>, "port": <port>}, "env": {...}}`, `env` naming
    each variable the job gets. A value `"dir"`, `"path"`, `"host"` or `"port"` is the remote
    socket's directory, path, host or port; any other string is the value itself. Here the
    suite runs on `mac` and reaches the workstation's PostgreSQL, which listens only on a Unix
    socket, as `PGHOST` and `PGPORT`:

        "hosts": {"mac": {"ssh": "me@mac.local", "dir": "/Users/me/caf"}},
        "scheduler": {
          "heavy": [
            {"match": "^mix test", "class": "heavy", "host": "mac",
             "forwards": [{"unix": "/run/user/1000/db/.s.PGSQL.5432",
                           "env": {"PGHOST": "dir", "PGPORT": "5432"}}]}
          ]
        }

    An entry may instead say `"pool": true` (F-388): its runs go to whichever pool host the
    `Scheduler` grants, so it names no `host`. A pool entry may name `db`, the database its run
    is cloned from (F-372): `template`, the paths, relative to the checkout, whose contents key
    the template, and `migrate`, the argv that builds it, its program an absolute path. Both
    empty lists ask for an empty database of the run's own, with no migrations (F-411).
    `"when": "host_has_server"` makes it only on a granted host with a server (F-713). A
    `pool` that is not a boolean is `{key, :not_a_boolean}`, and a `db` key that is not a list
    of strings `{key, :not_a_list}`; `Runs.heavy/1` refuses `pool` with `host` as
    `:pool_and_host`, and a `db` without `pool`, with an absolute path or a relative program,
    or with one list empty and not the other, as `:db`; `Config.new/1` refuses a pool entry when no host is a pool host as
    `:no_pool_host` (F-398):

        {"match": "^mix test", "class": "heavy", "pool": true,
         "db": {"template": ["priv/repo/migrations"],
                "migrate": ["/run/current-system/sw/bin/mix", "ecto.migrate"]}}

  - `workstation`: this machine's host name (`ws`), and `hosts`, the other hosts, which take
    jobs (F-337): name to `ssh`, the destination ssh reaches it by with the home's ssh config,
    `dir`, the framework's absolute directory there, and optionally `locale`, the UTF-8 locale
    its commands run in when it lacks `C.UTF-8`, and `slots`, the capacity of its `{"slot",
    name}` resource (1). A pool host has no slot, since its room is the pool's, and a `slots`
    key on one is refused `{"hosts.<name>.slots", :pool_host}` (F-624). A host may not take the
    workstation's name, but for the workstation's own entry, `{"pool": true}` with optionally `has`, and nothing else: the workstation is
    then a pool member too (F-619, `Config`'s `workstation_pool`). A host with `"pool":
    true` is a pool host (F-368), which a pool entry's run is granted (F-370), reached as `caf`
    with caf's `PATH` unless its `ssh` names a user (`Hosts.declare/1`, F-380), and `postgres`
    names the file that says where its PostgreSQL server is, an absolute path
    (`/etc/caf-host/postgres` on a pool host by default, F-387). A pool host may name `has`,
    the labels it offers a run, `["browser", "postgres"]` (F-613), which a pool entry's
    `needs.has` is matched against; `Config.new/1` refuses labels out of shape as `{:bad,
    :hosts, {name, :has}}` and a needed label no pool host names as `{:bad, :heavy, {:unmet,
    label, i}}`, and labels, or a named host, that no one pool host meets together as
    `{:bad, :heavy, {:no_fit, %{host:, has:}, i}}` (F-618). Any host may say `"awake": true`
    (F-663): a macOS host kept awake by its `caffeinate` while caf's work runs there
    (`Hosts`). A `pool` or `awake` that is not a boolean is `{key, :not_a_boolean}`, and a `postgres`
    that is not absolute `{key, :not_absolute}`.
  - `pool`: the pool hosts' beat (F-368), `Hosts.pool/1`'s keys: `revision`, the flake
    revision every pool host should run, or a list of those it may run while hosts are rebuilt
    one after the other (required once a host is a pool host), and the bounds
    `interval`, `timeout`, `expiry` and `lost` (ms), `cpu` and `memory` (percent) and `level`
    (2 or 4), each with a default. Here `pi` takes the pool's runs:

        "hosts": {"pi": {"ssh": "pi", "dir": "/var/lib/caf/caf", "pool": true,
                         "postgres": "/etc/caf-host/postgres"}},
        "pool": {"revision": "0a1b2c3d", "interval": 15000}

    A key out of type is `{"pool.<key>", why}`: `:not_a_string` for `revision`
    (a list that is empty or holds one that is no string, too),
    `:not_positive` for a bound in ms, `:not_a_number` for `cpu` or `memory`, `:not_an_integer`
    for `level`. `Config.new/1` checks the rest and refuses `{:bad, :pool, key}`: no
    `revision` with a pool host, a `level` other than 2 or 4, a negative `cpu` or `memory`, an
    `expiry` not past `interval` and `timeout` together.
  - `launch`: what every agent's launch shares: `claude` (by default devenv's, `CAF_CLAUDE`),
    `model` (a main session's, `opus`), and its environment, `home` (`HOME`), `path` (devenv's
    programs' directories, then `/usr/bin:/bin:/usr/sbin:/sbin`, so a session's tools are
    devenv's and Claude Code still finds macOS's `security` for its Keychain),
    `term` (`xterm-256color`) and `lang` (`en_US.UTF-8`). `user`, the OS user's name, has no
    default and is required (`{"launch.user", :missing}`): the tree runs only as this user
    (`CodingAgentFramework.Home.Owner`), and the file names it rather than the environment's
    `USER`. Every launch passes it as `USER`, which on macOS names the Keychain item holding a
    login, the one `bin/caf-login` makes.
  - `operator_user`: the operator's own OS user, which the tree's tmux server admits (`Config`'s
    `operator_user`). None by default.
  - `instance` (`example`), `operator` (`operator`) and `interval` (ms, 2 000).

  Every other program is devenv's, from its `CAF_<NAME>` variable in `env`, the environment the
  caller hands in (`System.get_env/0`).

  Every refusal names the key: `{:refused, {key, why}}`, `key` a dotted path such as
  `"projects.demo.cap"`; or `{:refused, {:file, reason}}`, `{:refused, {:json, detail}}`, and
  `{:refused, {:programs, {:unset, variables}}}`.

      iex> alias CodingAgentFramework.Example.ConfigFile
      iex> env = %{"HOME" => "/home/me", "CAF_CLAUDE" => "/bin/claude"}
      iex> ConfigFile.parse(~s({"home": "caf"}), env)
      {:refused, {"home", :not_absolute}}
      iex> ConfigFile.parse(~s({"home": "/caf", "accounts": ["one"], "port": {}}), env)
      {:refused, {"port", :unknown_key}}
      iex> ConfigFile.parse(~s({"home": "/caf", "accounts": [], "ports": {}}), env)
      {:refused, {"accounts", :empty}}
      iex> ConfigFile.parse(~s({"home": "/caf", "accounts": ["one"], "ports": {"intake": 1, "mcp": 1}}), env)
      {:refused, {"ports", :same}}
      iex> ConfigFile.parse(~s({"home": "/caf", "accounts": ["one"], "ports": {"intake": 1, "mcp": 2}}), env)
      {:refused, {"launch.user", :missing}}
      iex> ConfigFile.parse(~s({"home": "/caf", "accounts": ["one"], "ports": {"intake": 1, "mcp": 2},
      ...>   "launch": {"user": "me"}, "hosts": {"ws": {"ssh": "ws", "dir": "/caf"}}}), env)
      {:refused, {"hosts.ws", :workstation}}
      iex> ConfigFile.parse("{", env)
      {:refused, {:json, {:unexpected_end, 1}}}
  """

  alias CodingAgentFramework.Config
  alias CodingAgentFramework.{Host, Programs, ToolHome}

  @top ~w(home instance accounts ports projects scheduler launch operator interval git
           workstation hosts pool operator_user)
  @project ~w(origin trunk mains branches cap setup setup_timeout env git dir)
  @git ~w(name email signing_key)
  @launch ~w(claude model home path term lang user)
  @scheduler ~w(resources lease job_lease heavy)
  @host ~w(ssh dir locale slots pool postgres has awake)
  # The pool hosts' beat (F-368), `Hosts.pool/1`'s keys: each key's atom.
  @pool Map.new(
          ~w(revision interval timeout expiry cpu memory level lost)a,
          &{Atom.to_string(&1), &1}
        )
  @heavy ~w(match class host forwards needs name pool db timeout)
  # A pool entry's database (F-372, F-388).
  @db ~w(template migrate when)
  # A run's needs (F-369): each key's atom.
  @needs Map.new(~w(os host whole cores mem_per_core has share)a, &{Atom.to_string(&1), &1})
  @forward ~w(unix tcp env)
  # A forward's `env` value: one of these words is its atom, any other string is itself.
  @words %{"dir" => :dir, "path" => :path, "host" => :host, "port" => :port}
  @locale ~r/\A[A-Za-z0-9_.@-]+\z/
  @classes %{
    "heavy" => :heavy,
    "delegate" => :delegate,
    "landing" => :landing,
    "light" => :light
  }
  @short ~r/\A[a-z0-9][a-z0-9_-]{0,31}\z/
  @agent ~r/\A[A-Za-z0-9][A-Za-z0-9_.-]{0,63}\z/

  @type refusal :: {:refused, term}

  @doc "Reads the file at `path`, then `parse/2`."
  @spec read(String.t(), %{String.t() => String.t()}) :: {:ok, Config.t()} | refusal
  def read(path, env) do
    case File.read(path) do
      {:ok, text} -> parse(text, env)
      {:error, reason} -> {:refused, {:file, {path, reason}}}
    end
  end

  @doc "Checks the JSON text `text` and answers the config it names, or the first refusal."
  @spec parse(String.t(), %{String.t() => String.t()}) :: {:ok, Config.t()} | refusal
  def parse(text, env) do
    case JSON.decode(text) do
      {:ok, %{} = data} -> from_map(data, env)
      {:ok, _} -> {:refused, {:json, :not_an_object}}
      {:error, detail} -> {:refused, {:json, detail}}
    end
  end

  defp from_map(data, env) do
    with :ok <- known(data, @top, ""),
         {:ok, home} <- absolute(data, "home", nil),
         {:ok, accounts} <- accounts(data["accounts"]),
         {:ok, ports} <- ports(data["ports"]),
         {:ok, launch} <- launch(Map.get(data, "launch", %{}), env),
         {:ok, workstation} <- name(data, "workstation", "ws", @agent),
         {:ok, ws_pool, others} <- workstation_pool(Map.get(data, "hosts", %{}), workstation),
         {:ok, hosts} <- hosts(others, workstation),
         known = [workstation | Map.keys(hosts)],
         {:ok, scheduler} <- scheduler(Map.get(data, "scheduler", %{}), known),
         {:ok, pool} <- pool_beat(Map.get(data, "pool")),
         {:ok, instance} <- name(data, "instance", "example", @short),
         {:ok, operator} <- name(data, "operator", "operator", @agent),
         {:ok, operator_user} <- operator_user(data["operator_user"]),
         {:ok, interval} <- positive(data, "interval", 2_000),
         {:ok, projects} <- projects(Map.get(data, "projects", %{}), env, home),
         {:ok, mains} <- mains(projects, operator),
         :ok <- reserved(scheduler.resources),
         {:ok, author} <- git(Map.get(data, "git"), home, "git", true),
         {:ok, programs} <- programs(env) do
      git = %{author: author, projects: for({n, %{git: g}} <- projects, g, into: %{}, do: {n, g})}
      projects = Map.new(projects, fn {n, p} -> {n, Map.drop(p, [:mains, :git])} end)

      Config.new(
        home: home,
        instance: instance,
        programs: programs,
        accounts: accounts,
        ports: ports,
        claude: launch.claude,
        env: Map.put(Map.take(launch, [:home, :path, :term, :lang]), :ca, ca_bundle(env)),
        user: launch.user,
        main_model: launch.model,
        projects: projects,
        mains: mains,
        git: git,
        operator: operator,
        operator_user: operator_user,
        interval: interval,
        workstation: workstation,
        workstation_pool: ws_pool,
        hosts: Map.new(hosts, fn {n, h} -> {n, host(n, h, home, programs)} end),
        resources: Map.merge(scheduler.resources, slots(hosts)),
        lease: scheduler.lease,
        job_lease: scheduler.job_lease,
        heavy: scheduler.heavy,
        pool: pool
      )
    end
  end

  defp known(map, keys, at) when is_map(map) do
    case Enum.sort(Map.keys(map) -- keys) do
      [] -> :ok
      [key | _] -> {:refused, {at <> key, :unknown_key}}
    end
  end

  defp known(_, _, at), do: {:refused, {String.trim_trailing(at, "."), :not_an_object}}

  defp accounts(nil), do: {:refused, {"accounts", :missing}}
  defp accounts([]), do: {:refused, {"accounts", :empty}}

  defp accounts(names) when is_list(names) do
    cond do
      (bad = Enum.find(names, &(not (is_binary(&1) and &1 =~ @short)))) != nil ->
        {:refused, {"accounts", {:not_a_name, bad}}}

      Enum.uniq(names) != names ->
        {:refused, {"accounts", {:twice, names -- Enum.uniq(names)}}}

      true ->
        {:ok, names}
    end
  end

  defp accounts(_), do: {:refused, {"accounts", :not_a_list}}

  defp ports(nil), do: {:refused, {"ports", :missing}}

  defp ports(ports) do
    with :ok <- known(ports, ~w(intake mcp), "ports."),
         {:ok, intake} <- port(ports, "intake"),
         {:ok, mcp} <- port(ports, "mcp") do
      if intake == mcp,
        do: {:refused, {"ports", :same}},
        else: {:ok, %{intake: intake, mcp: mcp}}
    end
  end

  defp port(ports, key) do
    case ports[key] do
      nil -> {:refused, {"ports." <> key, :missing}}
      p when is_integer(p) and p in 1..65_535 -> {:ok, p}
      _ -> {:refused, {"ports." <> key, :not_a_port}}
    end
  end

  defp launch(launch, env) do
    defaults = %{
      "claude" => env["CAF_CLAUDE"],
      "model" => "opus",
      "home" => env["HOME"],
      "path" => devenv_path(env, ~w(/usr/bin /bin /usr/sbin /sbin)),
      "term" => "xterm-256color",
      "lang" => "en_US.UTF-8"
    }

    with :ok <- known(launch, @launch, "launch."),
         launch = Map.merge(defaults, launch),
         {:ok, claude} <- absolute(launch, "claude", "launch."),
         {:ok, home} <- absolute(launch, "home", "launch.") do
      user = launch["user"]

      case Enum.find(~w(model path term lang), &(not text?(launch[&1]))) do
        nil when is_nil(user) ->
          {:refused, {"launch.user", :missing}}

        nil when not is_binary(user) ->
          {:refused, {"launch.user", :not_a_string}}

        nil ->
          {:ok,
           %{
             claude: claude,
             model: launch["model"],
             home: home,
             path: launch["path"],
             term: launch["term"],
             lang: launch["lang"],
             user: launch["user"]
           }}

        key ->
          {:refused, {"launch." <> key, :not_a_string}}
      end
    end
  end

  defp operator_user(nil), do: {:ok, nil}
  defp operator_user(name) when is_binary(name), do: {:ok, name}
  defp operator_user(_), do: {:refused, {"operator_user", :not_a_string}}

  defp scheduler(s, known) do
    default = %{"seat" => 4, "slot" => 2}
    jobs = %{"heavy" => %{"slot" => 1}, "delegate" => %{"slot" => 1}, "landing" => %{"slot" => 1}}

    with :ok <- known(s, @scheduler, "scheduler."),
         {:ok, resources} <- units(Map.get(s, "resources", default), "scheduler.resources"),
         {:ok, lease} <- units(Map.get(s, "lease", %{"seat" => 1}), "scheduler.lease"),
         :ok <- within(lease, resources, "scheduler.lease"),
         {:ok, job_lease} <- job_lease(Map.get(s, "job_lease", jobs), resources),
         {:ok, heavy} <- heavy(Map.get(s, "heavy", []), known) do
      {:ok, %{resources: resources, lease: lease, job_lease: job_lease, heavy: heavy}}
    end
  end

  # F-619: the workstation's own entry makes it a pool member, and names nothing else: it is
  # reached with no ssh. `Config.new/1` checks its labels.
  defp workstation_pool(hosts, workstation) when is_map(hosts) do
    case Map.pop(hosts, workstation) do
      {nil, others} ->
        {:ok, nil, others}

      {%{"pool" => true} = h, others} ->
        if Map.keys(h) -- ["pool", "has"] == [],
          do: {:ok, %{has: Map.get(h, "has", [])}, others},
          else: {:refused, {"hosts." <> workstation, :workstation}}

      {_, _} ->
        {:refused, {"hosts." <> workstation, :workstation}}
    end
  end

  defp workstation_pool(hosts, _workstation), do: {:ok, nil, hosts}

  # The other hosts (F-337), each checked for its shape here; `Config.new/1` checks the rest.
  defp hosts(hosts, workstation) when is_map(hosts) do
    Enum.reduce_while(Enum.sort(hosts), {:ok, %{}}, fn {name, h}, {:ok, acc} ->
      case host_entry(name, h, workstation) do
        {:ok, h} -> {:cont, {:ok, Map.put(acc, name, h)}}
        refused -> {:halt, refused}
      end
    end)
  end

  defp hosts(_, _), do: {:refused, {"hosts", :not_an_object}}

  defp host_entry(name, h, workstation) do
    at = "hosts.#{name}."

    with true <- name =~ @agent or {:refused, {"hosts." <> name, :not_a_name}},
         true <- name != workstation or {:refused, {"hosts." <> name, :workstation}},
         :ok <- known(h, @host, at),
         {:ok, ssh} <- text(h, "ssh", at),
         {:ok, dir} <- absolute(h, "dir", at),
         {:ok, slots} <- positive(h, "slots", 1, at),
         {:ok, pool} <- pool(Map.get(h, "pool"), at <> "pool"),
         :ok <- pool_slots(h, pool, at),
         {:ok, postgres} <- postgres(h, at),
         {:ok, awake} <- awake(Map.get(h, "awake"), at <> "awake") do
      # F-613: a pool host's labels; `Config.new/1` checks their shape.
      has = if Map.has_key?(h, "has"), do: %{has: h["has"]}, else: %{}
      decl = Map.merge(%{ssh: ssh, dir: dir, slots: slots}, Map.merge(pool, postgres))
      decl = decl |> Map.merge(has) |> Map.merge(awake)

      case Map.get(h, "locale") do
        nil -> {:ok, Map.put(decl, :opts, [])}
        l when is_binary(l) -> locale(l, decl, at)
        _ -> {:refused, {at <> "locale", :not_a_string}}
      end
    end
  end

  # A pool host's PostgreSQL file (F-372), which F-387 defaults to the host module's; the key
  # overrides it on a pool host or names a server on any other.
  defp postgres(h, at) do
    if Map.has_key?(h, "postgres"),
      do: with({:ok, p} <- absolute(h, "postgres", at), do: {:ok, %{postgres: p}}),
      else: {:ok, %{}}
  end

  # The pool hosts' beat (F-368): each key's type here, and `Hosts.pool/1`, through
  # `Config.new/1`, the rest: `revision` once a host is a pool host, `level` 2 or 4, `cpu` and
  # `memory` not negative, and `expiry` past `interval` and `timeout` together.
  defp pool_beat(nil), do: {:ok, nil}

  defp pool_beat(pool) do
    with :ok <- known(pool, Map.keys(@pool), "pool.") do
      Enum.reduce_while(Enum.sort(pool), {:ok, %{}}, fn {key, v}, {:ok, acc} ->
        case beat_value(key, v) do
          :ok -> {:cont, {:ok, Map.put(acc, @pool[key], v)}}
          why -> {:halt, {:refused, {"pool." <> key, why}}}
        end
      end)
    end
  end

  defp beat_value("revision", [_ | _] = all),
    do: if(Enum.all?(all, &text?/1), do: :ok, else: :not_a_string)

  defp beat_value("revision", v), do: if(text?(v), do: :ok, else: :not_a_string)

  defp beat_value(k, v) when k in ~w(cpu memory),
    do: if(is_number(v), do: :ok, else: :not_a_number)

  defp beat_value("level", v), do: if(is_integer(v), do: :ok, else: :not_an_integer)
  defp beat_value(_ms, v), do: if(is_integer(v) and v > 0, do: :ok, else: :not_positive)

  defp locale(l, h, at) do
    if l =~ @locale,
      do: {:ok, Map.put(h, :opts, locale: l)},
      else: {:refused, {at <> "locale", :not_a_locale}}
  end

  # A host as `Config.new/1`'s `hosts` takes it: reached by ssh under its own name, with the
  # home's ssh options.
  defp host(name, h, home, programs) do
    opts = [options: ToolHome.ssh_options(home)] ++ h.opts
    decl = %{host: Host.ssh(name, programs.ssh, h.ssh, programs.kill, opts), dir: h.dir}
    Map.merge(decl, Map.take(h, [:pool, :postgres, :has, :awake]))
  end

  # Each host's slot, `{"slot", name}` in the `Scheduler`'s resources (F-292). A pool host has
  # none: its room is the pool's, and `Config.new/1` refuses a slot on it (F-624).
  defp slots(hosts),
    do:
      for(
        {name, h} <- hosts,
        not Map.get(h, :pool, false),
        into: %{},
        do: {{"slot", name}, h.slots}
      )

  # A pool host takes no `slots` (F-624): a slot there is never leased.
  defp pool_slots(h, %{pool: true}, at) when is_map_key(h, "slots"),
    do: {:refused, {at <> "slots", :pool_host}}

  defp pool_slots(_h, _pool, _at), do: :ok

  # Each entry as `CodingAgentFramework.Runs` takes it; `Config.new/1` checks its expression,
  # and `Runs.heavy/1` its forwards.
  defp heavy(list, known) when is_list(list) do
    list
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {e, i}, {:ok, acc} ->
      case heavy_entry(e, "scheduler.heavy.#{i}", known) do
        {:ok, e} -> {:cont, {:ok, acc ++ [e]}}
        refused -> {:halt, refused}
      end
    end)
  end

  defp heavy(_, _), do: {:refused, {"scheduler.heavy", :not_a_list}}

  # F-552: the lease class `builder` is `delegate`, with no alias.
  defp heavy_entry(%{"class" => "builder"}, at, _known),
    do: {:refused, {at <> ".class", {:renamed, :builder, :delegate}}}

  defp heavy_entry(%{"match" => m, "class" => c} = e, at, known)
       when is_binary(m) and is_map_key(@classes, c) do
    with :ok <- known(e, @heavy, at <> "."),
         :ok <- heavy_host(Map.get(e, "host"), at, known),
         {:ok, forwards} <- forwards(Map.get(e, "forwards"), at <> ".forwards"),
         {:ok, needs} <- needs(Map.get(e, "needs"), at <> ".needs"),
         {:ok, pool} <- pool(Map.get(e, "pool"), at <> ".pool"),
         {:ok, db} <- db(Map.get(e, "db"), at <> ".db") do
      entry = %{match: m, class: @classes[c]}
      entry = if Map.has_key?(e, "host"), do: Map.put(entry, :host, e["host"]), else: entry
      entry = if Map.has_key?(e, "name"), do: Map.put(entry, :name, e["name"]), else: entry

      entry =
        if Map.has_key?(e, "timeout"), do: Map.put(entry, :timeout, e["timeout"]), else: entry

      entry = if needs, do: Map.put(entry, :needs, needs), else: entry
      entry = Map.merge(entry, pool)
      entry = if db, do: Map.put(entry, :db, db), else: entry
      {:ok, if(forwards, do: Map.put(entry, :forwards, forwards), else: entry)}
    end
  end

  defp heavy_entry(_, at, _), do: {:refused, {at, :not_a_command}}

  # F-369: the keys a run's needs may name; `Runs.heavy/1` checks their values.
  defp needs(nil, _at), do: {:ok, nil}

  defp needs(needs, at) do
    with :ok <- known(needs, Map.keys(@needs), at <> "."),
         {:ok, share} <- share(needs["share"], at <> ".share") do
      needs = Map.new(needs, fn {k, v} -> {@needs[k], v} end)
      {:ok, if(share, do: %{needs | share: share}, else: needs)}
    end
  end

  # F-1030: what a whole run takes instead.
  defp share(nil, _at), do: {:ok, nil}

  defp share(share, at) do
    with :ok <- known(share, ["cores", "mem_per_core"], at <> "."),
         do: {:ok, Map.new(share, fn {k, v} -> {@needs[k], v} end)}
  end

  # F-388: whether the entry's runs go to the pool; `Runs.heavy/1` refuses one with a host.
  # F-368: whether a host is a pool host. Either way only a given key is passed on.
  defp pool(nil, _at), do: {:ok, %{}}
  defp pool(pool, _at) when is_boolean(pool), do: {:ok, %{pool: pool}}
  defp pool(_, at), do: {:refused, {at, :not_a_boolean}}

  # F-663: a host kept awake while caf's work runs there.
  defp awake(nil, _at), do: {:ok, %{}}
  defp awake(awake, _at) when is_boolean(awake), do: {:ok, %{awake: awake}}
  defp awake(_, at), do: {:refused, {at, :not_a_boolean}}

  # A pool entry's database, both keys lists of strings, empty ones too; `Runs.heavy/1` checks
  # the shape (both empty, F-411, or paths relative and the program absolute), and that only a
  # pool entry names one.
  defp db(nil, _at), do: {:ok, nil}

  defp db(db, at) do
    with :ok <- known(db, @db, at <> "."),
         {:ok, template} <- strings(db, "template", at <> "."),
         {:ok, migrate} <- strings(db, "migrate", at <> "."),
         do: {:ok, db_when(Map.get(db, "when"), %{template: template, migrate: migrate})}
  end

  # F-713: the one word `when` takes is an atom; any other value stays as it is, for
  # `Runs.heavy/1` to refuse as `:db`.
  defp db_when(nil, db), do: db
  defp db_when("host_has_server", db), do: Map.put(db, :when, :host_has_server)
  defp db_when(other, db), do: Map.put(db, :when, other)

  defp strings(map, key, at) do
    case Map.get(map, key) do
      nil ->
        {:refused, {at <> key, :missing}}

      l when is_list(l) ->
        if Enum.all?(l, &is_binary/1), do: {:ok, l}, else: {:refused, {at <> key, :not_a_list}}

      _ ->
        {:refused, {at <> key, :not_a_list}}
    end
  end

  # One host or several, each the workstation or one of `hosts`.
  defp heavy_host(nil, _at, _known), do: :ok
  defp heavy_host(host, at, known) when is_binary(host), do: heavy_host([host], at, known)

  defp heavy_host(hosts, at, known) when is_list(hosts) do
    if Enum.all?(hosts, &(&1 in known)), do: :ok, else: {:refused, {at <> ".host", :no_such_host}}
  end

  defp heavy_host(_, at, _), do: {:refused, {at <> ".host", :no_such_host}}

  defp forwards(nil, _at), do: {:ok, nil}

  defp forwards(list, at) when is_list(list) do
    list
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {f, j}, {:ok, acc} ->
      case forward(f, "#{at}.#{j}") do
        {:ok, f} -> {:cont, {:ok, acc ++ [f]}}
        refused -> {:halt, refused}
      end
    end)
  end

  defp forwards(_, at), do: {:refused, {at, :not_a_list}}

  # A forward in `Jobs.Forwards`' shape; whether its path or address is good is its own check.
  defp forward(f, at) when is_map(f) do
    with :ok <- known(f, @forward, at <> "."),
         {:ok, env} <- forward_env(Map.get(f, "env", %{}), at <> ".env"),
         {:ok, socket} <- socket(f, at) do
      {:ok, Map.put(socket, :env, env)}
    end
  end

  defp forward(_, at), do: {:refused, {at, :not_an_object}}

  # Exactly one socket: a Unix path, or a TCP listener's host and port.
  defp socket(%{"unix" => _, "tcp" => _}, at), do: {:refused, {at, :two_sockets}}
  defp socket(%{"unix" => path}, _at), do: {:ok, %{unix: path}}

  defp socket(%{"tcp" => tcp}, at) do
    with :ok <- known(tcp, ~w(host port), at <> ".tcp.") do
      case tcp do
        %{"host" => h, "port" => p} -> {:ok, %{tcp: {h, p}}}
        _ -> {:refused, {at <> ".tcp", :missing}}
      end
    end
  end

  defp socket(_, at), do: {:refused, {at, :no_socket}}

  # Names in order, so the job's environment is the same on every read.
  defp forward_env(env, at) when is_map(env) do
    case Enum.find(env, fn {_, v} -> not is_binary(v) end) do
      nil -> {:ok, for({k, v} <- Enum.sort(env), do: {k, Map.get(@words, v, v)})}
      {k, _} -> {:refused, {at <> "." <> k, :not_a_string}}
    end
  end

  defp forward_env(_, at), do: {:refused, {at, :not_an_object}}

  defp job_lease(%{"builder" => _}, _resources),
    do: {:refused, {"scheduler.job_lease.builder", {:renamed, :builder, :delegate}}}

  defp job_lease(classes, resources) do
    with :ok <- known(classes, Map.keys(@classes), "scheduler.job_lease.") do
      Enum.reduce_while(@classes, {:ok, %{}}, fn {key, class}, {:ok, acc} ->
        at = "scheduler.job_lease." <> key

        with {:ok, units} <- units(Map.get(classes, key, %{"slot" => 1}), at),
             :ok <- within(units, resources, at) do
          {:cont, {:ok, Map.put(acc, class, units)}}
        else
          refused -> {:halt, refused}
        end
      end)
    end
  end

  defp units(units, at) when is_map(units) do
    case Enum.find(units, fn {_, n} -> not (is_integer(n) and n > 0) end) do
      nil -> {:ok, units}
      {name, _} -> {:refused, {at <> "." <> name, :not_positive}}
    end
  end

  defp units(_, at), do: {:refused, {at, :not_an_object}}

  defp within(units, resources, at) do
    case Map.keys(units) -- Map.keys(resources) do
      [] -> :ok
      [name | _] -> {:refused, {at <> "." <> name, :no_such_resource}}
    end
  end

  defp reserved(resources) do
    case Enum.find(Map.keys(resources), &String.starts_with?(&1, "land:")) do
      nil -> :ok
      name -> {:refused, {"scheduler.resources." <> name, :reserved}}
    end
  end

  defp projects(projects, env, home) when is_map(projects) do
    Enum.reduce_while(Enum.sort(projects), {:ok, %{}}, fn {name, p}, {:ok, acc} ->
      case project(name, p, env, home) do
        {:ok, p} -> {:cont, {:ok, Map.put(acc, name, p)}}
        refused -> {:halt, refused}
      end
    end)
  end

  defp projects(_, _env, _home), do: {:refused, {"projects", :not_an_object}}

  defp project(name, p, env, home) do
    at = "projects.#{name}."
    default_env = %{"HOME" => env["HOME"], "PATH" => devenv_path(env, ~w(/usr/bin /bin))}

    with true <- name =~ @short or {:refused, {"projects." <> name, :not_a_name}},
         :ok <- known(p, @project, at),
         {:ok, origin} <- text(p, "origin", at),
         {:ok, trunk} <- text(p, "trunk", at),
         {:ok, branches} <- branches(p["branches"], at),
         {:ok, cap} <- positive(p, "cap", nil, at),
         {:ok, setup} <- setup(Map.get(p, "setup", []), at),
         {:ok, timeout} <- positive(p, "setup_timeout", 600_000, at),
         {:ok, project_env} <- project_env(Map.get(p, "env", default_env), at),
         {:ok, git} <- git(p["git"], home, at <> "git", false),
         {:ok, mains} <- names(Map.get(p, "mains", []), at <> "mains") do
      {:ok,
       %{
         origin: origin,
         trunk: trunk,
         branches: branches,
         cap: cap,
         dir: p["dir"],
         setup: setup,
         setup_timeout: timeout,
         env: project_env,
         mains: mains,
         git: git
       }}
    end
  end

  defp branches(nil, at), do: {:refused, {at <> "branches", :missing}}

  defp branches(pattern, at) when is_binary(pattern) do
    case Regex.compile(pattern) do
      {:ok, regex} -> {:ok, regex}
      {:error, _} -> {:refused, {at <> "branches", :not_a_pattern}}
    end
  end

  defp branches(_, at), do: {:refused, {at <> "branches", :not_a_string}}

  defp setup(argvs, at) when is_list(argvs) do
    ok? = fn
      [program | args] -> absolute?(program) and Enum.all?(args, &is_binary/1)
      _ -> false
    end

    case Enum.find_index(argvs, &(not ok?.(&1))) do
      nil -> {:ok, argvs}
      i -> {:refused, {at <> "setup.#{i}", :not_an_argv}}
    end
  end

  defp setup(_, at), do: {:refused, {at <> "setup", :not_a_list}}

  defp project_env(env, at) when is_map(env) do
    case Enum.find(env, fn {_, v} -> not is_binary(v) end) do
      nil -> {:ok, env}
      {k, _} -> {:refused, {at <> "env." <> k, :not_a_string}}
    end
  end

  defp project_env(_, at), do: {:refused, {at <> "env", :not_an_object}}

  defp names(names, at) when is_list(names) do
    case Enum.find(names, &(not (is_binary(&1) and &1 =~ @agent))) do
      nil -> {:ok, names}
      bad -> {:refused, {at, {:not_a_name, bad}}}
    end
  end

  defp names(_, at), do: {:refused, {at, :not_a_list}}

  # Each main session name once across every project, and never a reserved name.
  defp mains(projects, operator) do
    all =
      for {project, %{mains: names}} <- Enum.sort(projects), name <- names, do: {name, project}

    names = Enum.map(all, &elem(&1, 0))

    cond do
      (taken = Enum.find(names, &(&1 in ["framework", operator]))) != nil ->
        {:refused, {"projects.#{project_of(all, taken)}.mains", {:reserved, taken}}}

      (twice = names -- Enum.uniq(names)) != [] ->
        {:refused, {"projects.#{project_of(all, hd(twice))}.mains", {:twice, hd(twice)}}}

      true ->
        {:ok, Map.new(all)}
    end
  end

  # The project that names `name` last, where the refusal points.
  defp project_of(all, name), do: all |> Enum.reverse() |> List.keyfind(name, 0) |> elem(1)

  # The author agents commit as (F-155): the home's, whole, or a project's override of any of
  # its fields. A signing key is a file name in `<home>/git/`, `signing_key` for the home's.
  defp git(nil, _home, _at, _whole), do: {:ok, nil}

  defp git(git, home, at, whole) do
    defaults = if whole, do: %{"signing_key" => "signing_key"}, else: %{}

    with :ok <- known(git, @git, at <> "."),
         git = Map.merge(defaults, git),
         true <-
           (whole and Map.has_key?(git, "name")) or not whole or
             {:refused, {at <> ".name", :missing}},
         true <-
           (whole and Map.has_key?(git, "email")) or not whole or
             {:refused, {at <> ".email", :missing}} do
      Enum.reduce_while(git, {:ok, %{}}, fn {key, v}, {:ok, acc} ->
        case {key, v} do
          {"signing_key", v} when is_binary(v) ->
            if v =~ ~r/\A[A-Za-z0-9][A-Za-z0-9._-]*\z/,
              do: {:cont, {:ok, Map.put(acc, :signing_key, ToolHome.signing_key(home, v))}},
              else: {:halt, {:refused, {at <> ".signing_key", :not_a_file_name}}}

          {"email", v} when is_binary(v) ->
            if v =~ ~r/\A[^\s<>@]+@[^\s<>@]+\z/,
              do: {:cont, {:ok, Map.put(acc, :email, v)}},
              else: {:halt, {:refused, {at <> ".email", :not_an_email}}}

          {"name", v} ->
            if text?(v),
              do: {:cont, {:ok, Map.put(acc, :name, v)}},
              else: {:halt, {:refused, {at <> ".name", :not_a_string}}}

          {key, _} ->
            {:halt, {:refused, {at <> "." <> key, :not_a_string}}}
        end
      end)
    end
  end

  # The directories of devenv's programs, first on a launch's and a project's `PATH`, so a
  # session's Bash tool, git and the setup run devenv's programs, never the system's (F-155).
  # The system's own directories come last: macOS's `security`, which Claude Code reads its
  # login with, is in none of devenv's.
  defp devenv_path(env, system) do
    Programs.names()
    |> Enum.map(&env["CAF_" <> String.upcase(to_string(&1))])
    |> Enum.filter(&absolute?/1)
    |> Enum.map(&Path.dirname/1)
    |> Kernel.++(system)
    |> Enum.uniq()
    |> Enum.join(":")
  end

  # The CA bundle every launch passes on (F-151): what devenv sets in the app's own environment,
  # since Claude Code's Node finds devenv's certificates in none of its own places.
  @ca_names ~w(NODE_EXTRA_CA_CERTS NIX_SSL_CERT_FILE SSL_CERT_FILE)
  defp ca_bundle(env),
    do: for(name <- @ca_names, absolute?(env[name]), into: %{}, do: {name, env[name]})

  # `systemd-run`, `systemctl` and `busctl` are the host's own, never devenv's
  # (`CodingAgentFramework.Host`'s `scope`), so each is taken only when the environment names
  # it. caffeinate is only ever an `awake` remote host's own (F-663), never this machine's.
  defp programs(env) do
    vars =
      for name <- Programs.names() -- [:systemd_run, :systemctl, :busctl, :caffeinate],
          do: {name, "CAF_" <> String.upcase(to_string(name))}

    case for({_, var} <- vars, not absolute?(env[var]), do: var) do
      [] -> {:ok, Map.new(vars, fn {name, var} -> {name, env[var]} end) |> host_program(env)}
      unset -> {:refused, {:programs, {:unset, unset}}}
    end
  end

  defp host_program(programs, env) do
    for {name, var} <- [
          systemd_run: "CAF_SYSTEMD_RUN",
          systemctl: "CAF_SYSTEMCTL",
          busctl: "CAF_BUSCTL"
        ],
        absolute?(env[var]),
        into: programs,
        do: {name, env[var]}
  end

  defp absolute(map, key, at) do
    at = to_string(at) <> key

    case map[key] do
      nil -> {:refused, {at, :missing}}
      v when is_binary(v) -> if absolute?(v), do: {:ok, v}, else: {:refused, {at, :not_absolute}}
      _ -> {:refused, {at, :not_a_string}}
    end
  end

  defp text(map, key, at) do
    case map[key] do
      nil -> {:refused, {at <> key, :missing}}
      v -> if text?(v), do: {:ok, v}, else: {:refused, {at <> key, :not_a_string}}
    end
  end

  defp name(map, key, default, pattern) do
    case Map.get(map, key, default) do
      v when is_binary(v) -> if v =~ pattern, do: {:ok, v}, else: {:refused, {key, :not_a_name}}
      _ -> {:refused, {key, :not_a_name}}
    end
  end

  defp positive(map, key, default, at \\ "") do
    case Map.get(map, key, default) do
      nil -> {:refused, {at <> key, :missing}}
      n when is_integer(n) and n > 0 -> {:ok, n}
      _ -> {:refused, {at <> key, :not_positive}}
    end
  end

  defp text?(v), do: is_binary(v) and v != ""
  defp absolute?(v), do: is_binary(v) and Path.type(v) == :absolute
end
