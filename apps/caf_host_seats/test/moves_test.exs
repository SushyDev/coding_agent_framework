defmodule CodingAgentFramework.HostSeats.MovesTest do
  # No remote machine: each host is a folder here, and its ssh a stand-in that drops ssh's own arguments
  # and runs the command. The git, the store and the links are real. No node is there: each link is unheard,
  # and what the node runs is what the test says.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost
  import ExUnit.CaptureLog

  alias CodingAgentFramework.{Host, HostSeats, Link, Programs, Store}
  alias CodingAgentFramework.HostSeats.Moves

  @brief "The brief that no log may hold."

  setup do
    dir = test_dir()
    on_exit(fn -> end_recorded(dir) end)
    repo = Path.join(dir, "repo")
    File.mkdir_p!(repo)
    git(repo, ["init", "-q", "-b", "main"])
    author = ["-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"]
    git(repo, author ++ ["commit", "-q", "--allow-empty", "-m", "one"])
    base = git(repo, ["rev-parse", "HEAD"])
    path = Path.join(dir, "store.db")
    {:ok, db} = HostSeats.open(path)
    c = %{dir: dir, repo: repo, base: base, path: path, db: db}
    hosts = for name <- ~w(mac box), into: %{}, do: {name, host(c, name)}
    {:ok, known} = Agent.start_link(fn -> hosts end)
    Map.put(c, :known, known)
  end

  defp host(c, name) do
    dir = Path.join(c.dir, name)
    pids = Path.join(dir, "pids")
    File.mkdir_p!(pids)

    # With a file `off` the host is not reached.
    ssh = Path.join(dir, "ssh")

    File.write!(ssh <> ".new", """
    #!#{program!(:bash)}
    : 2>/dev/null > "#{pids}/$$" || exit 0
    while :; do case $1 in -o) shift 2 ;; --) shift; break ;; *) break ;; esac; done
    shift
    [ -e "#{dir}/off" ] && exit 255
    exec #{program!(:sh)} -c "$*"
    """)

    File.chmod!(ssh <> ".new", 0o755)
    File.rename!(ssh <> ".new", ssh)
    {:ok, programs} = Programs.new(Host.ssh(name, ssh, name, program!(:kill)), programs().paths)
    project = %{name: "app", repo: c.repo, trunk: "main", remote: nil}
    at = %{local: programs(), host: programs, dir: Path.join(dir, "caf"), project: project}
    none = fn _db, _ -> {:ok, [], []} end
    calls = [apply: none, lost: none, passed: none, notify: fn _ -> :ok end]
    opts = [host: name, path: c.path, commit: "c1"] ++ calls
    link = start_supervised!(%{id: name, start: {Link, :start_link, [opts]}})
    %{cap: 9, node: "c1", quiet: false, link: link, projects: %{"app" => at}}
  end

  defp git(dir, args) do
    env = [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_NOSYSTEM", "1"}]
    {out, 0} = System.cmd(program!(:git), ["-C", dir | args], env: env, stderr_to_stdout: true)
    String.trim(out)
  end

  defp asked(c, agent, more \\ %{}) do
    work = %{
      "account" => "work",
      "model" => "opus",
      "permission_mode" => "auto",
      "viewer" => [200, 50],
      "first" => %{"uuid" => "m-" <> agent, "text" => @brief}
    }

    ask = %{project: "app", agent: agent, branch: "fix/" <> agent, host: "mac", base: c.base}
    ask = Map.merge(Map.merge(ask, %{parent: "main", work: work}), more)
    free = [cap: 9, taken: fn _, _ -> false end, holding: fn _, _ -> [] end]
    {:ok, row} = HostSeats.ask(c.db, ask, free)
    row.id
  end

  # A pass that nothing else begins again: `every:` is longer than any test.
  defp moves(c, more \\ []) do
    test = self()

    opts = [
      path: c.path,
      commit: "c1",
      every: 3_600_000,
      timeout: scaled(20_000),
      host: fn name -> Agent.get(c.known, &{:ok, Map.fetch!(&1, name)}) end,
      notify: &send(test, {:cue, &1})
    ]

    start_supervised!({Moves, Keyword.merge(opts, more)})
  end

  defp now(c, host, changes),
    do: Agent.update(c.known, &Map.update!(&1, host, fn h -> Map.merge(h, changes) end))

  defp changed(host, agent) do
    topic = "host_agents:" <> host
    assert_receive {:cue, %{topic: ^topic, ids: [^agent]}}, scaled(20_000)
  end

  defp orders(c, host),
    do:
      Store.query(c.db, "SELECT agent, kind FROM link_orders WHERE host = ?1 ORDER BY n", [host])

  defp tree(c, host, agent), do: Path.join([c.dir, host, "caf/worktrees/app", agent])

  test "a start that waits gets its worktree, and then its order", c do
    id = asked(c, "a")
    moves(c)
    changed("mac", "a")
    assert %{state: "ordered", seat: true, reason: nil} = HostSeats.get(c.db, id)
    assert orders(c, "mac") == [["a", "start"]]
    assert git(tree(c, "mac", "a"), ["rev-parse", "HEAD"]) == c.base
    assert git(tree(c, "mac", "a"), ["branch", "--show-current"]) == "fix/a"
  end

  test "nothing goes to a host for a start that could not be ordered", c do
    id = asked(c, "a")
    now(c, "mac", %{node: nil})
    moves = moves(c)

    for {changes, reason} <- [
          {%{node: nil}, ~s(["commit",null])},
          {%{node: "c0"}, ~s(["commit","c0"])},
          {%{node: "c1", quiet: true}, "quiet"},
          {%{quiet: false, projects: %{}}, ~s(["no_project","app"])}
        ] do
      now(c, "mac", changes)
      Moves.look(moves, "mac")
      changed("mac", "a")
      assert %{state: "waiting", reason: ^reason, prepared: false} = HostSeats.get(c.db, id)
    end

    refute File.exists?(Path.join(c.dir, "mac/caf"))
    assert orders(c, "mac") == []
  end

  test "Cap: the next start waits without a worktree until a seat is free", c do
    now(c, "mac", %{cap: 1})
    first = asked(c, "a")
    next = asked(c, "b")
    moves = moves(c)
    changed("mac", "a")
    changed("mac", "b")
    assert %{reason: ~s(["cap",1,["a"]]), prepared: false} = HostSeats.get(c.db, next)
    refute File.exists?(tree(c, "mac", "b"))

    Store.query(c.db, "UPDATE host_seats SET state = 'over', seat = 0 WHERE id = ?1", [first])
    Moves.look(moves, "mac")
    changed("mac", "b")
    assert %{state: "ordered"} = HostSeats.get(c.db, next)
  end

  test "a host that is off holds up its own starts alone, and they go on once it is back", c do
    File.write!(Path.join(c.dir, "mac/off"), "")
    id = asked(c, "a")
    asked(c, "b", %{host: "box"})
    moves = moves(c)
    changed("box", "b")
    changed("mac", "a")
    assert orders(c, "box") == [["b", "start"]]
    assert %{state: "waiting", reason: ~s(["checkout","unknown") <> _} = HostSeats.get(c.db, id)

    File.rm!(Path.join(c.dir, "mac/off"))
    Moves.look(moves, "mac")
    changed("mac", "a")
    assert orders(c, "mac") == [["a", "start"]]
  end

  test "a start that is stopped while its worktree is made gets no order", c do
    id = asked(c, "a")
    test = self()

    # Asked the second time, the worktree is there and the order is next.
    host = fn name ->
      if File.exists?(tree(c, name, "a")) do
        {:ok, _} = Store.transaction(c.db, fn -> {:ok, HostSeats.stop(c.db, id, :now)} end)
        send(test, :stopped)
      end

      Agent.get(c.known, &{:ok, Map.fetch!(&1, name)})
    end

    moves = moves(c, host: host)
    assert_receive :stopped, scaled(20_000)
    # The next start is ordered after that, so the pass of the first is over.
    asked(c, "b")
    Moves.look(moves, "mac")
    changed("mac", "b")
    assert orders(c, "mac") == [["b", "start"]]
    assert %{state: "over", prepared: true} = HostSeats.get(c.db, id)
    assert [%{id: ^id}] = HostSeats.owed(c.db)
  end

  test "a pass that crashes prints no brief, and the next one goes on", c do
    id = asked(c, "a")
    {:ok, crash} = Agent.start_link(fn -> true end)

    host = fn name ->
      if Agent.get_and_update(crash, &{&1, false}), do: raise("the host's reader broke")
      Agent.get(c.known, &{:ok, Map.fetch!(&1, name)})
    end

    log =
      capture_log(fn ->
        moves = moves(c, host: host)
        Moves.look(moves, "mac")
        changed("mac", "a")
        refute inspect(:sys.get_state(moves), limit: :infinity) =~ @brief
      end)

    assert log =~ "the pass of mac ended early"
    assert log =~ "the host's reader broke"
    refute log =~ @brief
    assert %{state: "ordered"} = HostSeats.get(c.db, id)
  end
end
