defmodule CodingAgentFramework.HostSeats.MovesTest do
  # No remote machine: each host is a folder here, and its ssh a stand-in that drops ssh's own arguments
  # and runs the command. The git, the store and the links are real. No node is there: each link is unheard,
  # and what the node runs is what the test says.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost
  import CodingAgentFramework.TestLog

  alias CodingAgentFramework.{Host, HostSeats, Link, Programs, Store, Watch}
  alias CodingAgentFramework.HostGit.Starts
  alias CodingAgentFramework.HostSeats.{Acts, Commits, Moves, Removals}

  @brief "The brief that no log may hold."

  # A link that dies between the commit of a write and its answer, or before the commit.
  defmodule Dies do
    use GenServer

    @impl true
    def init({path, when_}) do
      {:ok, db} = HostSeats.open(path)
      {:ok, {db, when_}}
    end

    @impl true
    def handle_call({_asked, {:write, fun}}, _from, {db, :after_commit} = s) do
      Store.transaction(db, fn -> fun.(db) end)
      {:stop, :shutdown, s}
    end

    # The reason holds what a crash's reason may: a reference, and the order.
    def handle_call({_asked, {:write, fun}}, _from, {db, :before_commit} = s) do
      Store.transaction(db, fn -> throw({:order, fun.(db)}) end)
    catch
      {:order, order} -> {:stop, {:shutdown, {make_ref(), order}}, s}
    end
  end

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
    watch = start_supervised!({Watch, db: path <> ".watch", remedies: Watch.default_remedies()})
    Map.merge(c, %{known: known, watch: watch})
  end

  defp committed(tree, words) do
    author = ["-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"]
    git(tree, author ++ ["commit", "-q", "--allow-empty", "-m", words])
    git(tree, ["rev-parse", "HEAD"])
  end

  defp host(c, name) do
    dir = Path.join(c.dir, name)
    pids = Path.join(dir, "pids")
    File.mkdir_p!(pids)

    # With a file `off` the host is not reached, and each try says so in other words.
    ssh = Path.join(dir, "ssh")

    File.write!(ssh <> ".new", """
    #!#{program!(:bash)}
    : 2>/dev/null > "#{pids}/$$" || exit 0
    while :; do case $1 in -o) shift 2 ;; --) shift; break ;; *) break ;; esac; done
    shift
    if [ -e "#{dir}/off" ]; then printf '%0600d\\377 pid %s' 0 "$$"; exit 255; fi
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
    %{cap: 9, node: "c1", runs_with: nil, closed: nil, link: link, projects: %{"app" => at}}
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
      runs_with: "3-aa",
      every: 3_600_000,
      watch: c.watch,
      timeout: scaled(20_000),
      first: fn row -> %{"uuid" => "go-on-" <> row.agent, "text" => "Go on."} end,
      host: fn name -> Agent.get(c.known, &{:ok, Map.fetch!(&1, name)}) end,
      closed: fn name -> Agent.get(c.known, & &1[name].closed) end,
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
          {%{node: "c1", runs_with: "3-bb"}, ~s(["runs_with","3-bb","3-aa"])},
          {%{runs_with: nil, closed: {:quiet, 9_000}}, ~s(["quiet",9000])},
          {%{closed: {:held, "power off"}}, ~s(["held","power off"])},
          {%{closed: {:unknown, :no_answer}}, ~s(["open","unknown","no_answer"])},
          {%{closed: nil, projects: %{}}, ~s(["no_project","app"])}
        ] do
      now(c, "mac", changes)
      Moves.look(moves, "mac")
      changed("mac", "a")
      assert %{state: "waiting", reason: ^reason, prepared: false} = HostSeats.get(c.db, id)
    end

    refute File.exists?(Path.join(c.dir, "mac/caf"))
    assert orders(c, "mac") == []
  end

  test "a start and a resume go to a node of another commit that runs with the same", c do
    now(c, "mac", %{node: "c0", runs_with: "3-aa"})
    {id, moves} = gone(c)
    Moves.look(moves, "mac")
    changed("mac", "a")
    assert %{state: "ordered", resumed: true} = HostSeats.get(c.db, id)
    assert [%{"commit" => "3-aa"}, %{"commit" => "3-aa"}] = bodies(c)
  end

  test "a start goes on once its host is released, at the cue of that", c do
    now(c, "mac", %{closed: {:held, "power off"}})
    id = asked(c, "a")
    moves = moves(c)
    changed("mac", "a")
    assert %{state: "waiting"} = HostSeats.get(c.db, id)
    now(c, "mac", %{closed: nil})
    %{topics: ["scheduler"], cue: cue} = Moves.reads()
    # Most cues of the Scheduler name no host.
    cue.(moves, %{topic: "scheduler:ws", ids: [1]})
    cue.(moves, %{topic: "scheduler:ws", host: "mac", ids: []})
    changed("mac", "a")
    assert %{state: "ordered", reason: nil} = HostSeats.get(c.db, id)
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

  defp idle(moves) do
    {:ok, _} =
      await(fn ->
        if state_of(moves).busy == %{}, do: {:ok, :idle}, else: {:not_yet, :busy}
      end)
  end

  test "a step that fails in other words each time is one reason, and has a bound", c do
    File.write!(Path.join(c.dir, "mac/off"), "")
    id = asked(c, "a")
    moves = moves(c)
    changed("mac", "a")
    idle(moves)
    first = HostSeats.get(c.db, id)
    assert ["checkout", "unknown", ["no_answer", 255, words]] = JSON.decode!(first.reason)
    assert String.length(words) == 500
    assert words =~ ~r/pid \d+\z/

    Moves.look(moves, "mac")
    idle(moves)
    again = HostSeats.get(c.db, id)
    assert again.reason != first.reason
    assert again.since == first.since
    refute_received {:cue, %{ids: _}}
  end

  test "a store that is held delays a start, and ends nothing", c do
    id = asked(c, "a")
    test = self()

    host = fn name ->
      send(test, :asked)
      Agent.get(c.known, &{:ok, Map.fetch!(&1, name)})
    end

    {:ok, held} = Store.hold(c.path)

    log =
      capture_log(fn ->
        moves = moves(c, host: host, every: 100)
        # The second try begins once the first met the held store.
        for _ <- 1..2, do: assert_receive(:asked, scaled(20_000))
        assert Process.alive?(moves)
        :ok = Store.let_go(held)
        changed("mac", "a")
      end)

    assert log =~ "the start of a on mac: not now"
    refute log =~ "ended early"
    assert %{state: "ordered"} = HostSeats.get(c.db, id)
  end

  test "a store that can't be opened yet leaves the process alive, and its starts owed", c do
    path = Path.join(c.dir, "later/store.db")
    now(c, "mac", %{closed: {:quiet, nil}})

    log =
      capture_log(fn ->
        moves = moves(c, path: path, every: 50)
        :erlang.trace(moves, true, [:receive])

        for _ <- 1..2,
            do: assert_receive({:trace, ^moves, :receive, {_, {:hosts, []}}}, scaled(20_000))

        :erlang.trace(moves, false, [:receive])
        File.mkdir_p!(Path.dirname(path))
        {:ok, db} = HostSeats.open(path)
        asked(%{c | db: db}, "a")
        changed("mac", "a")
        assert Process.alive?(moves)
      end)

    assert log =~ "the starts that wait: not now"
  end

  test "an order whose answer is lost still sends its cue", c do
    id = asked(c, "a")
    {:ok, link} = GenServer.start(__MODULE__.Dies, {c.path, :after_commit})
    now(c, "mac", %{link: link})
    moves(c)
    changed("mac", "a")
    assert %{state: "ordered", reason: nil} = HostSeats.get(c.db, id)
  end

  test "a link that crashes at the order leaves the start waiting, and none of the order in its row",
       c do
    id = asked(c, "a")
    {:ok, link} = GenServer.start(__MODULE__.Dies, {c.path, :before_commit})
    now(c, "mac", %{link: link})
    moves(c)
    changed("mac", "a")
    assert %{state: "waiting", reason: reason} = HostSeats.get(c.db, id)
    assert reason == ~s(["order","unknown","exit"])
  end

  # What the node of `mac` tells of the first start of "a".
  defp fact(c, kind, body, order \\ nil) do
    fact = %{n: 1, agent: "a", kind: kind, fence: 1, body: body, order: order}

    {:ok, [], _} =
      Store.transaction(c.db, fn -> HostSeats.apply_fact(c.db, "ws", "mac", fact) end)
  end

  # A run that was ordered, told its session and its head, and is gone.
  defp gone(c) do
    id = asked(c, "a")
    moves = moves(c)
    changed("mac", "a")
    idle(moves)
    fact(c, "agent", %{"status" => "running", "run" => "5f:1:1", "session" => "s1"})
    fact(c, "gone", %{"exited" => []})
    {:ok, _} = Store.transaction(c.db, fn -> Starts.told(c.db, id, c.base) end)
    assert %{state: "waiting", resumed: true, seat: true} = HostSeats.get(c.db, id)
    {id, moves}
  end

  defp bodies(c) do
    rows = Store.query(c.db, "SELECT body FROM link_orders WHERE host = 'mac' ORDER BY n", [])
    for [body] <- rows, do: JSON.decode!(body)
  end

  test "Again: a run that is gone goes on in its tree, once the host marked the new use", c do
    {id, moves} = gone(c)
    File.write!(Path.join(tree(c, "mac", "a"), "work.txt"), "not committed")
    Moves.look(moves, "mac")
    changed("mac", "a")
    assert %{state: "ordered", seat: true} = HostSeats.get(c.db, id)
    assert %{use: 2, again: "ordered", ended: ended} = Starts.get(c.db, id)
    assert ended == c.base
    assert [_first, %{"resume" => "s1", "first" => first}] = bodies(c)
    assert first == %{"uuid" => "go-on-a", "text" => "Go on."}
    assert File.read!(Path.join(tree(c, "mac", "a"), "work.txt")) == "not committed"

    mark =
      git(Path.join(c.dir, "mac/caf/checkouts/app.git"), [
        "cat-file",
        "-p",
        "refs/caf/starts/#{id}/use"
      ])

    assert mark == "2"
  end

  test "StartUnmarked: a resume is not ordered while the host does not answer its mark", c do
    {id, moves} = gone(c)
    File.write!(Path.join(c.dir, "mac/off"), "")
    Moves.look(moves, "mac")
    changed("mac", "a")
    idle(moves)
    assert %{state: "waiting", reason: ~s(["mark","unknown") <> _} = HostSeats.get(c.db, id)
    assert length(bodies(c)) == 1

    # The same number is asked again.
    File.rm!(Path.join(c.dir, "mac/off"))
    Moves.look(moves, "mac")
    idle(moves)
    assert %{state: "ordered"} = HostSeats.get(c.db, id)
    assert %{use: 2} = Starts.get(c.db, id)
  end

  test "a resume waits for the node's commit, and gets no number meanwhile", c do
    {id, moves} = gone(c)
    now(c, "mac", %{node: "c0"})
    Moves.look(moves, "mac")
    changed("mac", "a")
    assert %{state: "waiting", seat: true, reason: ~s(["commit","c0"])} = HostSeats.get(c.db, id)
    assert %{use: 1, again: nil} = Starts.get(c.db, id)
  end

  test "a crash after the host said that the tree is gone is made up for by the next pass", c do
    {id, moves} = gone(c)
    {:ok, %{use: use}} = Starts.again(c.db, id)
    {:ok, _} = Starts.marked(c.db, id, {use, :gone})
    assert %{state: "waiting"} = HostSeats.get(c.db, id)
    Moves.look(moves, "mac")
    changed("mac", "a")
    assert %{state: "over", reason: "tree_gone"} = HostSeats.get(c.db, id)
  end

  test "a resume whose tree is gone is over, and keeps the end it had", c do
    {id, moves} = gone(c)
    checkout = Path.join(c.dir, "mac/caf/checkouts/app.git")
    git(checkout, ["update-ref", "refs/caf/starts/#{id}/gone", c.base])
    Moves.look(moves, "mac")
    changed("mac", "a")
    assert %{state: "over", seat: false, reason: "tree_gone"} = HostSeats.get(c.db, id)
    assert %{ended: ended, again: nil, removal: "gone"} = Starts.get(c.db, id)
    assert ended == c.base
    assert length(bodies(c)) == 1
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
    # No agent ran there, so its end is known, and what was made for it goes.
    idle(moves)
    assert %{holds: false, removal: "gone"} = Starts.get(c.db, id)
    refute File.exists?(tree(c, "mac", "a"))
  end

  # A run that began, by its order's outcome.
  defp runs(c) do
    id = asked(c, "a")
    moves = moves(c)
    changed("mac", "a")
    idle(moves)
    fact(c, "done", %{"reason" => nil}, %{n: 1, agent: "a", kind: "start", fence: 1})
    {id, moves}
  end

  defp commit(c, words) do
    author = ["-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"]
    git(tree(c, "mac", "a"), author ++ ["commit", "-q", "--allow-empty", "-m", words])
    git(tree(c, "mac", "a"), ["rev-parse", "HEAD"])
  end

  defp turn(c, n), do: fact(c, "turn", %{"id" => "t#{n}", "turn" => n, "messages" => []})
  defp head(c, commit), do: fact(c, "head", %{"run" => "5f:1:1", "commit" => commit})

  defp ends(c) do
    fact(c, "done", %{"reason" => nil}, %{n: 2, agent: "a", kind: "end", fence: 1})
  end

  # One whole pass.
  defp pass(moves) do
    Moves.look(moves, "mac")
    idle(moves)
  end

  defp stuck(c, id), do: JSON.decode!(HostSeats.get(c.db, id).stuck || "null")

  test "what an agent committed is fetched once its turn ended, and nothing else is done", c do
    {id, moves} = runs(c)
    tip = commit(c, "two")
    pass(moves)
    assert %{got: nil} = Starts.get(c.db, id)
    turn(c, 1)
    # Neither a hold nor another build of the node holds it up.
    now(c, "mac", %{closed: {:held, "power off"}, node: "c0"})
    pass(moves)
    assert %{got: ^tip, ended: nil, holds: true, removal: nil} = Starts.get(c.db, id)
    assert git(c.repo, ["cat-file", "-t", tip]) == "commit"
    assert HostSeats.due(c.db) == []
    assert %{state: "ordered"} = HostSeats.get(c.db, id)
  end

  test "Fetch, Release, Removes: an end is fetched, its branch is free and its tree goes", c do
    {id, moves} = runs(c)
    tip = commit(c, "two")
    head(c, tip)
    pass(moves)
    # Its end is here, and it is not over.
    assert %{got: ^tip, holds: true, removal: nil} = Starts.get(c.db, id)
    ends(c)
    pass(moves)
    assert %{ended: ^tip, holds: false, removal: "gone"} = Starts.get(c.db, id)
    refute File.exists?(tree(c, "mac", "a"))
    assert HostSeats.due(c.db) == []
    assert stuck(c, id) == nil
  end

  test "a host that is off keeps the end owed, and it is fetched once the host is back", c do
    {id, moves} = runs(c)
    tip = commit(c, "two")
    head(c, tip)
    ends(c)
    off = Path.join(c.dir, "mac/off")
    File.write!(off, "")
    pass(moves)
    assert ["fetch", "unknown", _] = stuck(c, id)
    assert %{got: nil, holds: true, removal: nil} = Starts.get(c.db, id)
    File.rm!(off)
    pass(moves)
    assert %{got: ^tip, holds: false, removal: "gone"} = Starts.get(c.db, id)
    assert stuck(c, id) == nil
  end

  test "a removal that got no answer is asked again", c do
    {id, moves} = runs(c)
    head(c, commit(c, "two"))
    pass(moves)
    ends(c)
    off = Path.join(c.dir, "mac/off")
    File.write!(off, "")
    pass(moves)
    # The branch needs no host to be free.
    assert %{holds: false, removal: "asked"} = Starts.get(c.db, id)
    assert ["remove", "unknown", _] = stuck(c, id)
    File.rm!(off)
    pass(moves)
    assert %{removal: "gone"} = Starts.get(c.db, id)
  end

  test "a tree with work that is not committed stays, for a person", c do
    {id, moves} = runs(c)
    head(c, commit(c, "two"))
    work = Path.join(tree(c, "mac", "a"), "work.txt")
    File.write!(work, "not committed")
    ends(c)
    pass(moves)
    assert %{holds: false, removal: "refused"} = Starts.get(c.db, id)
    assert ["kept", ["dirty", %{"count" => 1}]] = stuck(c, id)
    assert File.read!(work) == "not committed"
    assert HostSeats.due(c.db) == []
  end

  test "a branch that is not at the commit its end told stays as it is, and is not asked again",
       c do
    {id, moves} = runs(c)
    told = commit(c, "two")
    tip = commit(c, "three")
    head(c, told)
    ends(c)
    pass(moves)
    assert %{ended: ^told, got: ^tip, holds: true, removal: nil} = Starts.get(c.db, id)
    assert stuck(c, id) == ["moved", told, tip]
    assert HostSeats.due(c.db) == []
  end

  # A run whose branch is not at its end any more, and has no other way to it if `rewrite?`.
  defp moved(c, rewrite?) do
    {id, moves} = runs(c)
    told = commit(c, "two")
    if rewrite?, do: git(tree(c, "mac", "a"), ["reset", "-q", "--hard", c.base])
    tip = commit(c, "three")
    head(c, told)
    ends(c)
    pass(moves)
    assert stuck(c, id) == ["moved", told, tip]
    {id, moves, told, tip}
  end

  defp choose(c, id, choice) do
    at = Agent.get(c.known, & &1["mac"].projects["app"])
    test = self()
    opts = [timeout: scaled(20_000), notify: &send(test, {:act, &1})]
    Acts.choose(c.db, at, id, choice, opts)
  end

  defp kept(c, id, which, commit) do
    ref = "refs/caf/kept/mac/#{id}/#{which}/#{commit}"
    git(c.repo, ["for-each-ref", "--format=%(objectname)", ref]) == commit
  end

  defp tell(test \\ self()), do: &send(test, {:act, &1})

  test "Choose: the told commit of a rewritten branch is the end, and the fetched one is kept",
       c do
    {id, moves, told, tip} = moved(c, true)
    # No branch of the host has it, and it was not fetched.
    choice = %{told: told, fetched: tip, take: told}
    assert choose(c, id, choice) == {:ok, %{end: told, other: tip, without: 1}}
    assert_received {:act, %{topic: "host_agents:mac", ids: ["a"]}}
    assert kept(c, id, "told", told)
    assert kept(c, id, "fetched", tip)
    assert %{ended: ^told, got: ^told, tip: ^tip} = Starts.get(c.db, id)
    pass(moves)
    assert %{holds: false, removal: "gone"} = Starts.get(c.db, id)
    assert stuck(c, id) == nil
    refute File.exists?(tree(c, "mac", "a"))
    assert kept(c, id, "fetched", tip)
    assert choose(c, id, choice) == {:refused, :not_stuck}
  end

  test "Choose: the fetched commit is the end, and the told one is kept", c do
    {id, moves, told, tip} = moved(c, true)
    choice = %{told: told, fetched: tip, take: tip}
    assert choose(c, id, choice) == {:ok, %{end: tip, other: told, without: 1}}
    pass(moves)
    assert %{ended: ^tip, got: ^tip, removal: "gone"} = Starts.get(c.db, id)
    assert kept(c, id, "told", told)
  end

  test "Choose: only what a person was shown is taken, and by its name", c do
    {id, _moves, told, tip} = moved(c, false)
    choice = %{told: told, fetched: tip, take: c.base}
    assert choose(c, id, choice) == {:refused, {:not_offered, c.base}}
    old = %{told: told, fetched: c.base, take: told}
    assert choose(c, id, old) == {:refused, :changed}
    assert choose(c, id + 1, %{choice | take: told}) == {:refused, {:no_start, id + 1}}
    refute kept(c, id, "told", told)
    # All that the end has is in the fetched commit too.
    assert choose(c, id, %{choice | take: tip}) == {:ok, %{end: tip, other: told, without: 0}}
  end

  test "Choose: a host that does not answer changes nothing, and one without the commit says so",
       c do
    {id, _moves, told, tip} = moved(c, true)
    choice = %{told: told, fetched: tip, take: told}
    off = Path.join(c.dir, "mac/off")
    File.write!(off, "")
    assert {:unknown, _} = choose(c, id, choice)
    File.rm!(off)
    host = Path.join(c.dir, "mac/caf/checkouts/app.git")
    git(host, ["reflog", "expire", "--expire=now", "--all"])
    git(tree(c, "mac", "a"), ["reflog", "expire", "--expire=now", "--all"])
    git(tree(c, "mac", "a"), ["update-ref", "-d", "ORIG_HEAD"])
    git(host, ["prune", "--expire=now"])
    assert choose(c, id, choice) == {:refused, {:not_here, told}}
    assert stuck(c, id) == ["moved", told, tip]
    assert %{ended: ^told, got: ^tip} = Starts.get(c.db, id)
  end

  test "a choice stays when the host is asked again and has nothing new", c do
    {id, moves, told, tip} = moved(c, false)
    work = Path.join(tree(c, "mac", "a"), "work.txt")
    File.write!(work, "not committed")
    assert {:ok, _} = choose(c, id, %{told: told, fetched: tip, take: told})
    pass(moves)
    assert ["kept", ["dirty", _]] = stuck(c, id)
    File.rm!(work)
    assert {:ok, %{stuck: nil}} = Acts.ask_again(c.db, id, tell())
    assert_received {:act, %{topic: "host_agents:mac", ids: ["a"]}}
    pass(moves)
    assert %{ended: ^told, got: ^told, removal: "gone"} = Starts.get(c.db, id)
    assert Acts.ask_again(c.db, id, tell()) == {:refused, :not_stuck}
  end

  test "a kept tree whose branch moved is fetched before it is asked for again", c do
    {id, moves} = runs(c)
    told = commit(c, "two")
    head(c, told)
    work = Path.join(tree(c, "mac", "a"), "work.txt")
    File.write!(work, "not committed")
    ends(c)
    pass(moves)
    assert ["kept", _] = stuck(c, id)
    File.rm!(work)
    tip = commit(c, "three")
    assert {:ok, _} = Acts.ask_again(c.db, id, tell())
    pass(moves)
    # Nothing is removed that a person did not decide on.
    assert stuck(c, id) == ["moved", told, tip]
    assert File.exists?(tree(c, "mac", "a"))
  end

  test "a give-up tells the host's page itself", c do
    {id, _moves} = runs(c)
    %{link: link} = Agent.get(c.known, & &1["mac"])
    assert {:ok, [_ends]} = Acts.give_up(c.db, link, id, tell())
    assert_received {:act, %{topic: "host_agents:mac", ids: ["a"]}}
    assert %{state: "given_up"} = HostSeats.get(c.db, id)
    assert {:refused, {:no_start, _}} = Acts.give_up(c.db, link, id + 1, tell())
    refute_received {:act, _}
  end

  test "a stop says whether its end goes out, and why the one before came to nothing", c do
    {id, _moves} = runs(c)
    %{link: link} = Agent.get(c.known, & &1["mac"])
    stop = fn -> Acts.stop(link, id, :after_messages, tell()) end

    assert stop.() == {:ok, %{end: :ordered, earlier: nil}}
    assert_received {:act, %{topic: "host_agents:mac", ids: ["a"]}}
    assert stop.() == {:ok, %{end: :on_its_way, earlier: nil}}

    Store.update(c.db, "host_seats", id, doubt: JSON.encode!(["left", 3, "not_dead"]))
    assert stop.() == {:ok, %{end: :ordered, earlier: ["left", 3, "not_dead"]}}
    assert stop.() == {:ok, %{end: :on_its_way, earlier: nil}}

    Store.update(c.db, "host_seats", id, lost: 1)
    assert stop.() == {:ok, %{end: :lost, earlier: nil}}
    Store.update(c.db, "host_seats", id, state: "over")
    assert stop.() == {:ok, %{end: :over, earlier: nil}}
    assert {:refused, {:no_start, _}} = Acts.stop(link, id + 1, :now, tell())
  end

  test "a give-up with no answer from the link tells the page only of a start that is there", c do
    {id, _moves} = runs(c)
    # A link that ends at the call, so nobody knows what it wrote.
    ends = fn -> spawn(fn -> receive(do: (_ -> :ok)) end) end
    assert {:unknown, _} = Acts.give_up(c.db, ends.(), id, tell())
    assert_received {:act, %{topic: "host_agents:mac", ids: ["a"]}}
    assert {:unknown, _} = Acts.give_up(c.db, ends.(), id + 1, tell())
    refute_received {:act, _}
  end

  test "what waits for a person is in the Watch, and passes once it is settled", c do
    {id, moves} = runs(c)
    tip = commit(c, "two")

    fact(c, "head", %{
      "run" => "5f:1:1",
      "held" => [%{"pid" => 7, "name" => "beam"}],
      "since" => 5
    })

    signs(moves)
    assert {:ok, [row]} = Watch.read(c.watch, status: "open")
    assert %{kind: "host_head_held", target: "a", since: 5} = row
    assert %{"start" => ^id, "host" => "mac", "why" => why} = JSON.decode!(row.evidence)
    assert why == %{"held" => [%{"pid" => 7, "name" => "beam"}], "since" => 5}
    head(c, tip)
    signs(moves)
    assert {:ok, [%{kind: "host_head_held", status: "passed"}]} = Watch.read(c.watch)
  end

  # Writes the symptoms once, as each `every:` does.
  defp signs(moves) do
    signed(moves)
    send(moves, :all)
    signed(moves)
  end

  defp signed(moves) do
    {:ok, _} =
      await(fn ->
        if state_of(moves).signs, do: {:not_yet, :busy}, else: {:ok, :signed}
      end)
  end

  test "a Watch that is not there is one line, and holds no start up", c do
    :ok = stop_supervised(Watch)
    asked(c, "a")

    log =
      capture_log(fn ->
        moves = moves(c)
        changed("mac", "a")
        signed(moves)
      end)

    assert log =~ "the symptoms: not now, and tried again: :no_watch"
    assert [["a", "start"]] = orders(c, "mac")
  end

  # A person says that nothing of the agent runs on the host.
  defp word(c, id) do
    {:ok, _} = HostSeats.word(c.db, id)
    assert %{ended: nil, awaits: true} = Starts.get(c.db, id)
  end

  test "Says: a word gets its fetch, also when what it finds was fetched before", c do
    {id, moves} = runs(c)
    tip = commit(c, "two")
    turn(c, 1)
    pass(moves)
    assert %{got: ^tip, ended: nil} = Starts.get(c.db, id)
    {:ok, _, _} = Store.transaction(c.db, fn -> HostSeats.lost(c.db, "mac", []) end)
    word(c, id)
    pass(moves)
    assert %{ended: ^tip, awaits: false, holds: false, removal: "gone"} = Starts.get(c.db, id)
  end

  test "a branch that is lost after a word is a line for a person, and a new word asks again",
       c do
    {id, moves} = runs(c)
    tip = commit(c, "two")
    {:ok, _, _} = Store.transaction(c.db, fn -> HostSeats.lost(c.db, "mac", []) end)
    tree = tree(c, "mac", "a")
    git(tree, ["checkout", "-q", "--detach"])
    git(tree, ["branch", "-q", "-D", "fix/a"])
    word(c, id)
    pass(moves)
    assert ["lost", ["no_branch", "fix/a"]] = stuck(c, id)
    assert %{ended: nil, awaits: true, lost: true, holds: true} = Starts.get(c.db, id)
    assert HostSeats.due(c.db) == []

    git(tree, ["checkout", "-q", "-b", "fix/a"])
    word(c, id)
    pass(moves)
    assert %{ended: ^tip, lost: false, removal: "gone"} = Starts.get(c.db, id)
  end

  defp removed(c) do
    %{link: link} = Agent.get(c.known, & &1["mac"])
    {:ok, closes} = Removals.shown(c.db, link, "mac")
    counts = Map.new(closes, fn {kind, items} -> {kind, length(items)} end)
    {:ok, _} = Removals.remove(link, "mac", counts: counts, who: "sam", calls: fn _, _ -> [] end)
  end

  test "a removed host is not called, and what is on it stays there", c do
    {id, moves} = runs(c)
    head(c, commit(c, "two"))
    ends(c)
    removed(c)
    # Each call of the host would be made with this.
    now(c, "mac", %{projects: %{}})
    pass(moves)
    assert %{got: nil, holds: true, removal: nil} = Starts.get(c.db, id)
    assert HostSeats.get(c.db, id).stuck == nil
    {:ok, _} = Removals.give_up(c.db, id)
    pass(moves)
    assert File.exists?(tree(c, "mac", "a"))
  end

  test "a host that is removed while a worktree is made there gets no order", c do
    id = asked(c, "a")
    test = self()

    host = fn name ->
      if File.exists?(tree(c, name, "a")) and Removals.at(c.db, name) == nil do
        removed(c)
        send(test, :removed)
      end

      Agent.get(c.known, &{:ok, Map.fetch!(&1, name)})
    end

    moves = moves(c, host: host)
    assert_receive :removed, scaled(20_000)
    idle(moves)
    assert orders(c, "mac") == []
    assert %{state: "over", reason: "removed"} = HostSeats.get(c.db, id)
    # It never ran, so its branch goes free with no call.
    pass(moves)
    assert %{holds: false, removal: nil} = Starts.get(c.db, id)
    assert File.exists?(tree(c, "mac", "a"))
  end

  test "the tree of a start that was given up goes too, once its end is here", c do
    {id, moves} = runs(c)
    tip = commit(c, "two")
    {:ok, _} = Store.transaction(c.db, fn -> {:ok, HostSeats.give_up(c.db, id)} end)
    ends(c)
    pass(moves)
    assert %{given: true, removal: nil} = Starts.get(c.db, id)
    assert File.exists?(tree(c, "mac", "a"))
    head(c, tip)
    pass(moves)
    assert %{got: ^tip, holds: false, removal: "gone"} = Starts.get(c.db, id)
  end

  test "the commit of a call is here once a fetch that began after the call brought it", c do
    id = asked(c, "a")
    pid = moves(c)
    changed("mac", "a")
    tree = tree(c, "mac", "a")
    commits = &committed(tree, &1)

    place = fn host, app -> {:ok, Agent.get(c.known, & &1[host].projects[app])} end
    opts = [place: place, look: &Moves.look(pid, &1), timeout: scaled(20_000)]
    look = &Commits.look(c.db, "mac", "a", &1, &2, opts)

    first = commits.("two")
    assert look.(first, false) == {:waits, :not_fetched, true}
    changed("mac", "a")
    assert look.(first, true) == :here

    # The branch went on. What was fetched is the first one, and then contains it.
    second = commits.("three")
    assert look.(first, false) == :here
    assert look.(second, false) == {:waits, :not_fetched, true}
    changed("mac", "a")
    assert {look.(first, true), look.(second, false)} == {:here, :here}

    # The agent commits, calls, and takes the commit back before the fetch.
    away = commits.("four")
    git(tree, ["reset", "-q", "--hard", second])
    now = commits.("five")
    assert look.(away, false) == {:waits, :not_fetched, true}
    changed("mac", "a")
    assert look.(away, true) == {:rewritten, now}

    # What holds the fetch up is the answer while it does.
    File.write!(Path.join([c.dir, "mac", "off"]), "")
    last = commits.("six")
    assert {:waits, _, true} = look.(last, false)
    changed("mac", "a")
    assert {:waits, [_ | _], true} = look.(last, true)

    assert %{ended: nil, awaits: false} = Starts.get(c.db, id)
    assert Commits.look(c.db, "mac", "b", last, false, opts) == {:waits, :no_start, false}
    none = Keyword.put(opts, :place, fn _, _ -> {:refused, :no_project} end)
    # No fetch was asked for, and the answer says so, so the next look asks.
    refused = {:refused, :no_project}
    assert Commits.look(c.db, "mac", "a", last, false, none) == {:waits, refused, false}
    assert Commits.look(c.db, "mac", "a", last, true, none) == {:waits, refused, true}
  end

  test "a first look that can't read git asks for the fetch, and no commit is called rewritten",
       c do
    asked(c, "a")
    pid = moves(c)
    changed("mac", "a")
    tree = tree(c, "mac", "a")
    place = fn host, app -> {:ok, Agent.get(c.known, & &1[host].projects[app])} end
    opts = [place: place, look: &Moves.look(pid, &1), timeout: scaled(20_000)]
    commits = &committed(tree, &1)

    # An older commit was fetched before.
    assert {:waits, _, true} = Commits.look(c.db, "mac", "a", commits.("two"), false, opts)
    changed("mac", "a")

    no_git = fn host, app ->
      {:ok, at} = place.(host, app)
      {:ok, put_in(at.local.paths.git, Path.join(c.dir, "no-git"))}
    end

    commit = commits.("three")
    unread = Commits.look(c.db, "mac", "a", commit, false, Keyword.put(opts, :place, no_git))
    assert {:waits, {:unknown, _}, asked?} = unread
    changed("mac", "a")
    assert Commits.look(c.db, "mac", "a", commit, asked?, opts) == :here
  end

  test "an order that the store does not take prints no brief, nor puts one on the row", c do
    id = asked(c, "a")
    # It breaks after the order's body was built, in the link's process.
    Store.query(c.db, "ALTER TABLE link_orders RENAME TO elsewhere", [])

    log =
      capture_log(fn ->
        moves(c)
        changed("mac", "a")
      end)

    assert %{state: "waiting", seat: false, reason: ~s(["order",) <> _ = why} =
             HostSeats.get(c.db, id)

    refute why =~ @brief
    refute log =~ @brief
  end

  test "a link that crashes after it wrote an order prints no brief", c do
    asked(c, "a")
    idle = moves(c)
    changed("mac", "a")
    idle(idle)
    link = Agent.get(c.known, & &1["mac"].link)
    down = Process.monitor(link)

    log =
      capture_log(fn ->
        send(link, {:"$gen_call", {self(), make_ref()}, :no_such_call})
        assert_receive {:DOWN, ^down, :process, _, _}, scaled(20_000)
      end)

    assert log =~ "no_such_call"
    refute log =~ @brief
  end

  test "its start and a pass that ended early cue the whole host, since a cue may be lost", c do
    asked(c, "a")
    asked(c, "b", %{host: "box"})
    held = Map.merge(Agent.get(c.known, & &1)["mac"], %{held: "off"})
    Agent.update(c.known, &Map.merge(&1, %{"mac" => held, "box" => held}))
    {:ok, crash} = Agent.start_link(fn -> false end)

    host = fn name ->
      if name == "mac" and Agent.get_and_update(crash, &{&1, false}), do: raise("broke")
      Agent.get(c.known, &{:ok, Map.fetch!(&1, name)})
    end

    moves = moves(c, host: host)
    all = fn host -> %{topic: "host_agents:" <> host} end

    for name <- ["box", "mac"] do
      want = all.(name)
      assert_receive {:cue, ^want}, scaled(20_000)
    end

    Agent.update(crash, fn _ -> true end)

    assert capture_log(fn ->
             Moves.look(moves, "mac")
             want = all.("mac")
             assert_receive {:cue, ^want}, scaled(20_000)
           end) =~ "the pass of mac ended early"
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
        refute inspect(state_of(moves), limit: :infinity) =~ @brief
      end)

    assert log =~ "the pass of mac ended early"
    assert log =~ "the host's reader broke"
    refute log =~ @brief
    assert %{state: "ordered"} = HostSeats.get(c.db, id)
  end
end
