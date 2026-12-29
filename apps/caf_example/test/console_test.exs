defmodule CodingAgentFramework.Example.ConsoleTest do
  # The config file the example app starts from, read and refused as `ConfigFile` documents,
  # and `bin/caf-example` started on one with the headless stand-in as Claude Code, up to its
  # console's first reading.
  use ExUnit.Case, async: true

  doctest CodingAgentFramework.Example.ConfigFile

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{HeadlessStandIn, Host, Shell, Tmux, ToolHome}
  alias CodingAgentFramework.Config
  alias CodingAgentFramework.Example.{ConfigFile, Console, Run}
  @subject_light_timeout 60_000

  @root Path.expand("../../..", __DIR__)

  setup do
    dir = test_dir()
    repo = Path.join(dir, "repo")
    git = [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_NOSYSTEM", "1"}]
    {_, 0} = System.cmd(program!(:git), ["init", "-q", "-b", "main", repo], env: git)
    commit = ["-C", repo, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "i"]
    {_, 0} = System.cmd(program!(:git), commit ++ ["--allow-empty"], env: git)

    data = %{
      "home" => Path.join(dir, "home"),
      "instance" => instance_name("console"),
      "accounts" => ["one", "two"],
      "ports" => %{"intake" => free_port(), "mcp" => free_port()},
      "projects" => %{
        "app" => %{
          "origin" => repo,
          "trunk" => "main",
          "mains" => ["app-main"],
          "branches" => "^unit/",
          "cap" => 2,
          "env" => %{"HOME" => dir}
        }
      },
      "launch" => %{"claude" => HeadlessStandIn.write!(dir), "home" => dir, "user" => user()},
      "interval" => 200
    }

    %{dir: dir, data: data, env: System.get_env()}
  end

  defp write!(ctx, data) do
    path = Path.join(ctx.dir, "caf-#{System.unique_integer([:positive])}.json")
    File.write!(path, JSON.encode!(data))
    path
  end

  test "an open prompt's text is shown whole" do
    text = Enum.map_join(1..60, "\n", &"echo #{&1}")
    assert text |> Console.prompt_lines() |> Enum.join("\n") == text
    assert Console.prompt_lines(nil) == []
  end

  # F-173: the OS user, which Claude Code's Keychain lookup needs on macOS.
  # F-467: the file names it, never the environment's USER.
  test "the launch's user is the file's, required, whatever the environment's USER", ctx do
    env = Map.put(ctx.env, "USER", "someone")
    data = put_in(ctx.data, ["launch", "user"], "other")

    assert {:ok, %Config{user: "other", env: %{user: "other"}}} =
             ConfigFile.read(write!(ctx, data), env)

    data = put_in(ctx.data, ["launch", "user"], 1)
    assert ConfigFile.read(write!(ctx, data), env) == {:refused, {"launch.user", :not_a_string}}

    data = update_in(ctx.data, ["launch"], &Map.delete(&1, "user"))
    assert ConfigFile.read(write!(ctx, data), env) == {:refused, {"launch.user", :missing}}
  end

  test "the operator's user is the file's operator_user, none by default", ctx do
    assert {:ok, %Config{operator_user: nil}} = ConfigFile.read(write!(ctx, ctx.data), ctx.env)

    data = Map.put(ctx.data, "operator_user", "alice")
    assert {:ok, %Config{operator_user: "alice"}} = ConfigFile.read(write!(ctx, data), ctx.env)

    data = Map.put(ctx.data, "operator_user", 1)

    assert ConfigFile.read(write!(ctx, data), ctx.env) ==
             {:refused, {"operator_user", :not_a_string}}

    data = Map.put(ctx.data, "operator_user", user())

    assert ConfigFile.read(write!(ctx, data), ctx.env) ==
             {:refused, {:bad, :operator_user}}
  end

  test "a config file is read whole into the example app's config", ctx do
    assert {:ok, %Config{} = c} = ConfigFile.read(write!(ctx, ctx.data), ctx.env)
    home = ctx.data["home"]
    instance = ctx.data["instance"]

    assert %{home: ^home, instance: ^instance, accounts: ["one", "two"], operator: "operator"} = c
    assert c.mains == %{"app-main" => "app"}
    assert c.main_model == "opus" and c.interval == 200
    assert %{"app" => %{name: "app", repo: repo, trunk: "main", cap: 2, setup: []}} = c.projects
    # The checkout is named by its repository (F-156).
    assert repo == Path.join(home, "checkouts/repo")
    assert Regex.match?(c.projects["app"].branches, "unit/one")
    assert c.resources == %{"seat" => 4, "slot" => 2} and c.lease == %{"seat" => 1}
    assert c.job_lease.landing == %{"slot" => 1}
    assert c.heavy == [] and c.hosts == %{} and c.workstation == "ws"
    # F-894: a light entry, its timeout passed on for `Runs.heavy/1` to check.
    light = %{
      "match" => ~S"\Amake\z",
      "class" => "light",
      "name" => "make",
      "timeout" => @subject_light_timeout
    }

    data = put_in(ctx.data, ["scheduler"], %{"heavy" => [light]})

    assert {:ok,
            %Config{heavy: [%{class: :light, name: "make", timeout: @subject_light_timeout}]}} =
             ConfigFile.read(write!(ctx, data), ctx.env)

    heavy = [%{"match" => "^mix test", "class" => "delegate"}]
    data = put_in(ctx.data, ["scheduler"], %{"heavy" => heavy})

    assert {:ok, %Config{heavy: [%{match: "^mix test", class: :delegate}]}} =
             ConfigFile.read(write!(ctx, data), ctx.env)

    # F-552: the old class `builder` is refused naming the new one, with no alias.
    old =
      put_in(ctx.data, ["scheduler"], %{"heavy" => [%{"match" => "^x", "class" => "builder"}]})

    assert {:refused, {"scheduler.heavy.0.class", {:renamed, :builder, :delegate}}} =
             ConfigFile.read(write!(ctx, old), ctx.env)

    old = put_in(ctx.data, ["scheduler"], %{"job_lease" => %{"builder" => %{"slot" => 1}}})

    assert {:refused, {"scheduler.job_lease.builder", {:renamed, :builder, :delegate}}} =
             ConfigFile.read(write!(ctx, old), ctx.env)

    # F-155: devenv's programs first on a launch's and a project's PATH, the system's last.
    assert %{home: _, path: path, term: _, lang: _} = c.env
    assert [git_dir | _] = String.split(path, ":")
    assert git_dir in Enum.map([program!(:tmux), program!(:dtach)], &Path.dirname/1)
    assert String.ends_with?(path, ":/usr/bin:/bin:/usr/sbin:/sbin")
    assert c.programs.tmux == program!(:tmux) and c.programs.git == program!(:git)
    assert c.git == %{author: nil, projects: %{}}

    # The author agents commit as, and a project's own.
    data = Map.put(ctx.data, "git", %{"name" => "App Bot", "email" => "bot@example.com"})
    data = put_in(data, ["projects", "app", "git"], %{"signing_key" => "app_key"})
    assert {:ok, %Config{git: git}} = ConfigFile.read(write!(ctx, data), ctx.env)
    key = Path.join([home, "git", "signing_key"])
    assert git.author == %{name: "App Bot", email: "bot@example.com", signing_key: key}
    assert git.projects == %{"app" => %{signing_key: Path.join([home, "git", "app_key"])}}
  end

  # F-337: the other hosts, and a heavy entry sent to one with a forward of the workstation's.
  test "hosts read into the config's hosts, and a heavy entry's host and forwards into Runs'",
       ctx do
    mac = %{"ssh" => "me@mac.local", "dir" => "/Users/me/caf", "locale" => "en_US.UTF-8"}
    socket = "/run/user/1000/db/.s.PGSQL.5432"

    heavy = [
      %{
        "match" => "^mix test",
        "class" => "heavy",
        "host" => "mac",
        "forwards" => [
          %{"unix" => socket, "env" => %{"PGHOST" => "dir", "PGPORT" => "5432"}},
          %{"tcp" => %{"host" => "127.0.0.1", "port" => 6379}, "env" => %{"R" => "port"}}
        ]
      },
      %{
        "match" => "^mix dialyzer",
        "class" => "delegate",
        "host" => ["mac", "box"],
        "name" => "dialyzer",
        "needs" => %{
          "os" => "darwin",
          "whole" => true,
          "cores" => 2,
          "mem_per_core" => 1024,
          "share" => %{"cores" => 1, "mem_per_core" => 1024}
        }
      }
    ]

    data =
      Map.merge(ctx.data, %{
        "workstation" => "box",
        "hosts" => %{"mac" => mac, "pi" => %{"ssh" => "pi", "dir" => "/caf", "slots" => 3}},
        "scheduler" => %{"heavy" => heavy}
      })

    assert {:ok, %Config{} = c} = ConfigFile.read(write!(ctx, data), ctx.env)
    options = ToolHome.ssh_options(ctx.data["home"])
    ssh = &Host.ssh(&1, c.programs.ssh, &2, c.programs.kill, [options: options] ++ &3)
    assert c.workstation == "box"

    assert c.hosts == %{
             "mac" => %{
               host: ssh.("mac", "me@mac.local", locale: "en_US.UTF-8"),
               dir: "/Users/me/caf"
             },
             "pi" => %{host: ssh.("pi", "pi", []), dir: "/caf"}
           }

    assert c.resources == %{"seat" => 4, "slot" => 2, {"slot", "mac"} => 1, {"slot", "pi"} => 3}

    assert c.heavy == [
             %{
               match: "^mix test",
               class: :heavy,
               host: "mac",
               forwards: [
                 %{unix: socket, env: [{"PGHOST", :dir}, {"PGPORT", "5432"}]},
                 %{tcp: {"127.0.0.1", 6379}, env: [{"R", :port}]}
               ]
             },
             %{
               match: "^mix dialyzer",
               class: :delegate,
               host: ["mac", "box"],
               name: "dialyzer",
               needs: %{
                 os: "darwin",
                 whole: true,
                 cores: 2,
                 mem_per_core: 1024,
                 share: %{cores: 1, mem_per_core: 1024}
               }
             }
           ]

    # Each refusal names its key; then `Runs`' own check reads the forward.
    entry = hd(heavy)
    with = fn changes -> put_in(data, ["scheduler", "heavy"], [Map.merge(entry, changes)]) end
    host = fn changes -> put_in(data, ["hosts", "mac"], Map.merge(mac, changes)) end
    forward = fn f -> with.(%{"forwards" => [f]}) end
    at = "scheduler.heavy.0"

    cases = [
      {put_in(data, ["hosts", "mac"], Map.delete(mac, "ssh")), {"hosts.mac.ssh", :missing}},
      {host.(%{"dir" => "caf"}), {"hosts.mac.dir", :not_absolute}},
      {host.(%{"user" => "me"}), {"hosts.mac.user", :unknown_key}},
      {host.(%{"locale" => "en US"}), {"hosts.mac.locale", :not_a_locale}},
      {host.(%{"slots" => 0}), {"hosts.mac.slots", :not_positive}},
      {put_in(data, ["hosts", "box"], mac), {"hosts.box", :workstation}},
      {Map.put(data, "hosts", []), {"hosts", :not_an_object}},
      {with.(%{"host" => "mini"}), {at <> ".host", :no_such_host}},
      {with.(%{"host" => ["mac", "mini"]}), {at <> ".host", :no_such_host}},
      {with.(%{"nice" => 1}), {at <> ".nice", :unknown_key}},
      {with.(%{"forwards" => %{}}), {at <> ".forwards", :not_a_list}},
      {forward.("/run/db.sock"), {at <> ".forwards.0", :not_an_object}},
      {forward.(%{"unix" => socket, "env" => %{"PGPORT" => 5432}}),
       {at <> ".forwards.0.env.PGPORT", :not_a_string}},
      {forward.(%{"unix" => socket, "env" => []}), {at <> ".forwards.0.env", :not_an_object}},
      {forward.(%{"socket" => socket}), {at <> ".forwards.0.socket", :unknown_key}},
      {forward.(%{"env" => %{}}), {at <> ".forwards.0", :no_socket}},
      {forward.(%{"unix" => socket, "tcp" => %{}}), {at <> ".forwards.0", :two_sockets}},
      {forward.(%{"tcp" => %{"host" => "h"}}), {at <> ".forwards.0.tcp", :missing}},
      {forward.(%{"unix" => "db.sock"}), {:bad, :heavy, {:forwards, 0}}},
      {with.(%{"match" => "^("}), {:bad, :heavy, {:regex, 0}}},
      {with.(%{"host" => ["mac", "mac"]}), {:bad, :heavy, {:host, 0}}},
      {with.(%{"match" => "mix test"}), {:bad, :heavy, {:unanchored, 0}}},
      {with.(%{"needs" => %{"gpu" => 1}}), {at <> ".needs.gpu", :unknown_key}},
      {with.(%{"needs" => []}), {at <> ".needs", :not_an_object}},
      {with.(%{"needs" => %{"share" => %{"gpu" => 1}}}),
       {at <> ".needs.share.gpu", :unknown_key}},
      {with.(%{"needs" => %{"share" => %{"cores" => 1, "mem_per_core" => 0}}}),
       {:bad, :heavy, {:share, 0}}},
      {with.(%{"needs" => %{"os" => "windows"}}), {:bad, :heavy, {:needs, 0}}},
      {with.(%{"name" => ""}), {:bad, :heavy, {:name, 0}}}
    ]

    for {data, refusal} <- cases,
        do: assert(ConfigFile.read(write!(ctx, data), ctx.env) == {:refused, refusal})
  end

  # F-395: a pool entry and its database, read into `Runs.heavy/1`'s shape (F-388).
  test "a heavy entry's pool and db read into Runs', each refusal named", ctx do
    db = %{"template" => ["priv/repo/migrations"], "migrate" => ["/bin/mix", "ecto.migrate"]}
    entry = %{"match" => "^mix test", "class" => "heavy", "pool" => true, "db" => db}

    # A pool entry needs a pool host to grant it (F-398).
    data =
      Map.merge(ctx.data, %{
        "hosts" => %{"mac" => %{"ssh" => "mac", "dir" => "/var/lib/caf/caf", "pool" => true}},
        "pool" => %{"revision" => "0a1b2c3d"},
        "scheduler" => %{"heavy" => [entry, %{"match" => "^mix x", "class" => "heavy"}]}
      })

    assert {:ok, %Config{} = c} = ConfigFile.read(write!(ctx, data), ctx.env)
    template = %{template: ["priv/repo/migrations"], migrate: ["/bin/mix", "ecto.migrate"]}

    assert c.heavy == [
             %{match: "^mix test", class: :heavy, pool: true, db: template},
             %{match: "^mix x", class: :heavy}
           ]

    # `Config.new/1` has read those through `Runs.heavy/1`; each refusal names its key, then
    # `Runs`' own refusals come through.
    with = fn changes -> put_in(data, ["scheduler", "heavy"], [Map.merge(entry, changes)]) end
    db_with = fn changes -> with.(%{"db" => Map.merge(db, changes)}) end
    at = "scheduler.heavy.0"

    cases = [
      {with.(%{"host" => "mac"}), {:bad, :heavy, {:pool_and_host, 0}}},
      {with.(%{"pool" => "yes"}), {at <> ".pool", :not_a_boolean}},
      {with.(%{"pool" => false}), {:bad, :heavy, {:db, 0}}},
      {with.(%{"db" => []}), {at <> ".db", :not_an_object}},
      {db_with.(%{"seed" => []}), {at <> ".db.seed", :unknown_key}},
      {with.(%{"db" => Map.delete(db, "migrate")}), {at <> ".db.migrate", :missing}},
      {db_with.(%{"template" => "priv"}), {at <> ".db.template", :not_a_list}},
      {db_with.(%{"migrate" => ["/bin/mix", 1]}), {at <> ".db.migrate", :not_a_list}},
      {db_with.(%{"template" => ["/abs"]}), {:bad, :heavy, {:db, 0}}},
      {db_with.(%{"migrate" => ["mix"]}), {:bad, :heavy, {:db, 0}}},
      # F-411: half of an empty database is refused.
      {db_with.(%{"template" => []}), {:bad, :heavy, {:db, 0}}},
      {db_with.(%{"migrate" => []}), {:bad, :heavy, {:db, 0}}},
      # F-713: `when` takes one word.
      {db_with.(%{"when" => "always"}), {:bad, :heavy, {:db, 0}}}
    ]

    for {data, refusal} <- cases,
        do: assert(ConfigFile.read(write!(ctx, data), ctx.env) == {:refused, refusal})

    # F-411: both lists empty read as an empty database of the run's own.
    empty = with.(%{"db" => %{"template" => [], "migrate" => []}})
    assert {:ok, %Config{heavy: [first]}} = ConfigFile.read(write!(ctx, empty), ctx.env)
    assert first.db == %{template: [], migrate: []}

    # F-713: a database only on a granted host with a server.
    only = db_with.(%{"when" => "host_has_server"})
    assert {:ok, %Config{heavy: [first]}} = ConfigFile.read(write!(ctx, only), ctx.env)
    assert first.db == Map.put(template, :when, :host_has_server)
  end

  # F-396: a pool host, its PostgreSQL file and the pool's beat, read into `Config.new/1`'s
  # `hosts` and `pool` (F-368, F-387).
  test "a pool host and the pool's beat read into Config's, each refusal named", ctx do
    pi = %{
      "ssh" => "pi",
      "dir" => "/var/lib/caf/caf",
      "pool" => true,
      "postgres" => "/etc/pg/server"
    }

    beat = %{"revision" => "0a1b2c3d", "interval" => 10_000, "cpu" => 20, "level" => 2}

    data =
      Map.merge(ctx.data, %{
        "hosts" => %{"pi" => pi, "mac" => %{"ssh" => "mac", "dir" => "/caf", "pool" => false}},
        "pool" => beat,
        "scheduler" => %{
          "heavy" => [%{"match" => "^mix test", "class" => "heavy", "pool" => true}]
        }
      })

    assert {:ok, %Config{} = c} = ConfigFile.read(write!(ctx, data), ctx.env)
    assert %{pool: true, postgres: "/etc/pg/server", dir: "/var/lib/caf/caf"} = c.hosts["pi"]
    assert %{pool: false, dir: "/caf"} = c.hosts["mac"]
    refute Map.has_key?(c.hosts["mac"], :postgres)
    assert c.pool == %{revision: "0a1b2c3d", interval: 10_000, cpu: 20, level: 2}

    # F-956: more than one revision, while hosts are rebuilt one after the other.
    two = put_in(data, ["pool", "revision"], ["0a1b2c3d", "4e5f6a7b"])
    assert {:ok, %Config{pool: pool}} = ConfigFile.read(write!(ctx, two), ctx.env)
    assert pool.revision == ["0a1b2c3d", "4e5f6a7b"]

    # F-624: a pool host's room is the pool's, so it has no slot; mac, not pooled, has one.
    refute Map.has_key?(c.resources, {"slot", "pi"})
    assert c.resources[{"slot", "mac"}] == 1

    # Without `postgres`, the host carries none, and `Hosts` takes the host module's (F-387).
    no_pg = put_in(data, ["hosts", "pi"], Map.delete(pi, "postgres"))
    assert {:ok, c} = ConfigFile.read(write!(ctx, no_pg), ctx.env)
    refute Map.has_key?(c.hosts["pi"], :postgres)

    host = fn changes -> put_in(data, ["hosts", "pi"], Map.merge(pi, changes)) end
    pool = fn changes -> Map.put(data, "pool", Map.merge(beat, changes)) end

    needs = fn has ->
      entry = %{"match" => "^mix test", "class" => "heavy", "pool" => true}
      put_in(data, ["scheduler", "heavy"], [Map.put(entry, "needs", %{"has" => has})])
    end

    # F-613: the pool host's labels read into its entry, and a run's needs name one of them.
    labeled = put_in(needs.(["browser"]), ["hosts", "pi"], Map.put(pi, "has", ["browser"]))
    assert {:ok, c} = ConfigFile.read(write!(ctx, labeled), ctx.env)
    assert c.hosts["pi"].has == ["browser"]
    assert [%{needs: %{has: ["browser"]}}] = c.heavy

    # F-619: the workstation's own entry makes it a member, its labels meeting a run's needs.
    ws = put_in(needs.(["gpu"]), ["hosts", "ws"], %{"pool" => true, "has" => ["gpu"]})
    assert {:ok, c} = ConfigFile.read(write!(ctx, ws), ctx.env)
    assert c.workstation_pool == %{has: ["gpu"]}
    refute Map.has_key?(c.hosts, "ws")
    ws_entry = fn entry -> put_in(data, ["hosts", "ws"], entry) end

    cases = [
      {host.(%{"pool" => "yes"}), {"hosts.pi.pool", :not_a_boolean}},
      {host.(%{"slots" => 2}), {"hosts.pi.slots", :pool_host}},
      {host.(%{"postgres" => "etc/pg"}), {"hosts.pi.postgres", :not_absolute}},
      {host.(%{"postgres" => 1}), {"hosts.pi.postgres", :not_a_string}},
      {Map.put(data, "pool", []), {"pool", :not_an_object}},
      {pool.(%{"bounds" => 1}), {"pool.bounds", :unknown_key}},
      {pool.(%{"revision" => ""}), {"pool.revision", :not_a_string}},
      {pool.(%{"revision" => []}), {"pool.revision", :not_a_string}},
      {pool.(%{"revision" => ["0a1b2c3d", ""]}), {"pool.revision", :not_a_string}},
      {pool.(%{"interval" => 0}), {"pool.interval", :not_positive}},
      {pool.(%{"timeout" => "5s"}), {"pool.timeout", :not_positive}},
      {pool.(%{"expiry" => 1.5}), {"pool.expiry", :not_positive}},
      {pool.(%{"lost" => -1}), {"pool.lost", :not_positive}},
      {pool.(%{"memory" => "10"}), {"pool.memory", :not_a_number}},
      {pool.(%{"level" => 2.0}), {"pool.level", :not_an_integer}},
      # `Config.new/1`'s own refusals, through `Hosts.pool/1`.
      {Map.put(data, "pool", Map.delete(beat, "revision")), {:bad, :pool, :revision}},
      {Map.delete(data, "pool"), {:bad, :pool, :revision}},
      {pool.(%{"level" => 3}), {:bad, :pool, :level}},
      {pool.(%{"cpu" => -1}), {:bad, :pool, :cpu}},
      {pool.(%{"expiry" => 10_000}), {:bad, :pool, :expiry}},
      # F-398: the file's pool entry with no pool host left to grant it.
      {host.(%{"pool" => false}), {:bad, :heavy, {:no_pool_host, 0}}},
      # F-613: a pool host's labels out of shape, and a needed label no pool host declares.
      {host.(%{"has" => "browser"}), {:bad, :hosts, {"pi", :has}}},
      {needs.(["browser"]), {:bad, :heavy, {:unmet, "browser", 0}}},
      # F-619: the workstation's entry names only `pool: true` and its labels.
      {ws_entry.(%{"pool" => true, "ssh" => "ws"}), {"hosts.ws", :workstation}},
      {ws_entry.(%{"pool" => false}), {"hosts.ws", :workstation}},
      {ws_entry.(%{"pool" => true, "has" => [""]}), {:bad, :workstation_pool, :has}}
    ]

    for {data, refusal} <- cases,
        do: assert(ConfigFile.read(write!(ctx, data), ctx.env) == {:refused, refusal})
  end

  test "each refusal names its key", ctx do
    app = ctx.data["projects"]["app"]
    project = fn changes -> put_in(ctx.data, ["projects", "app"], Map.merge(app, changes)) end

    cases = [
      {Map.delete(ctx.data, "home"), {"home", :missing}},
      {Map.put(ctx.data, "accounts", ["one", "One"]), {"accounts", {:not_a_name, "One"}}},
      {Map.put(ctx.data, "accounts", ["one", "one"]), {"accounts", {:twice, ["one"]}}},
      {Map.delete(ctx.data, "ports"), {"ports", :missing}},
      {put_in(ctx.data, ["ports", "mcp"], 70_000), {"ports.mcp", :not_a_port}},
      {put_in(ctx.data, ["projects", "app"], Map.delete(app, "cap")),
       {"projects.app.cap", :missing}},
      {project.(%{"repository" => "x"}), {"projects.app.repository", :unknown_key}},
      {project.(%{"branches" => "("}), {"projects.app.branches", :not_a_pattern}},
      {project.(%{"setup" => [["mix", "deps.get"]]}), {"projects.app.setup.0", :not_an_argv}},
      {project.(%{"mains" => ["framework"]}), {"projects.app.mains", {:reserved, "framework"}}},
      {project.(%{"env" => %{"HOME" => 1}}), {"projects.app.env.HOME", :not_a_string}},
      {put_in(ctx.data, ["projects", "App"], app), {"projects.App", :not_a_name}},
      {put_in(ctx.data, ["projects", "web"], app), {"projects.web.mains", {:twice, "app-main"}}},
      {Map.put(ctx.data, "scheduler", %{"resources" => %{"seat" => 0}}),
       {"scheduler.resources.seat", :not_positive}},
      {Map.put(ctx.data, "scheduler", %{"lease" => %{"gpu" => 1}}),
       {"scheduler.lease.gpu", :no_such_resource}},
      {Map.put(ctx.data, "scheduler", %{"job_lease" => %{"nightly" => %{}}}),
       {"scheduler.job_lease.nightly", :unknown_key}},
      {Map.put(ctx.data, "scheduler", %{"heavy" => [%{"match" => "x"}]}),
       {"scheduler.heavy.0", :not_a_command}},
      {Map.put(ctx.data, "scheduler", %{
         "resources" => %{"seat" => 1, "slot" => 1, "land:app" => 1}
       }), {"scheduler.resources.land:app", :reserved}},
      {put_in(ctx.data, ["launch", "claude"], "claude"), {"launch.claude", :not_absolute}},
      {Map.put(ctx.data, "operator", "app-main"),
       {"projects.app.mains", {:reserved, "app-main"}}},
      {Map.put(ctx.data, "git", %{"name" => "Bot"}), {"git.email", :missing}},
      {Map.put(ctx.data, "git", %{"name" => "Bot", "email" => "bot"}),
       {"git.email", :not_an_email}},
      {project.(%{"git" => %{"signing_key" => "../key"}}),
       {"projects.app.git.signing_key", :not_a_file_name}},
      {project.(%{"git" => %{"author" => "x"}}), {"projects.app.git.author", :unknown_key}}
    ]

    for {data, refusal} <- cases,
        do: assert(ConfigFile.read(write!(ctx, data), ctx.env) == {:refused, refusal})

    missing = Path.join(ctx.dir, "none.json")
    assert ConfigFile.read(missing, ctx.env) == {:refused, {:file, {missing, :enoent}}}

    assert ConfigFile.read(write!(ctx, ctx.data), Map.delete(ctx.env, "CAF_LSOF")) ==
             {:refused, {:programs, {:unset, ["CAF_LSOF"]}}}
  end

  test "bin/caf-example starts the app with the stand-in and reaches the console", ctx do
    {:ok, config} = ConfigFile.read(path = write!(ctx, ctx.data), ctx.env)
    {:ok, server} = CodingAgentFramework.server(config)
    on_exit(fn -> Tmux.kill_server(server) end)
    on_exit(fn -> end_recorded(ctx.dir) end)

    {port, os_pid} = script(path)
    on_exit(fn -> kill(os_pid, "-KILL") end)

    # The console's first reading: the declared main session, a root of the tree.
    send_line(port, ~s|agents(caf)|)
    {:ok, out} = read_until(port, "app-main: main of app")
    assert out =~ "caf: started at #{config.home}"
    assert out =~ "account two: #{Path.join(config.home, "accounts/two/claude")}"
    assert out =~ "caf: the console is ready"

    send_line(port, ~s|attach(caf, "app-main")|)

    socket = Shell.shell_quote(Path.join(config.home, "tmux.sock"))
    tmux = Shell.shell_quote(program!(:tmux))
    {:ok, _} = read_until(port, "#{tmux} -S #{socket} attach -t '=app-main'")

    # A new shell evaluates the dot file again, as after IEx's interrupt (F-153's new-5): the
    # app started once is `caf` again, and the VM runs on.
    send_line(port, ~s|import_file("apps/caf_example/console.iex.exs")|)
    {:ok, _} = read_until(port, "caf: this shell's app runs, started once")

    # Each reading reaches its part and prints what is there, nothing yet.
    readings = [
      {"dialogs(caf)", "no startup dialog waits"},
      {"asks(caf)", "no open asks"},
      {"leases(caf)", "no lease held, none refused"},
      {"faults(caf)", "no faults"},
      {"checkout(caf)", "  #{config.home}/checkouts/repo"},
      {~s|start_main(caf, "app", "framework", "Go.")|, ~s|refused: {:running, "framework"}|},
      {~s|message(caf, "nobody", "Hi.")|, "refused: "},
      {~s|end_agent(caf, "app-main")|, "ok: :ended"},
      {"agents(caf)", "no agents"},
      {"agents(caf, true)", "app-main: main of app, on no account, ended"}
    ]

    for {command, reading} <- readings do
      send_line(port, command)
      assert {:ok, _} = read_until(port, reading), command
    end

    send_line(port, "System.halt()")
    assert {:exit, 0} = exited(port)
  end

  test "bin/caf-example names a refused config and ends with status 2", ctx do
    path = write!(ctx, put_in(ctx.data, ["projects", "app", "cap"], 0))
    {port, os_pid} = script(path)
    on_exit(fn -> kill(os_pid, "-KILL") end)

    {:ok, _} =
      read_until(port, ~s|caf: not started: refused: {"projects.app.cap", :not_positive}|)

    assert {:exit, 2} = exited(port)
  end

  # The console in this VM, its output read from the test's own group leader, which the
  # process `run_delegate` waits in inherits.
  test "the console's acts go through the operator's tools, each with its reading", ctx do
    {:ok, io} = StringIO.open("")
    Process.group_leader(self(), io)
    out = fn -> elem(StringIO.contents(io), 1) end

    # Runs `act` until the output shows `text`, for at most `bound` ms.
    see_within = fn act, text, bound ->
      case await_or_timeout(fn -> (act.() && out.() =~ text && {:ok, text}) || nil end, bound) do
        {:ok, _} -> :ok
        _ -> flunk("no #{inspect(text)} in:\n" <> out.())
      end
    end

    see = fn act, text -> see_within.(act, text, scaled(20_000)) end

    # A new home: no account has a reading, so each counts as assumed at 0 % (F-146's new-1),
    # and a start picks the first.
    path = write!(ctx, ctx.data)
    {:ok, config} = ConfigFile.read(path, ctx.env)
    {:ok, server} = CodingAgentFramework.server(config)
    on_exit(fn -> Tmux.kill_server(server) end)
    on_exit(fn -> end_recorded(ctx.dir) end)
    # The tree reads still stall files, as `calm_pressure/1` writes them: from the file alone it
    # reads the host's own, and a loaded host's memory stall bars a delegate's lease (F-331).
    {:ok, caf} = Run.start(%{config | pressure: calm_pressure(ctx.dir)})
    on_exit(fn -> Run.stop(caf) end)

    see.(fn -> Console.checkout(caf) end, "app: ready, on main")

    see.(
      fn -> Console.start_delegate(caf, "app-main", "app", "unit/one", "Go.") end,
      ~s|ok: %{delegate: "app-unit-one"}|
    )

    # F-200: the console's `effort:` is the tool's; a level `claude --effort` lacks is refused.
    see.(
      fn ->
        Console.start_delegate(caf, "app-main", "app", "unit/three", "Go.", effort: "ultra")
      end,
      ~s|refused: {:effort, "ultra"}|
    )

    see.(fn -> Console.agents(caf) end, "  app-unit-one: delegate of app-main, on one, idle")

    :ok = Console.message(caf, "app-unit-one", "Hi.")
    [_, id] = Regex.run(~r/queued as message (\d+);/, out.())
    delivered = "message #{id} from operator to app-unit-one: delivered by stream"
    see.(fn -> Console.status(caf, String.to_integer(id)) end, delivered)

    # The reply's own text follows its status (F-146's new-4).
    see.(
      fn -> Console.status(caf, String.to_integer(id)) end,
      ~r/  reply \d+ from app-unit-one: kept\n  \| \S/
    )

    # A main session's held permission requests (F-146's new-5): a declared one holds none.
    see.(fn -> Console.requests(caf, "app-main") end, "app-main holds no permission request")

    # The operator's run_delegate prints the report once it comes, from a process of its own.
    # Its bound covers a whole delegate's start and turn, which load lengthens (F-320).
    # The test's wait outlasts the tool's own bound, so the tool's answer prints, whatever it is.
    :ok = Console.run_delegate(caf, "app-main", "app", "unit/two", "Go.", timeout: scaled(20_000))
    see_within.(fn -> :ok end, ~r/run_delegate unit\/two: (ok|refused|unknown): /, scaled(30_000))
    assert out.() =~ ~s|run_delegate unit/two: ok: %{|
    assert out.() =~ ~s|delegate: "app-unit-two"|

    see.(
      fn -> Console.leases(caf, true) end,
      ~r/lease \d+: delegate for app asked on one, seat 1: /
    )

    see.(fn -> Console.faults(caf) end, "no faults")

    # F-189's new-1 and new-6: the inbox, the symptoms, the acts, usage and a delegate's groups.
    see.(fn -> Console.prompts(caf, kind: "ask") end, "no prompt waits")
    see.(fn -> Console.answer(caf, "permission:999", "allow") end, "refused: :no_prompt")
    see.(fn -> Console.symptoms(caf, kind: "absent_main") end, "no symptoms")
    see.(fn -> Console.acts(caf, actor: "nobody") end, "no acts")
    see.(fn -> Console.acts(caf) end, ~r/act \d+: \S+ \S+ /)
    see.(fn -> Console.usage(caf) end, ~r/no account has a reading|usage not read yet|one: /)

    see.(
      fn -> Console.groups(caf, "app-unit-one") end,
      ~r/unknown: :no_proc|leads no group of its own|group \d+, started/
    )

    see.(fn -> Console.groups(caf, "nobody") end, "refused: :no_agent")
  end

  # Only its refusals: a login runs the real Claude Code, which no test starts.
  test "bin/caf-login refuses a home that is not absolute and a name that is no account's" do
    login = Path.join(@root, "bin/caf-login")

    for {args, why} <- [
          {["home", "one"], "home is not an absolute path"},
          {["/srv/caf", "One"], "One is not an account's name"},
          {["/srv/caf"], "usage: bin/caf-login [--check] <home> <account>"}
        ] do
      assert {out, 2} = System.cmd(login, args, stderr_to_stdout: true)
      assert out =~ why
    end

    for {args, why} <- [
          {["--git", "/srv/caf", "--key", "../k"], "../k is not a key file's name"},
          {["--check", "--git", "/srv/caf"], "usage:"},
          {["--gh"], "usage:"}
        ] do
      assert {out, 2} = System.cmd(login, args, stderr_to_stdout: true)
      assert out =~ why
    end
  end

  # F-153's new-3: `--check` says whether Claude Code's first-run onboarding was passed on the
  # account, as its `.claude.json` records it. A stand-in answers `claude auth status`.
  test "bin/caf-login --check names the onboarding passed or not", ctx do
    login = Path.join(@root, "bin/caf-login")
    claude = Path.join(ctx.dir, "claude-auth")
    File.write!(claude, "#!#{program!(:bash)}\necho \"auth: $*\"\n")
    File.chmod!(claude, 0o755)
    home = Path.join(ctx.dir, "login-home")
    env = [{"CAF_CLAUDE", claude}]

    assert {out, 1} =
             System.cmd(login, ["--check", home, "one"], env: env, stderr_to_stdout: true)

    assert out =~ "auth: auth status --text"
    assert out =~ "onboarding: not passed; run bin/caf-login #{home} one"

    dir = Path.join(home, "accounts/one/claude")
    File.mkdir_p!(dir)

    File.write!(
      Path.join(dir, ".claude.json"),
      ~s|{"theme": "dark", "hasCompletedOnboarding": true}|
    )

    assert {out, 0} =
             System.cmd(login, ["--check", home, "one"], env: env, stderr_to_stdout: true)

    assert out =~ "onboarding: passed"
  end

  # F-173's new-2: the login names the OS user as USER, whatever the shell had, as every held
  # launch does, so it writes the Keychain item those sessions read.
  test "bin/caf-login sets USER to the OS user", ctx do
    login = Path.join(@root, "bin/caf-login")
    claude = Path.join(ctx.dir, "claude-user")
    File.write!(claude, "#!#{program!(:bash)}\necho \"user: ${USER-unset}\"\n")
    File.chmod!(claude, 0o755)
    home = Path.join(ctx.dir, "user-home")
    {me, 0} = System.cmd(program!(:id), ["-un"])

    for user <- [{"USER", "someone-else"}, {"USER", nil}] do
      env = [{"CAF_CLAUDE", claude}, user]
      {out, _} = System.cmd(login, ["--check", home, "one"], env: env, stderr_to_stdout: true)
      assert out =~ "user: #{String.trim(me)}\n"
    end
  end

  # The script as a person runs it, in this VM's devenv environment, compiled for tests.
  defp script(config) do
    port =
      Port.open({:spawn_executable, Path.join(@root, "bin/caf-example")}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        args: [config],
        cd: @root,
        env: [{~c"MIX_ENV", ~c"test"}]
      ])

    {:os_pid, os_pid} = Port.info(port, :os_pid)
    {port, os_pid}
  end

  defp send_line(port, line), do: Port.command(port, line <> "\n")

  # Output comes as the VM writes it; each wait ends on the line it names. Its bound is the
  # silence allowed between two outputs. A new VM checks the build and boots the whole tree
  # before it prints, which a loaded host slowed past a fixed 45 s (F-666), so it grows with
  # the load.
  defp read_until(port, text, out \\ "") do
    receive do
      {^port, {:data, data}} ->
        out = out <> data
        if out =~ text, do: {:ok, out}, else: read_until(port, text, out)

      {^port, {:exit_status, status}} ->
        {:exited, status, out}
    after
      scaled(45_000) -> {:timeout, out}
    end
  end

  defp exited(port, out \\ "") do
    receive do
      {^port, {:data, data}} -> exited(port, out <> data)
      {^port, {:exit_status, status}} -> {:exit, status}
    after
      scaled(30_000) -> {:timeout, out}
    end
  end
end
