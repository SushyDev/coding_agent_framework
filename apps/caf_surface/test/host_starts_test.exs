defmodule CodingAgentFramework.HostStartsTest do
  # F-891, unit 7f: what an instance knows of a host when an agent is to start there.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Host, HostStarts, Link, Logins, Store}

  setup do
    %{dir: test_dir()}
  end

  # Answers the question of `Scheduler.open/4` with what it was given.
  defmodule Answers do
    use GenServer

    def init(answer), do: {:ok, answer}
    def handle_call({:open, _host, 0}, _from, answer), do: {:reply, answer, answer}
  end

  defp scheduler(answer),
    do: start_supervised!(%{id: make_ref(), start: {GenServer, :start_link, [Answers, answer]}})

  defp git(dir, args) do
    env = [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_NOSYSTEM", "1"}]
    {out, 0} = System.cmd(program!(:git), ["-C", dir | args], env: env, stderr_to_stdout: true)
    String.trim(out)
  end

  defp commit(repo, words) do
    author = ["-c", "user.name=t", "-c", "user.email=t@t"]
    git(repo, author ++ ["commit", "-q", "--allow-empty", "-m", words])
    git(repo, ["rev-parse", "HEAD"])
  end

  # An instance's config with one project, whose checkout is a clone of `origin`.
  defp config(dir) do
    origin = Path.join(dir, "app.git")
    File.mkdir_p!(origin)
    git(origin, ["init", "-q", "-b", "main"])
    first = commit(origin, "first")
    home = Path.join(dir, "home")
    checkout = Path.join(home, "checkouts/app")
    File.mkdir_p!(Path.dirname(checkout))
    git(dir, ["clone", "-q", origin, checkout])

    app = %{origin: origin, trunk: "main", setup: [], setup_timeout: scaled(1_000), env: %{}}
    host = Host.ssh("mac", "/nonexistent/ssh", "caf@mac", program!(:kill))
    mac = %{host: host, dir: "/srv/fw", node: %{home: "/srv/node", cap: 2}, lend: ["work"]}
    hosts = %{"mac" => mac, "box" => Map.take(mac, [:host, :dir])}

    c = %{home: home, projects: %{"app" => app}, hosts: hosts, viewer: {200, 50}}
    {Map.put(c, :permission_modes, %{}), origin, first}
  end

  test "a host is closed by what the Scheduler answers for this moment, also by no answer" do
    for {answer, closed} <- [
          {:ok, nil},
          {{:refused, {:held, "power off"}}, {:held, "power off"}},
          {{:refused, {:quiet, 9_000}}, {:quiet, 9_000}},
          {{:refused, {:quiet, nil}}, {:quiet, nil}},
          {{:refused, {:unknown_host, "mac"}}, {:unknown, {:unknown_host, "mac"}}},
          {{:unknown, :busy}, {:unknown, :busy}}
        ],
        do: assert(HostStarts.closed(scheduler(answer), "mac") == closed)

    assert HostStarts.closed(nil, "mac") == {:unknown, :no_scheduler}
  end

  test "a start is answered from the config, the hosts' logins and the Scheduler", ctx do
    {c, _origin, _first} = config(ctx.dir)
    {:ok, db} = Logins.Table.open(Path.join(ctx.dir, "caf.db"))
    open = scheduler(:ok)
    ask = &HostStarts.asked(c, db, open, &1)
    assert {:ok, %{logged_in: []} = mac} = ask.("mac")
    own = %{cap: 2, lend: ["work"], closed: nil, permission_mode: "manual", viewer: {200, 50}}
    assert Map.delete(mac, :logged_in) == own

    for {host, account, state} <- [
          {"mac", "work", "logged_in"},
          {"mac", "other", "expired"},
          {"pi", "third", "logged_in"}
        ] do
      sql = "INSERT INTO host_logins (host, account, state, n) VALUES (?1, ?2, ?3, 1)"
      Store.query(db, sql, [host, account, state])
    end

    assert {:ok, %{logged_in: ["work"]}} = ask.("mac")
    assert ask.("box") == {:refused, {:no_node, "box"}}
    assert ask.(nil) == {:refused, {:no_node, nil}}
    night = scheduler({:refused, {:quiet, 9_000}})
    assert {:ok, %{closed: {:quiet, 9_000}}} = HostStarts.asked(c, db, night, "mac")
    capless = put_in(c.hosts["mac"].node, %{home: "/srv/node"})
    assert {:ok, %{cap: nil}} = HostStarts.asked(capless, db, open, "mac")
  end

  test "a branch begins at the remote's trunk as it is now, and a fetch that fails says so",
       ctx do
    {c, origin, first} = config(ctx.dir)
    reaper = start_supervised!({CodingAgentFramework.Shell.Reaper, programs: programs()})
    base = &HostStarts.base(&1, programs(), reaper, &2)
    assert base.(c, "app") == {:ok, first}
    second = commit(origin, "second")
    assert base.(c, "app") == {:ok, second}
    assert base.(c, "none") == {:refused, {:no_project, "none"}}
    File.rename!(origin, origin <> ".away")
    assert {:refused, {:git, :fetch, status, words}} = base.(c, "app")
    assert status != 0 and is_binary(words)
  end

  test "a host that is not heard runs no commit, and one with no cap takes none", ctx do
    {c, _origin, _first} = config(ctx.dir)
    path = Path.join(ctx.dir, "caf.db")
    none = fn _db, _ -> {:ok, [], []} end
    calls = [apply: none, lost: none, passed: none, notify: fn _ -> :ok end]
    opts = [host: "mac", path: path, commit: "c1"] ++ calls
    link = start_supervised!(%{id: Link, start: {Link, :start_link, [opts]}})
    there = fn "mac" -> {:ok, %{programs: programs()}} end
    parts = %{link: fn "mac" -> {:ok, link} end, reach: there, local: programs()}

    assert {:ok, %{cap: 2, node: nil, link: ^link, projects: projects}} =
             HostStarts.now(c, parts, "mac")

    repo = Path.join(c.home, "checkouts/app")

    assert %{"app" => %{dir: "/srv/node", project: %{name: "app", repo: ^repo, trunk: "main"}}} =
             projects

    # A node that the link does not agree with told its commit too, and is given no order.
    say = fn era ->
      :ok = Link.connect(link, self())
      hello = %{v: 1, commit: "c1", node: "n", era: era, stored: 0, written: 0, dropped: 0}
      send(link, {:link_in, self(), Link.Wire.encode({:hello, hello})})
      {:ok, %{node: commit}} = HostStarts.now(c, parts, "mac")
      {:ok, %{state: state}} = Link.status(link)
      {state, commit}
    end

    assert {{:ahead, _}, nil} = say.(1)
    assert say.(0) == {:up, "c1"}
    assert {:ok, %{runs_with: nil}} = HostStarts.now(c, parts, "mac")

    capless = put_in(c.hosts["mac"].node, %{home: "/srv/node"})
    assert {:ok, %{cap: 0}} = HostStarts.now(capless, parts, "mac")
    off = %{parts | reach: fn "mac" -> {:refused, {:old_git, "mac", "git version 2.39.5"}} end}
    assert HostStarts.now(c, off, "mac") == {:refused, {:old_git, "mac", "git version 2.39.5"}}
    assert HostStarts.now(c, parts, "box") == {:refused, {:no_node, "box"}}
  end
end
