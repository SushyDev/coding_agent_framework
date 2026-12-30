defmodule CodingAgentFramework.SessionsNodeTest do
  @moduledoc """
  F-891 (`StartLink.tla`, `StreamLink.tla`): a node carries out the instance's orders on real
  `Sessions` and `Stream`, and tells what became of them. The orders are rows of the link's own store,
  and the facts are read there; no carrier takes them.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.SessionsSetup
  import CodingAgentFramework.TestHost
  @subject_timeout 10_000

  alias CodingAgentFramework.{HeadlessStandIn, Link, Sessions, SessionsSetup, Store, Stream, Tmux}
  alias CodingAgentFramework.Sessions.{Orders, Setups, Table}
  alias CodingAgentFramework.Stream.{Fold, Interrupt}

  setup {SessionsSetup, :sessions}

  setup ctx do
    opts = [path: db(ctx), commit: "c1", notify: fn _ -> :ok end]
    link = start_supervised!(%{id: :link, start: {Link.Node, :start_link, [opts]}})
    {:ok, %{node: store}} = Link.Node.status(link)
    {:ok, db} = Store.open(db(ctx), "")
    %{link: link, store: store, db: db, claude: HeadlessStandIn.write!(ctx.dir)}
  end

  test "a start, a message and an end are each carried out once and told once", ctx do
    node = start_node(ctx)
    [first, second] = [Stream.uuid(), Stream.uuid()]
    order(ctx, 1, "start", start(first))
    order(ctx, 2, "message", %{"uuid" => second, "text" => "go on"})
    facts = facts_until(ctx, node, &told?(&1, "turn", 2))

    assert %{outcome: {1, "done"}} = fact(facts, 1)
    assert %{outcome: {2, "done"}} = fact(facts, 2)
    assert for(%{kind: "turn", body: b} <- facts, do: b["messages"]) == [[first], [second]]

    assert for(%{kind: "turn", body: b} <- facts, do: b["report"]) == [
             "done #{first}",
             "done #{second}"
           ]

    # The row says what the order decided, and which order made it.
    assert %{start_order: key, parent: "main", model: "opus", status: "running"} = row(ctx)
    # The commit of its tool calls is this branch's, whatever its worktree has checked out.
    assert %{branch: "unit/a", repo: nil} = row(ctx)
    assert key == Orders.key(ctx.store, %{n: 1, fence: 1})
    assert Enum.join(HeadlessStandIn.argv(ctx.dir, row(ctx).session_id), " ") =~ "plan"

    # The answer to a tool call is another part's: it gets no word here, and holds up no end.
    order(ctx, 3, "answer", %{"call" => "c1", "outcome" => %{"ok" => 1}})
    order(ctx, 4, "end", %{"how" => "after_messages"})
    facts = facts_until(ctx, node, &told?(&1, "gone", 1))
    assert %{outcome: {4, "done"}} = fact(facts, 4)
    assert for(%{outcome: {3, word}} <- facts, do: word) == []
    assert %{kind: "gone", body: %{"exited" => []}} = List.last(facts)
    assert %{status: "stopped", worktree: nil} = row(ctx)
    assert HeadlessStandIn.taken(ctx.dir) == ["message #{first}", "message #{second}", "end"]

    # A look with nothing new, and one of a node that starts again, tell nothing.
    stop_supervised!(Sessions.Node)
    settled(start_node(ctx))
    assert facts(ctx) == facts
  end

  # HostChain.tla, rules 1 to 3.
  describe "a turn that left a command open" do
    setup ctx do
      fifo = Path.join(ctx.dir, "bg.fifo")
      {_, 0} = System.cmd(program!(:mkfifo), [fifo])
      uuid = Stream.uuid()
      %{fifo: fifo, uuid: uuid, brief: put_in(start(uuid)["first"]["text"], "bg run the tests")}
    end

    test "is told once the command is over, also by a node that started again", ctx do
      node = start_node(ctx)
      order(ctx, 1, "start", ctx.brief)
      held_until(ctx, node, ctx.uuid)
      assert told_turns(ctx) == []

      :ok = stop_supervised(Sessions.Node)
      node = start_node(ctx)
      settled(node)
      assert told_turns(ctx) == []

      for line <- ["end\n", "init\n", "end\n"], do: write_pipe!(ctx.fifo, line)
      facts_until(ctx, node, &told?(&1, "turn", 2))
      brief = Enum.find(told_turns(ctx), &(&1["messages"] == [ctx.uuid]))
      assert brief["report"] == "the command ended"
      refute is_map_key(brief, "open")
      settled(node)
      assert length(told_turns(ctx)) == 2
    end

    test "is told with the command's name once the bound is over", ctx do
      # `Sessions` reads the real clock for the start's deadline.
      at = System.os_time(:millisecond)
      clock = start_supervised!({Agent, fn -> at end}, id: :held_clock)
      opts = [clock: fn -> Agent.get(clock, & &1) end, open_bound: 3_600_000]
      node = start_node(ctx, opts)
      order(ctx, 1, "start", ctx.brief)
      held_until(ctx, node, ctx.uuid)

      Agent.update(clock, fn _ -> at + 3_599_999 end)
      settled(node)
      assert told_turns(ctx) == []

      Agent.update(clock, fn _ -> at + 3_600_000 end)
      settled(node)
      assert [%{"report" => report, "open" => [_]}] = told_turns(ctx)
      assert report == "done #{ctx.uuid}"
    end

    # The timer itself, with no cue and no look.
    @subject_bound 50
    test "is told when the bound's own timer fires", ctx do
      node = start_node(ctx, open_bound: @subject_bound, again_after: 60_000)
      order(ctx, 1, "start", ctx.brief)
      facts_until(ctx, node, &told?(&1, "turn", 1))
      assert [%{"open" => [_]}] = told_turns(ctx)
    end

    test "of a message is held only when its order says so", ctx do
      node = start_node(ctx)
      order(ctx, 1, "start", start(Stream.uuid()))
      facts_until(ctx, node, &told?(&1, "turn", 1))
      order(ctx, 2, "message", %{"uuid" => ctx.uuid, "text" => "bg go", "chain" => true})
      held_until(ctx, node, ctx.uuid)
      assert length(told_turns(ctx)) == 1
      order(ctx, 3, "end", %{"how" => "now"})
      facts = facts_until(ctx, node, &told?(&1, "gone", 1))
      assert %{"messages" => [uuid], "open" => [_]} = List.last(told_turns(ctx))
      assert uuid == ctx.uuid
      assert List.last(facts).kind == "gone"
    end
  end

  # The link takes an order of 1,048,576 bytes, a line to an agent takes 262,144.
  describe "a text longer than a line takes" do
    test "of a message goes in as a line that names its file, before the next one", ctx do
      node = start_node(ctx)
      [first, long, next] = for _ <- 1..3, do: Stream.uuid()
      text = "From main (message): " <> String.duplicate("x", 300_000)
      order(ctx, 1, "start", start(first))
      order(ctx, 2, "message", %{"uuid" => long, "text" => text})
      order(ctx, 3, "message", %{"uuid" => next, "text" => "next"})
      facts = facts_until(ctx, node, &(fact(&1, 2) && told?(&1, "turn", 2)))

      assert %{outcome: {2, "done"}} = fact(facts, 2)
      assert [file] = File.ls!(Sessions.due_dir(ctx.dir, "d1"))
      assert File.read!(Path.join(Sessions.due_dir(ctx.dir, "d1"), file)) == text
      facts_until(ctx, node, &told?(&1, "turn", 3))
      assert HeadlessStandIn.taken(ctx.dir) == for(u <- [first, long, next], do: "message #{u}")
      assert fold(ctx, row(ctx).session_id).requests == %{}
    end

    test "of a start goes in as a line that names its file", ctx do
      node = start_node(ctx)
      uuid = Stream.uuid()
      text = String.duplicate("x", 300_000)
      order(ctx, 1, "start", put_in(start(uuid)["first"]["text"], text))
      facts = facts_until(ctx, node, &told?(&1, "turn", 1))
      assert %{outcome: {1, "done"}} = fact(facts, 1)
      assert [file] = File.ls!(Sessions.due_dir(ctx.dir, "d1"))
      assert File.read!(Path.join(Sessions.due_dir(ctx.dir, "d1"), file)) == text
      assert HeadlessStandIn.taken(ctx.dir) == ["message #{uuid}"]
    end

    test "is written again by a node that started again, and goes in once", ctx do
      node = start_node(ctx)
      [first, long] = for _ <- 1..2, do: Stream.uuid()
      text = String.duplicate("x", 300_000)
      order(ctx, 1, "start", start(first))
      facts_until(ctx, node, &told?(&1, "turn", 1))
      stop_supervised!(Sessions.Node)

      # The act was begun, and the node ended while it wrote the file.
      dir = Sessions.due_dir(ctx.dir, "d1")
      File.write!(Path.join(dir, long <> ".md.tmp"), "xxx")
      Store.insert(ctx.db, "node_acts", n: 2, state: "begun", boot: "b1", deadline: nil)
      order_row(ctx, 2, "message", %{"uuid" => long, "text" => text})
      node = start_node(ctx)
      facts_until(ctx, node, &told?(&1, "turn", 2))
      stop_supervised!(Sessions.Node)
      settled(start_node(ctx))

      assert File.ls!(dir) == [long <> ".md"]
      assert File.read!(Path.join(dir, long <> ".md")) == text
      assert HeadlessStandIn.taken(ctx.dir) == ["message #{first}", "message #{long}"]
    end

    test "is refused at once when its file can't be written, and the next one goes in", ctx do
      node = start_node(ctx)
      [first, long, next] = for _ <- 1..3, do: Stream.uuid()
      order(ctx, 1, "start", start(first))
      facts_until(ctx, node, &told?(&1, "turn", 1))
      File.rmdir!(Sessions.due_dir(ctx.dir, "d1"))
      File.write!(Sessions.due_dir(ctx.dir, "d1"), "")
      order(ctx, 2, "message", %{"uuid" => long, "text" => String.duplicate("x", 300_000)})
      order(ctx, 3, "message", %{"uuid" => next, "text" => "next"})
      facts = facts_until(ctx, node, &told?(&1, "turn", 2))
      assert %{outcome: {2, "refused"}, body: %{"reason" => reason}} = fact(facts, 2)
      assert reason =~ ~s(["due_file",)
      assert HeadlessStandIn.taken(ctx.dir) == ["message #{first}", "message #{next}"]
    end

    test "of a start whose file can't be written refuses the start with that reason", ctx do
      node = start_node(ctx)
      File.write!(Path.join(ctx.dir, "due"), "")
      text = String.duplicate("x", 300_000)
      order(ctx, 1, "start", put_in(start(Stream.uuid())["first"]["text"], text))
      facts = facts_until(ctx, node, &fact(&1, 1))
      assert %{outcome: {1, "refused"}, body: %{"reason" => reason}} = fact(facts, 1)
      assert reason =~ ~s(["due_file",)
      assert row(ctx) == nil
    end
  end

  # F-1054: the order is stored on the instance, so the node's own map decides, and it tells the id.
  test "an order that names a replaced model starts on the new one", ctx do
    replaced = %{"opus" => "claude-opus-5-6"}
    :sys.replace_state(ctx.sessions, &%{&1 | replaced_models: replaced}, scaled(5_000))
    node = start_node(ctx)
    order(ctx, 1, "start", start(Stream.uuid()))
    facts = facts_until(ctx, node, &told?(&1, "turn", 1))
    assert %{outcome: {1, "done"}} = fact(facts, 1)
    assert row(ctx).model == "claude-opus-5-6"
  end

  test "a run is told gone before the next one starts", ctx do
    node = start_node(ctx)
    order(ctx, 1, "start", start(Stream.uuid()))
    order(ctx, 2, "end", %{"how" => "after_messages"})
    order(ctx, 3, "start", start(Stream.uuid()), "d1", 2)
    facts = facts_until(ctx, node, &(told?(&1, "turn", 2) && fact(&1, 3)))
    assert [%{n: gone, fence: 1}] = Enum.filter(facts, &(&1.kind == "gone"))
    # The second run's facts all come after it.
    assert Enum.all?(facts, &(&1.n <= gone == (&1.fence == 1)))
  end

  test "an agent with no order left is still told of, and its marks go", ctx do
    node = start_node(ctx)
    order(ctx, 1, "start", start(Stream.uuid()))
    facts_until(ctx, node, &(told?(&1, "turn", 1) && fact(&1, 1)))
    assert marks(ctx) == [[1, "settled"]]

    # What `Link.Node` does once the instance applied the outcome.
    Store.query(ctx.db, "DELETE FROM node_orders WHERE n = 1", [])
    {:ok, :stopped} = Sessions.stop(ctx.sessions, "d1", press: ctx.press, for: :now)
    facts_until(ctx, node, &told?(&1, "gone", 1))
    assert marks(ctx) == []
  end

  test "an act is made only once its mark is stored", ctx do
    me = self()

    refuse = fn _fun ->
      send(me, :refused)
      {:refused, {:sqlite, :busy}}
    end

    node = start_node(ctx, sessions: me, write: refuse, again_after: 60_000)
    order(ctx, 1, "start", start(Stream.uuid()))
    assert_receive :refused, scaled(5_000)
    settled(node)
    refute_received {:"$gen_call", _, _}
  end

  # The test is the node's `Sessions`, so it says when each call is answered.
  test "an act runs alone, and one that must wait is made again only later", ctx do
    me = self()

    mcp = fn agent, key ->
      {:ok, tap("/mcp/#{agent}.json", fn _ -> send(me, {:issued, key}) end)}
    end

    node = start_node(ctx, sessions: me, again_after: 60_000, timeout: @subject_timeout, mcp: mcp)
    order(ctx, 1, "start", start(Stream.uuid()))

    assert_receive {:"$gen_call", from, {{:start, "d1", _, launch, nil, by}, @subject_timeout}},
                   scaled(5_000)

    assert launch[:order] == Orders.key(ctx.store, %{n: 1, fence: 1})
    # Its MCP config has the token of this start.
    assert launch[:mcp] == "/mcp/d1.json"
    key = launch[:order]
    assert_received {:issued, ^key}
    # The last call that is taken still answers by the deadline an end waits for.
    [[deadline]] = Store.query(ctx.db, "SELECT deadline FROM node_acts", [])
    assert by + Sessions.start_wait(10_000, nil) == deadline

    settled(node)
    refute_received {:"$gen_call", _, _}

    GenServer.reply(from, {:unknown, :store_busy})
    read? = fn -> match?(%{jobs: jobs, due: false} when jobs == %{}, state_of(node)) end
    {:ok, _} = await(fn -> if read?.(), do: {:ok, :read} end, scaled(5_000))
    refute_received {:"$gen_call", _, _}
    send(node, :again)
    assert_receive {:"$gen_call", _, {{:start, _, _, _, _, ^by}, _}}, scaled(5_000)
  end

  test "an open order is read again with no cue", ctx do
    start_node(ctx, sessions: self(), again_after: 20)
    order(ctx, 1, "start", start(Stream.uuid()))

    for _ <- 1..2 do
      assert_receive {:"$gen_call", from, {{:start, _, _, _, _, _}, _}}, scaled(5_000)
      GenServer.reply(from, {:unknown, :store_busy})
    end
  end

  test "a node that starts again makes no second process and loses no order", ctx do
    {claude, gate} = gated(ctx, ctx.claude)
    node = start_node(ctx, launch: launches(ctx, claude))
    first = Stream.uuid()
    order(ctx, 1, "start", start(first))
    # The process is held, and its start is not confirmed yet.
    cues_until(ctx, node, fn -> match?(%{viewer: v} when v != nil, row(ctx)) end)
    %{started_at: at} = row(ctx)
    stop_supervised!(Sessions.Node)
    assert marks(ctx) == [[1, "begun"]]

    node = start_node(ctx, launch: launches(ctx, claude))
    write_pipe!(gate, "")
    # The log may be read before the row runs, so the turn may be told before the outcome.
    facts = facts_until(ctx, node, &(told?(&1, "turn", 1) && fact(&1, 1)))
    assert %{outcome: {1, "done"}} = fact(facts, 1)
    assert %{started_at: ^at} = row(ctx)
    assert HeadlessStandIn.taken(ctx.dir) == ["message #{first}"]
  end

  test "a write whose answer was lost tells nothing twice, also when it commits late", ctx do
    me = self()

    # Each write commits only just before the next one, and its caller never hears of it.
    late = fn fun ->
      if before = Process.put(:late, fun), do: {:ok, _} = Link.Node.write(ctx.link, before)
      send(me, :wrote)
      {:unknown, :timeout}
    end

    node = start_node(ctx, write: late, again_after: 20)
    first = Stream.uuid()
    order(ctx, 1, "start", start(first))
    order(ctx, 2, "end", %{"how" => "after_messages"})
    facts = facts_until(ctx, node, &told?(&1, "gone", 1))
    assert for(%{about: n} when n != nil <- facts, do: n) == [1, 2]
    assert HeadlessStandIn.taken(ctx.dir) == ["message #{first}", "end"]
  end

  test "a start this host can't make is refused, and one that dies unheard is unknown", ctx do
    dies = Path.join(ctx.dir, "dies")
    File.write!(dies, "#!#{program!(:sh)}\nexit 3\n")
    File.chmod!(dies, 0o755)

    launch = fn
      _agent, %{account: "none"} -> {:refused, :no_account}
      agent, start -> launches(ctx, dies).(agent, start)
    end

    node = start_node(ctx, launch: launch)
    order(ctx, 1, "start", %{start(Stream.uuid()) | "account" => "none"})
    order(ctx, 2, "start", start(Stream.uuid()))
    cues_until(ctx, node, fn -> match?(%{viewer: v} when v != nil, row(ctx)) end)
    # `Sessions`' clock stands still in a test: the start's deadline passes.
    Agent.update(ctx.clock, &(&1 + 60_000))
    facts = facts_until(ctx, node, &fact(&1, 2))
    assert %{outcome: {1, "refused"}, body: none} = fact(facts, 1)
    assert none == %{"reason" => "no_account"}
    assert %{outcome: {2, "unknown"}, body: %{"reason" => "no_first_event"}} = fact(facts, 2)
  end

  # PassedOver.tla. The test plays `Stream` for two of the nodes, so a word they give is lost.
  test "a resume goes on past a message that was lost, also when a restart lost the word", ctx do
    {lost, session} = lost_message(ctx)
    next = Stream.uuid()

    # No word goes while the outcome can't be stored.
    me = self()

    refuse = fn _fun ->
      send(me, :refused)
      {:refused, {:sqlite, :busy}}
    end

    node = start_node(ctx, stream: me, write: refuse, again_after: 60_000)
    assert_receive :refused, scaled(5_000)
    settled(node)
    assert state_of(node).jobs == %{}
    refute_received {:"$gen_call", _, _}
    stop_supervised!(Sessions.Node)

    node = start_node(ctx, stream: me, again_after: 60_000)
    assert_receive {:"$gen_call", from, {:pass_over, ^session, ^lost}}, scaled(5_000)
    assert marks(ctx) == [[1, "settled"]]
    assert %{outcome: {1, "unknown"}} = fact(facts(ctx), 1)

    # One that is not taken is given again, but only later.
    GenServer.reply(from, {:unknown, :store_busy})
    read? = fn -> match?(%{jobs: jobs, due: false} when jobs == %{}, state_of(node)) end
    {:ok, _} = await(fn -> if read?.(), do: {:ok, :read} end, scaled(5_000))
    refute_received {:"$gen_call", _, _}
    send(node, :again)
    assert_receive {:"$gen_call", _, {:pass_over, ^session, ^lost}}, scaled(5_000)
    stop_supervised!(Sessions.Node)
    refute Fold.passed?(fold(ctx, session), lost)

    # On a host both read one clock, and this one was moved.
    node = start_node(ctx, clock: fn -> Agent.get(ctx.clock, & &1) end)
    order(ctx, 2, "start", %{start(next) | "resume" => session}, "d1", 2)
    facts = facts_until(ctx, node, &(told?(&1, "turn", 1) && fact(&1, 2)))
    assert %{outcome: {2, "done"}} = fact(facts, 2)
    assert HeadlessStandIn.taken(ctx.dir) == ["message #{next}"]
    assert Fold.passed?(fold(ctx, session), lost)
    refute told?(facts, "late", 1)
  end

  test "a first message that goes in after its start's deadline is told late", ctx do
    {claude, gate} = gated(ctx, ctx.claude)
    node = start_node(ctx, launch: launches(ctx, claude))
    first = Stream.uuid()
    order(ctx, 1, "start", start(first))
    cues_until(ctx, node, fn -> match?(%{viewer: v} when v != nil, row(ctx)) end)
    Agent.update(ctx.clock, &(&1 + 60_000))
    facts = facts_until(ctx, node, &fact(&1, 1))
    assert %{outcome: {1, "unknown"}} = fact(facts, 1)
    refute told?(facts, "late", 1)

    write_pipe!(gate, "")
    facts = facts_until(ctx, node, &told?(&1, "turn", 1))

    assert [%{kind: "late", body: %{"message" => ^first}}] =
             Enum.filter(facts, &(&1.kind == "late"))

    assert length(for %{about: 1} <- facts, do: 1) == 1
  end

  # The rows are as `Sessions` leaves them when it lost a start whose program died (`interrupted`):
  # which of its two halves the program reached can't be timed from here.
  test "a refused start says that a process ran only when one did", ctx do
    node = start_node(ctx, again_after: 60_000)

    for {n, name} <- [{1, "d1"}, {2, "d2"}] do
      refused_start(ctx, n, name)
    end

    File.rm!(Path.join(ctx.dir, "d/d2.pid"))

    for {n, name} <- [{1, "d1"}, {2, "d2"}],
        do: order(ctx, n, "start", start(Stream.uuid()), name)

    facts = facts_until(ctx, node, &(fact(&1, 1) && fact(&1, 2)))

    assert %{outcome: {1, "refused"}, body: body} = fact(facts, 1)
    assert body == %{"reason" => "interrupted", "ran" => true}
    assert %{outcome: {2, "refused"}, body: body} = fact(facts, 2)
    assert body == %{"reason" => "interrupted"}
    # Its outcome said all.
    refute told?(facts, "gone", 1)
  end

  test "an end now passes a message that waits for a turn, and that one is refused", ctx do
    node = start_node(ctx)
    [first, asks, waits] = for _ <- 1..3, do: Stream.uuid()
    order(ctx, 1, "start", start(first))
    facts_until(ctx, node, &told?(&1, "turn", 1))
    order(ctx, 2, "message", %{"uuid" => asks, "text" => "ask first"})
    cues_until(ctx, node, fn -> "message #{asks}" in HeadlessStandIn.taken(ctx.dir) end)
    order(ctx, 3, "message", %{"uuid" => waits, "text" => "then this"})
    order(ctx, 4, "end", %{"how" => "now"})
    facts = facts_until(ctx, node, &told?(&1, "gone", 1))

    assert %{outcome: {3, "refused"}} = fact(facts, 3)
    assert %{outcome: {4, "done"}} = fact(facts, 4)
    assert fact(facts, 2)
    refute "message #{waits}" in HeadlessStandIn.taken(ctx.dir)
    assert row(ctx).status == "stopped"
  end

  # HostNow.tla. A turn is held open, and the test plays the tool call's hook.
  describe "a now order" do
    setup ctx do
      waiting = :atomics.new(1, [])
      node = start_node(ctx, waiting: waiting)
      uuids = for _ <- 1..3, do: Stream.uuid()
      order(ctx, 1, "start", start(hd(uuids)))
      facts_until(ctx, node, &told?(&1, "turn", 1))
      open = Enum.at(uuids, 1)
      order(ctx, 2, "message", %{"uuid" => open, "text" => "retry"})
      facts_until(ctx, node, &fact(&1, 2))
      %{node: node, waiting: waiting, open: open, uuid: Enum.at(uuids, 2)}
    end

    test "goes in by the hook, and the turn that it went into answers it", ctx do
      now(ctx)
      assert :atomics.get(ctx.waiting, 1) == 1
      assert Sessions.Node.tool_context(ctx.node, ask(ctx)) == {:ok, %{text: "stop", ids: [3]}}
      settled(ctx.node)
      assert [_, _, [3, "hooked"]] = marks(ctx)
      assert :atomics.get(ctx.waiting, 1) == 0
      # A second call finds nothing, and the turn's end does not settle it.
      assert Sessions.Node.tool_context(ctx.node, ask(ctx)) == {:ok, :none}
      ends_turn(ctx)
      settled(ctx.node)
      refute fact(facts(ctx), 3)
      refute told?(facts(ctx), "turn", 2)

      :ok = Sessions.Node.settle_tool_context(ctx.node, [3], :delivered)
      facts = facts_until(ctx, ctx.node, &told?(&1, "turn", 2))
      assert %{outcome: {3, "done"}, body: %{"way" => "tool_call"}} = fact(facts, 3)
      assert %{body: %{"messages" => both}} = Enum.find(Enum.reverse(facts), &(&1.kind == "turn"))
      assert Enum.sort(both) == Enum.sort([ctx.open, ctx.uuid])
      refute "message #{ctx.uuid}" in HeadlessStandIn.taken(ctx.dir)
    end

    test "goes in at the turn's end when no call comes, though the number is too low", ctx do
      now(ctx)
      :atomics.put(ctx.waiting, 1, 0)
      ends_turn(ctx)
      facts = facts_until(ctx, ctx.node, &told?(&1, "turn", 3))
      assert %{outcome: {3, "done"}, body: %{"way" => "line"}} = fact(facts, 3)
      assert "message #{ctx.uuid}" in HeadlessStandIn.taken(ctx.dir)
      # Too high, a call asks and finds nothing. The next look sets it right.
      :atomics.put(ctx.waiting, 1, 5)
      assert Sessions.Node.tool_context(ctx.node, ask(ctx)) == {:ok, :none}
      settled(ctx.node)
      assert :atomics.get(ctx.waiting, 1) == 0
    end

    test "that was put back goes in at the next call", ctx do
      now(ctx)
      assert {:ok, %{ids: [3]}} = Sessions.Node.tool_context(ctx.node, ask(ctx))
      :ok = Sessions.Node.settle_tool_context(ctx.node, [3], :put_back)
      cues_until(ctx, ctx.node, fn -> marks(ctx) == [[1, "settled"], [2, "settled"]] end)
      settled(ctx.node)
      assert :atomics.get(ctx.waiting, 1) == 1
      assert Fold.outcome(fold(ctx, row(ctx).session_id), ctx.uuid) == :none
      assert {:ok, %{ids: [3]}} = Sessions.Node.tool_context(ctx.node, ask(ctx))
    end

    test "is unknown when nobody can say, and names no turn then", ctx do
      now(ctx)
      assert {:ok, %{ids: [3]}} = Sessions.Node.tool_context(ctx.node, ask(ctx))
      :ok = Sessions.Node.settle_tool_context(ctx.node, [3], :unknown)
      facts = facts_until(ctx, ctx.node, &fact(&1, 3))
      assert %{outcome: {3, "unknown"}, body: body} = fact(facts, 3)
      assert body == %{"reason" => "tool_call"}
      ends_turn(ctx)
      facts = facts_until(ctx, ctx.node, &told?(&1, "turn", 2))
      assert List.last(for %{kind: "turn", body: b} <- facts, do: b["messages"]) == [ctx.open]
      refute told?(facts, "late", 1)
    end

    test "is hooked over a node that starts again, which hears of its end", ctx do
      now(ctx)
      assert {:ok, %{ids: [3]}} = Sessions.Node.tool_context(ctx.node, ask(ctx))
      stop_supervised!(Sessions.Node)
      node = start_node(ctx, waiting: ctx.waiting)
      settled(node)
      assert Sessions.Node.tool_context(node, ask(ctx)) == {:ok, :none}
      refute fact(facts(ctx), 3)
      :ok = Sessions.Node.settle_tool_context(node, [3], :delivered)
      facts = facts_until(ctx, node, &fact(&1, 3))
      assert %{outcome: {3, "done"}, body: %{"way" => "tool_call"}} = fact(facts, 3)
    end

    test "that a node finds at its start is counted", ctx do
      stop_supervised!(Sessions.Node)
      :atomics.put(ctx.waiting, 1, 0)
      body = JSON.encode!(%{"uuid" => ctx.uuid, "text" => "stop"})
      row = [n: 3, agent: "d1", kind: "now", fence: 1, body: body, at: 0]
      Store.insert(ctx.db, "node_orders", row)
      node = start_node(ctx, waiting: ctx.waiting)
      settled(node)
      assert :atomics.get(ctx.waiting, 1) == 1
      assert {:ok, %{ids: [3]}} = Sessions.Node.tool_context(node, ask(ctx))
    end

    # The test is the node's `Stream`, so it says when the take goes on. The clock is the node's.
    test "leaves with no hook that comes back after its deadline", ctx do
      ahead = :atomics.new(1, [])
      clock = fn -> System.os_time(:millisecond) + :atomics.get(ahead, 1) end
      stop_supervised!(Sessions.Node)
      node = start_node(ctx, stream: self(), clock: clock)
      now(ctx)
      ask = %{ask(ctx) | until: System.os_time(:millisecond) + 600_000}
      take = Task.async(fn -> Sessions.Node.tool_context(node, ask) end)
      assert_receive {:"$gen_call", from, {:hook, _, [uuid], _}}, scaled(5_000)
      assert uuid == ctx.uuid
      assert [[deadline]] = Store.query(ctx.db, "SELECT deadline FROM node_acts WHERE n = 3", [])

      # Just before the deadline it is not settled.
      :atomics.put(ahead, 1, 9_000)
      settled(node)
      refute fact(facts(ctx), 3)
      :atomics.put(ahead, 1, 13_000)
      assert clock.() > deadline
      Sessions.Node.look(node)
      assert_receive {:"$gen_call", out, {:unhook, _, [^uuid]}}, scaled(5_000)
      GenServer.reply(out, {:ok, :out})
      assert %{outcome: {3, "unknown"}} = fact(facts_until(ctx, node, &fact(&1, 3)), 3)

      GenServer.reply(from, {:ok, :in})
      assert Task.await(take, scaled(5_000)) == {:refused, :late}
      # And a word that comes late changes nothing.
      before = facts(ctx)
      :ok = Sessions.Node.settle_tool_context(node, [3], :delivered)
      settled(node)
      assert facts(ctx) == before
    end

    test "stays open while the store is busy", ctx do
      now(ctx)
      {:ok, other} = Store.open(db(ctx), "")
      Store.query(other, "BEGIN IMMEDIATE", [])
      assert {:unknown, :store_busy} = Sessions.Node.tool_context(ctx.node, ask(ctx))
      Store.query(other, "COMMIT", [])
      assert [_, _] = marks(ctx)
      assert {:ok, %{ids: [3]}} = Sessions.Node.tool_context(ctx.node, ask(ctx))
    end

    defp now(ctx) do
      order(ctx, 3, "now", %{"uuid" => ctx.uuid, "text" => "stop"})
      settled(Process.get(:node))
    end

    defp ask(ctx) do
      until = System.os_time(:millisecond) + scaled(8_000)
      ask = %{agent: "d1", session_id: row(ctx).session_id, room: 10_000}
      Map.merge(ask, %{until: until, timeout: scaled(8_000)})
    end

    defp ends_turn(ctx) do
      log = Path.join([ctx.dir, "streams", row(ctx).session_id, "events.jsonl"])
      result = %{type: "result", subtype: "success", is_error: false, result: "ok", uuid: "r9"}
      line = JSON.encode!(Map.put(result, :user_message_uuids, [ctx.open])) <> "\n"
      File.write!(log, line, [:append])
      {:ok, _} = Stream.read(ctx.stream)
    end
  end

  # HostSeat.tla's NoDoomedStart.
  test "a start is not made when its agent was given up behind it", ctx do
    # The node reads the orders with no end in them; the end is stored before the start's mark.
    blind = fn ->
      {:ok, orders} = Link.Node.orders(ctx.link, 0)
      {:ok, if(fact(facts(ctx), 1), do: orders, else: Enum.filter(orders, &(&1.kind == "start")))}
    end

    row = [agent: "d1", kind: "start", fence: 1, at: 0]
    start = [n: 1, body: JSON.encode!(start(Stream.uuid()))]
    Store.insert(ctx.db, "node_orders", start ++ row)
    ends = [n: 2, body: JSON.encode!(%{"how" => "now"}), kind: "end"]
    Store.insert(ctx.db, "node_orders", Keyword.merge(row, ends))

    node = start_node(ctx, orders: blind)
    facts = facts_until(ctx, node, &fact(&1, 1))
    assert %{outcome: {1, "refused"}, body: %{"reason" => "given_up"}} = fact(facts, 1)
    Sessions.Node.look(node)
    facts = facts_until(ctx, node, &fact(&1, 2))
    assert %{outcome: {2, "refused"}, body: %{"reason" => "no_session"}} = fact(facts, 2)
    assert row(ctx) == nil
  end

  test "a start waits for the answer about its worktree, and is refused without one", ctx do
    me = self()

    tree = fn agent, start ->
      send(me, {:tree, self(), agent, start.start_id})
      receive do: ({:tree, answer} -> answer)
    end

    node = start_node(ctx, tree: tree, again_after: 20)
    order(ctx, 1, "start", start(Stream.uuid()))
    assert_receive {:tree, act, "d1", 7}, scaled(5_000)
    send(act, {:tree, {:unknown, :timeout}})
    assert_receive {:tree, act, "d1", 7}, scaled(5_000)
    assert facts(ctx) == []
    send(act, {:tree, {:refused, :not_made}})
    facts = facts_until(ctx, node, &fact(&1, 1))
    assert %{outcome: {1, "refused"}, body: %{"reason" => "not_made"}} = fact(facts, 1)
    assert row(ctx) == nil
  end

  # HostGit.tla, rule 8.
  test "the branch is read once nothing of its runs is left, and told once", ctx do
    me = self()

    ask = fn what ->
      send(me, {what, self()})
      receive do: ({:is, answer} -> answer)
    end

    # The node's clock is moved past the bound by hand.
    late = :counters.new(1, [])
    clock = fn -> System.os_time(:millisecond) + :counters.get(late, 1) end
    left = fn groups -> ask.({:left, groups}) end
    head = fn agent, run -> ask.({:head, agent, run["start_id"], run["branch"]}) end
    node = start_node(ctx, left: left, head: head, clock: clock, again_after: 20)
    order(ctx, 1, "start", start(Stream.uuid()))
    facts_until(ctx, node, &fact(&1, 1))
    %{pid: pid, proc_start: began, start_order: run} = row(ctx)
    order(ctx, 2, "end", %{"how" => "after_messages"})
    facts = facts_until(ctx, node, &told?(&1, "gone", 1))
    refute told?(facts, "head", 1)

    # A process that is left holds the branch's commit up, and is told after a minute, once.
    held = {:ok, [%{pid: 9, name: "make"}]}
    assert_receive {{:left, [{^pid, ^began}]}, act}, scaled(5_000)
    send(act, {:is, held})
    assert_receive {{:left, _}, act}, scaled(5_000)
    refute told?(facts(ctx), "head", 1)
    :counters.add(late, 1, 61_000)
    send(act, {:is, held})
    assert_receive {{:left, _}, act}, scaled(5_000)
    assert %{"held" => [%{"pid" => 9, "name" => "make"}], "since" => _} = head(facts(ctx))

    # From then on it is asked for once a minute, whatever else makes the node look.
    idle = fn ->
      settled(node)
      if state_of(node).jobs == %{}, do: {:ok, :idle}
    end

    send(act, {:is, held})
    assert {:ok, :idle} = await(idle, scaled(5_000))
    Sessions.Node.cue(node, %{topic: "stream:ws", ids: ["another"]})
    :counters.add(late, 1, 30_000)
    assert {:ok, :idle} = idle.()
    refute_received {{:left, _}, _}
    :counters.add(late, 1, 31_000)
    assert_receive {{:left, _}, act}, scaled(5_000)
    send(act, {:is, held})
    assert {:ok, :idle} = await(idle, scaled(5_000))
    refute_received {{:left, _}, _}
    # A cue that names the agent's row asks at once.
    Sessions.Node.cue(node, %{topic: "sessions:ws", ids: [row(ctx).id]})
    assert_receive {{:left, _}, act}, scaled(5_000)

    send(act, {:is, {:ok, []}})
    assert_receive {{:head, "d1", 7, "unit/a"}, act}, scaled(5_000)
    send(act, {:is, {:ok, %{commit: "c0ffee", branches: [{"x", "beef"}], more: 0}}})
    facts = facts_until(ctx, node, &told?(&1, "head", 2))
    body = %{"run" => run, "commit" => "c0ffee", "branches" => [["x", "beef"]], "more" => 0}
    assert head(facts) == body
    stop_supervised!(Sessions.Node)
    settled(start_node(ctx, left: left, head: head))
    refute_received {{_, _}, _}
    assert facts(ctx) == facts
  end

  test "a branch that waits to be read holds up no start, and the first run's group stays", ctx do
    me = self()

    left = fn groups ->
      send(me, {:left, groups})
      {:ok, [%{pid: 9, name: "make"}]}
    end

    node = start_node(ctx, left: left, again_after: 20)
    order(ctx, 1, "start", start(Stream.uuid()))
    facts_until(ctx, node, &fact(&1, 1))
    first = {row(ctx).pid, row(ctx).proc_start}
    order(ctx, 2, "end", %{"how" => "after_messages"})
    facts_until(ctx, node, &told?(&1, "gone", 1))
    assert_receive {:left, [^first]}, scaled(5_000)
    order(ctx, 3, "start", start(Stream.uuid()), "d1", 2)
    facts_until(ctx, node, &fact(&1, 3))
    second = {row(ctx).pid, row(ctx).proc_start}
    order(ctx, 4, "end", %{"how" => "after_messages"}, "d1", 2)
    facts_until(ctx, node, &told?(&1, "gone", 2))
    assert_receive {:left, [^first, ^second]}, scaled(5_000)
  end

  test "another agent's end behind a start does not refuse it", ctx do
    ends = [
      n: 2,
      agent: "d2",
      kind: "end",
      fence: 1,
      body: JSON.encode!(%{"how" => "now"}),
      at: 0
    ]

    Store.insert(ctx.db, "node_orders", ends)
    node = start_node(ctx)
    order(ctx, 1, "start", start(Stream.uuid()))
    assert %{outcome: {1, "done"}} = ctx |> facts_until(node, &fact(&1, 1)) |> fact(1)
  end

  test "an agent's start that hangs holds up no other agent", ctx do
    {claude, gate} = gated(ctx, ctx.claude)

    launch = fn agent, start ->
      launches(ctx, if(start.model == "slow", do: claude, else: ctx.claude)).(agent, start)
    end

    node = start_node(ctx, launch: launch)
    order(ctx, 1, "start", %{start(Stream.uuid()) | "model" => "slow"})
    order(ctx, 2, "start", start(Stream.uuid()), "d2")
    facts = facts_until(ctx, node, &fact(&1, 2))
    assert %{outcome: {2, "done"}, agent: "d2"} = fact(facts, 2)
    refute fact(facts, 1)
    write_pipe!(gate, "")
    facts_until(ctx, node, &fact(&1, 1))
  end

  # NodeLook.tla. `behind:` is read in the middle of an agent's step, so it plays the busy store there.
  describe "a store that is busy in the middle of a look" do
    test "leaves the act that the look began known, and it is made once", ctx do
      me = self()

      tree = fn agent, _start ->
        send(me, {:made, agent, self()})
        receive do: (:go -> {:ok, headless(ctx, :on_message)[:cwd]})
      end

      for {n, agent} <- [{1, "d1"}, {2, "d2"}],
          do: order_row(ctx, n, "start", start(Stream.uuid()), agent)

      node = start_node(ctx, tree: tree, behind: busy_once("d2"))
      assert_receive {:made, "d1", act}, scaled(5_000)
      assert_receive :busy, scaled(5_000)
      # The next look goes on with the agent that met it.
      assert_receive {:made, "d2", other}, scaled(5_000)
      jobs = for {_ref, {agent, _n, _job, pid}} <- state_of(node).jobs, do: {agent, pid}
      assert Enum.sort(jobs) == [{"d1", act}, {"d2", other}]
      for pid <- [act, other], do: send(pid, :go)
      facts = facts_until(ctx, node, &(fact(&1, 1) && fact(&1, 2)))
      assert [%{outcome: {1, "done"}}, %{outcome: {2, "done"}}] = [fact(facts, 1), fact(facts, 2)]
      refute_received {:made, _, _}
      assert Process.alive?(node)
    end

    test "leaves the end of an old setup known", ctx do
      {setup, gate} = old_setup(ctx, "d1")
      # One look reads both, and the next one comes only with a cue.
      order_row(ctx, 2, "start", start(Stream.uuid()), "d2")
      node = start_node(ctx, setup: setup, behind: busy_once("d2"), again_after: 60_000)
      assert_receive :busy, scaled(5_000)
      assert [{_ref, {"d1", nil, {:setup, 0}, _pid}}] = Map.to_list(state_of(node).jobs)
      write_pipe!(gate, "")
      facts_until(ctx, node, &(told?(&1, "gone", 1) && fact(&1, 2)))
      assert Process.alive?(node)
    end
  end

  # The test plays `Stream`, `Sessions` or the host, and never answers: so the act is held.
  describe "an act dies with its node:" do
    test "a start, a message, an unhook, an end and the read of a branch", ctx do
      dies(ctx, :start, [tree: &hangs/2], fn _ -> order(ctx, 1, "start", start(Stream.uuid())) end)

      runs(ctx)
      uuid = Stream.uuid()
      message = %{"uuid" => uuid, "text" => "hi"}

      dies(ctx, :message, [stream: self()], fn _ -> order(ctx, 2, "message", message) end)
      assert_received {:"$gen_call", _, {:write, _, {:message, ^uuid, "hi"}, _}}
      drop(ctx, 2)

      later = System.os_time(:millisecond) + 3_600_000
      Store.insert(ctx.db, "node_acts", n: 2, state: "hooked", boot: "b1", deadline: later)
      order(ctx, 2, "now", message)
      put_back = &GenServer.cast(&1, {:hook_ended, [2], :back})
      dies(ctx, :unhook, [stream: self()], put_back)
      assert_received {:"$gen_call", _, {:unhook, _, [^uuid]}}
      drop(ctx, 2)

      dies(ctx, :end, [sessions: self()], fn _ -> order(ctx, 2, "end", %{"how" => "now"}) end)
      facts_until(ctx, start_node(ctx), &told?(&1, "gone", 1))
      stop_supervised!(Sessions.Node)
      dies(ctx, :head, [head: &hangs/2], fn _ -> :ok end)
    end

    test "a take-back and a word", ctx do
      {lost, _session} = lost_message(ctx)
      dies(ctx, :word, [stream: self()], fn _ -> :ok end)
      assert_received {:"$gen_call", _, {:pass_over, _, ^lost}}

      drop(ctx, 1)
      Store.insert(ctx.db, "node_acts", n: 2, state: "begun", boot: "b1", deadline: nil)
      message = %{"uuid" => lost, "text" => "again"}
      # The first look must find it, else a word is owed for the message.
      order_row(ctx, 2, "message", message)
      dies(ctx, :take_back, [stream: self()], fn _ -> :ok end)
      assert_received {:"$gen_call", _, {:take_back, _, ^lost, _}}
    end

    test "the look for a process that ran, and the end of an old setup", ctx do
      # A node makes the tables.
      start_node(ctx)
      stop_supervised!(Sessions.Node)
      refused_start(ctx, 1, "d1")
      begin = fn _ -> order(ctx, 1, "start", start(Stream.uuid())) end
      dies(ctx, :ran, [sessions: self()], begin)
      drop(ctx, 1)
      dies(ctx, :setup, [setup: elem(old_setup(ctx, "d3"), 0)], fn _ -> :ok end)
    end
  end

  # `StopClaim.tla`, EndsItsOwn.
  test "an end is for the run it was marked for, and a late one leaves the next run alive", ctx do
    runs(ctx)
    %{id: id, pid: pid, started_at: run} = row(ctx)
    held = [sessions: self(), again_after: 60_000]
    start_node(ctx, held)
    order(ctx, 2, "end", %{"how" => "now"})
    assert_receive {:"$gen_call", _, {{:stop, "d1", :now, _, _, ^run, _}, _}}, scaled(5_000)
    stop_supervised!(Sessions.Node)

    # The agent runs again by the time the act is made again.
    Table.update(ctx.table, id, started_at: run + 1)
    start_node(ctx, held)
    assert_receive {:"$gen_call", _, {{:stop, "d1", :now, _, _, ^run, _}, _}}, scaled(5_000)
    stop_supervised!(Sessions.Node)

    facts = facts_until(ctx, start_node(ctx), &fact(&1, 2))
    assert %{outcome: {2, "done"}} = fact(facts, 2)
    assert row(ctx).status == "running"
    assert alive?(pid)
    stop_supervised!(Sessions.Node)

    # An older release stored no run with its mark.
    Store.insert(ctx.db, "node_acts", n: 3, state: "begun", boot: "b1", deadline: nil)
    start_node(ctx, held)
    order(ctx, 3, "end", %{"how" => "now"})
    assert_receive {:"$gen_call", _, {{:stop, "d1", :now, _, _, nil, _}, _}}, scaled(5_000)
  end

  # The stop answers at its deadline, and `Sessions` is killed before it wrote that the stop was
  # late. The next `Sessions` reads a stop that a restart cut, and the row runs again.
  test "an end that is unknown stays owed when a restart lost the late stop", ctx do
    Process.exit(ctx.sessions, :kill)
    ctx = %{ctx | sessions: own_sessions(ctx)}
    node = start_node(ctx)
    order(ctx, 1, "start", start(Stream.uuid()))
    facts_until(ctx, node, &(told?(&1, "turn", 1) && fact(&1, 1)))
    %{pid: pid, proc_start: start, start_order: run} = row(ctx)
    assert Sessions.Node.ends_owed(ctx.db, "test") == []
    assert {:ok, %{status: 0}} = kill(pid, "-STOP")
    order(ctx, 2, "end", %{"how" => "now"})
    in_state(ctx.sessions, &match?(%{pending: %{"d1" => %{kind: :stop}}}, &1))

    {:ok, held} = Store.hold(db(ctx))
    Agent.update(ctx.clock, &(&1 + 60_000))
    in_state(ctx.sessions, &({:check, "d1"} in &1.owed))
    send(ctx.sessions, :look)
    in_state(node, &match?(%{answers: %{"d1" => {2, _, {:unknown, :deadline}}}}, &1))
    ref = Process.monitor(ctx.sessions)
    Process.exit(ctx.sessions, :kill)
    assert_receive {:DOWN, ^ref, _, _, _}
    :ok = Store.let_go(held)
    assert %{outcome: {2, "unknown"}} = fact(facts_until(ctx, node, &fact(&1, 2)), 2)
    stop_supervised!(Sessions.Node)

    ctx = %{ctx | sessions: own_sessions(ctx)}
    {:ok, _} = await(fn -> if row(ctx).status == "running", do: {:ok, :runs} end, scaled(20_000))
    assert alive?(pid)
    # The rows alone say nothing of it any more. The stored outcome does.
    assert Sessions.ends_owed(ctx.sessions) == {:ok, []}
    record = %{pid: pid, start: start}
    owed = [%{name: "d1", socket: row(ctx).socket, run: run, end: 2, record: record}]
    assert Sessions.Node.ends_owed(ctx.db, "test") == owed

    # Its process is gone.
    kill(pid, "-KILL")

    {:ok, _} =
      await(
        fn ->
          Sessions.cue(ctx.sessions, %{topic: "stream:test"})
          if row(ctx).status == "stopped", do: {:ok, :stopped}
        end,
        scaled(10_000)
      )

    assert Sessions.Node.ends_owed(ctx.db, "test") == []
  end

  test "an orphan is owed an end with no order, and a start that is not decided is not", ctx do
    row = %{host: "test", role: "delegate", account: "work", cwd: ctx.dir, start_order: "5f:1:1"}
    named = [pid: 7, proc_start: "Sat Nov 7 09:00:00 2026"]

    for {name, status, more} <- [
          {"left", "orphan", named},
          {"no-pid", "orphan", []},
          {"begins", "starting", named},
          {"runs", "running", named},
          {"over", "stopped", named}
        ] do
      id = Table.starting(ctx.table, Map.merge(row, %{name: name, socket: name}))
      Table.update(ctx.table, id, [status: status] ++ more)
    end

    # It would read that none of them runs. The rows need the node's own table beside them.
    Process.exit(ctx.sessions, :kill)
    start_node(ctx)
    owed = for o <- Sessions.Node.ends_owed(ctx.db, "test"), do: {o.name, o.end, o.record}
    record = %{pid: 7, start: "Sat Nov 7 09:00:00 2026"}
    assert Enum.sort(owed) == [{"left", 0, record}, {"no-pid", 0, nil}]
  end

  test "a start takes the viewer's size its order names", ctx do
    launch = headless(ctx, :on_message)

    for bad <- [{0, 5}, {80, 1}, "80x24"] do
      assert Sessions.start(ctx.sessions, "d1", ctx.account, launch ++ [size: bad]) ==
               {:refused, {:bad, :size}}
    end

    assert Sessions.ran(ctx.sessions, "d1") == {:refused, :no_session}
    {:ok, _} = Sessions.start(ctx.sessions, "d1", ctx.account, launch ++ [size: {91, 33}])
    assert Sessions.ran(ctx.sessions, "d1") == {:ok, true}
    {:ok, panes} = Tmux.list_panes(ctx.server)
    %{pane: pane} = Enum.find(panes, &(&1.tag == "d1"))
    assert {:ok, %{width: 91}} = Tmux.capture(ctx.server, pane, "d1")
  end

  test "a boot has one id, and a host that gives none is refused", ctx do
    path = Path.join(ctx.dir, "boot_id")
    linux = %{programs() | os: :linux}
    assert Sessions.Node.boot(linux, path) == {:refused, {:boot, :enoent}}
    File.write!(path, "5f0c\n")
    assert Sessions.Node.boot(linux, path) == {:ok, "5f0c"}
    File.write!(path, "\n")
    assert Sessions.Node.boot(linux, path) == {:refused, {:boot, :empty}}

    # macOS has no such file. This `sysctl` answers only for the name of the boot's id.
    sysctl = Path.join(ctx.dir, "sysctl")

    File.write!(
      sysctl,
      ~s(#!#{program!(:sh)}\n[ "$*" = "-n kern.bootsessionuuid" ] && echo 7A1E\n)
    )

    File.chmod!(sysctl, 0o755)
    mac = %{linux | os: :darwin, paths: Map.put(linux.paths, :sysctl, sysctl)}
    assert Sessions.Node.boot(mac, path) == {:ok, "7A1E"}
    none = %{mac | paths: Map.delete(mac.paths, :sysctl)}
    assert Sessions.Node.boot(none, path) == {:refused, {:boot, {:no_program, :sysctl}}}

    # The host that runs this test has one.
    assert {:ok, id} = Sessions.Node.boot(programs())
    assert Sessions.Node.boot(programs()) == {:ok, id}
  end

  # F-1002: a `sysctl` that never answers ends at its bound as an unknown, never a refusal of the
  # host. The node's bound is 30 s, `boot_bound/0`; this test passes a short one of its own.
  @subject_bound 300

  test "a boot whose sysctl never answers is unknown at its bound", ctx do
    sysctl = Path.join(ctx.dir, "sysctl")
    File.write!(sysctl, "#!#{program!(:sh)}\nexec #{program!(:sleep)} 120\n")
    File.chmod!(sysctl, 0o755)
    linux = %{programs() | os: :linux}
    mac = %{linux | os: :darwin, paths: Map.put(linux.paths, :sysctl, sysctl)}
    assert Sessions.Node.boot_bound() == 30_000

    assert Sessions.Node.boot(mac, Path.join(ctx.dir, "boot_id"), @subject_bound) ==
             {:unknown, {:boot, {:timeout, @subject_bound}}}
  end

  test "HostSeat rule 10: the setup runs once in a new worktree, before the agent", ctx do
    log = Path.join(ctx.dir, "log")
    node = start_node(ctx, setup: setup_of(ctx, "echo setup >> #{log}"))
    order(ctx, 1, "start", start(Stream.uuid()))
    facts = facts_until(ctx, node, &told?(&1, "turn", 1))
    assert %{outcome: {1, "done"}} = fact(facts, 1)
    assert File.read!(log) == "setup\n"
    assert File.exists?(Path.join(ctx.dir, "mark"))
    assert Setups.all(ctx.db) == []

    order(ctx, 2, "end", %{"how" => "now"})
    facts_until(ctx, node, &told?(&1, "gone", 1))
    order(ctx, 3, "start", start(Stream.uuid()), "d1", 2)
    facts = facts_until(ctx, node, &fact(&1, 3))
    assert %{outcome: {3, "done"}} = fact(facts, 3)
    assert File.read!(log) == "setup\n"
  end

  test "HostSeat rule 11: a setup that fails refuses the start, and no agent runs", ctx do
    node = start_node(ctx, setup: setup_of(ctx, "echo no such target; exit 2"))
    order(ctx, 1, "start", start(Stream.uuid()))
    facts = facts_until(ctx, node, &fact(&1, 1))
    assert %{outcome: {1, "refused"}, body: %{"reason" => reason}} = fact(facts, 1)
    assert reason =~ "no such target"
    refute Map.has_key?(fact(facts, 1).body, "ran")
    refute File.exists?(Path.join(ctx.dir, "mark"))
    assert {row(ctx), Setups.all(ctx.db)} == {nil, []}
  end

  test "HostGit rule 13: no agent starts where a setup is not done, a resume neither", ctx do
    cwd = headless(ctx, :on_message)[:cwd]
    setup = setup_of(ctx, "exit 0")
    node = start_node(ctx, setup: setup, tree: fn _agent, _start -> {:setting, cwd} end)
    order(ctx, 1, "start", %{start(Stream.uuid()) | "project" => "plain"})
    order(ctx, 2, "start", %{start(Stream.uuid()) | "resume" => Stream.uuid()}, "d2")
    facts = facts_until(ctx, node, &(fact(&1, 1) && fact(&1, 2)))

    for n <- [1, 2] do
      assert %{outcome: {^n, "refused"}, body: %{"reason" => reason}} = fact(facts, n)
      assert reason =~ "not_done"
    end

    assert row(ctx) == nil
    # Its own setup may begin again there, and then its agent starts.
    order(ctx, 3, "start", start(Stream.uuid()), "d3")
    facts = facts_until(ctx, node, &fact(&1, 3))
    assert %{outcome: {3, "done"}} = fact(facts, 3)
  end

  test "HostSeat rule 10: an end stops a setup, and another agent never waits for one", ctx do
    up = Path.join(ctx.dir, "up")
    node = start_node(ctx, setup: setup_of(ctx, ": > #{up}; sleep 180"))
    order(ctx, 1, "start", start(Stream.uuid()))
    exists(up)
    order(ctx, 2, "start", %{start(Stream.uuid()) | "project" => "plain"}, "d2")
    facts = facts_until(ctx, node, &fact(&1, 2))
    assert %{outcome: {2, "done"}} = fact(facts, 2)
    assert fact(facts, 1) == nil

    order(ctx, 3, "end", %{"how" => "now"})
    facts = facts_until(ctx, node, &fact(&1, 3))
    assert %{outcome: {1, "refused"}, body: %{"reason" => "given_up"}} = fact(facts, 1)
    assert %{outcome: {3, "refused"}, body: %{"reason" => "no_session"}} = fact(facts, 3)
    assert {row(ctx), Setups.all(ctx.db)} == {nil, []}
  end

  test "HostSeat rule 12: a node that starts again ends the setup that runs, then begins again",
       ctx do
    [log, first, go] = for name <- ~w(log first go), do: Path.join(ctx.dir, name)

    script = """
    echo run >> #{log}
    if [ -e #{go} ]; then
      read p < #{first}; kill -0 $p 2>/dev/null && echo beside >> #{log}
      exit 0
    fi
    trap '' TERM; echo $$ > #{first}.new; mv #{first}.new #{first}
    sleep 180
    """

    start_node(ctx, setup: setup_of(ctx, script))
    order(ctx, 1, "start", start(Stream.uuid()))
    exists(first)
    stop_supervised!(Sessions.Node)
    assert [%{agent: "d1"}] = Setups.all(ctx.db)
    write_pipe!(go, "")
    node = start_node(ctx, setup: setup_of(ctx, script))
    Sessions.Node.look(node)
    facts = facts_until(ctx, node, &fact(&1, 1))
    assert %{outcome: {1, "done"}} = fact(facts, 1)
    assert File.read!(log) == "run\nrun\n"
    assert Setups.all(ctx.db) == []
  end

  test "HostSeat rule 12: a setup whose shell was gone before its command is begun again", ctx do
    me = self()
    log = Path.join(ctx.dir, "log")
    killed = :counters.new(1, [])

    # The first group that is kept is dead before the setup goes on.
    write = fn fun ->
      answer = Link.Node.write(ctx.link, fun)

      with %{pid: pid} <- Setups.get(ctx.db, "d1"), 0 <- :counters.get(killed, 1) do
        :counters.add(killed, 1, 1)
        kill(pid, "-KILL")
        {:ok, :gone} = await(fn -> if alive?(pid), do: :alive, else: {:ok, :gone} end)
      end

      send(me, :wrote)
      answer
    end

    setup = setup_of(ctx, "echo setup >> #{log}")
    node = start_node(ctx, setup: setup, write: write, again_after: 20)
    order(ctx, 1, "start", start(Stream.uuid()))
    facts = facts_until(ctx, node, &fact(&1, 1))
    assert %{outcome: {1, "done"}} = fact(facts, 1)
    assert :counters.get(killed, 1) == 1
    assert File.read!(log) == "setup\n"
    assert Setups.all(ctx.db) == []
  end

  test "HostSeat rule 11: a setup that can't be ended is told left, and gone in the end", ctx do
    # This host's `kill` reaches nothing, as for a process that can't die.
    deaf = put_in(programs().host.kill, program!(true))
    setup = setup_of(ctx, "sleep 180 >/dev/null 2>&1 &")
    node = start_node(ctx, setup: %{setup | programs: deaf})
    order(ctx, 1, "start", start(Stream.uuid()))
    facts = facts_until(ctx, node, &told?(&1, "left", 1))
    assert %{outcome: {1, "unknown"}} = fact(facts, 1)
    left = Enum.find(facts, &(&1.kind == "left"))
    assert %{"tries" => 3, "reason" => "not_dead", "pid" => _} = left.body
    assert left.body["run"] == Orders.key(ctx.store, %{n: 1, fence: 1})

    # An end is answered, and nothing else of the agent is carried out.
    order(ctx, 2, "end", %{"how" => "now"})
    order(ctx, 3, "start", start(Stream.uuid()), "d1", 2)
    facts = facts_until(ctx, node, &told?(&1, "left", 2))
    assert %{outcome: {2, "unknown"}} = fact(facts, 2)
    assert {fact(facts, 3), row(ctx)} == {nil, nil}

    File.write!(Path.join(ctx.dir, "mark"), "")
    :sys.replace_state(node, &put_in(&1.setup.programs, programs()), scaled(5_000))
    order(ctx, 4, "end", %{"how" => "now"}, "d1", 1)
    facts = facts_until(ctx, node, &fact(&1, 3))
    gone = Enum.find(facts, &(&1.kind == "gone"))
    assert %{fence: 1, body: %{"ran" => false, "exited" => []}} = gone
    assert Setups.all(ctx.db) == []
  end

  test "a start that names what the node runs with is begun, and another one refused", ctx do
    node = start_node(ctx, runs_with: "3-aa")
    order(ctx, 1, "start", %{start(Stream.uuid()) | "commit" => "3-bb"})
    facts = facts_until(ctx, node, &fact(&1, 1))
    assert %{outcome: {1, "refused"}, body: %{"reason" => ~s(["commit","c1"])}} = fact(facts, 1)
    order(ctx, 2, "start", %{start(Stream.uuid()) | "commit" => "3-aa"}, "d1", 2)
    assert %{outcome: {2, "done"}} = fact(facts_until(ctx, node, &fact(&1, 2)), 2)
  end

  # The setup of project `app`, one command of `sh`. A file is the mark of its worktree.
  describe "an own end (HostIdle)" do
    # The hello of an instance that names the connection. This process is the carrier.
    defp named(ctx, name) do
      :ok = Link.Node.connect(ctx.link, self())
      {:ok, %{node: id}} = Link.Node.status(ctx.link)
      said = %{v: Link.Wire.version(), commit: "c1", state: "up", node: id, era: 1, applied: 0}
      line = JSON.encode!(%{hello: Map.merge(said, %{reads: [], knows: [], name: name})})
      send(ctx.link, {:link_in, self(), line})
      assert {:ok, %{name: ^name}} = Link.Node.connection(ctx.link)
    end

    defp own(name), do: %{"how" => "own", "connection" => name}

    # An agent whose first turn is over.
    defp finished(ctx) do
      node = start_node(ctx)
      order(ctx, 1, "start", start(Stream.uuid()))
      facts_until(ctx, node, &told?(&1, "turn", 1))
      node
    end

    test "ends an idle agent in the connection that it names", ctx do
      named(ctx, "one")
      node = finished(ctx)
      order(ctx, 2, "end", own("one"))
      facts = facts_until(ctx, node, &(fact(&1, 2) && told?(&1, "gone", 1)))
      assert %{outcome: {2, "done"}} = fact(facts, 2)
      assert "end" in HeadlessStandIn.taken(ctx.dir)
    end

    # As `Delegates` keeps such an agent on the instance's own host. That rule's test has the same steps.
    test "is stale while a command of the agent runs, and names it", ctx do
      fifo = Path.join(ctx.dir, "bg.fifo")
      {_, 0} = System.cmd(program!(:mkfifo), [fifo])
      named(ctx, "one")
      node = finished(ctx)
      uuid = Stream.uuid()
      order(ctx, 2, "message", %{"uuid" => uuid, "text" => "bg go"})
      facts_until(ctx, node, &told?(&1, "turn", 2))

      order(ctx, 3, "end", own("one"))
      facts = facts_until(ctx, node, &fact(&1, 3))
      assert %{kind: "refused", body: body} = fact(facts, 3)
      named = [["t-#{uuid}", "wait"]]
      assert body == %{"reason" => "stale", "cause" => "commands", "commands" => named}

      for line <- ["end\n", "init\n", "end\n"], do: write_pipe!(fifo, line)
      facts_until(ctx, node, &told?(&1, "turn", 3))
      order(ctx, 4, "end", own("one"))
      assert %{outcome: {4, "done"}} = fact(facts_until(ctx, node, &fact(&1, 4)), 4)
    end

    test "is stale for an agent that lost its login, and says so", ctx do
      named(ctx, "one")
      node = finished(ctx)
      # Its process stays, as `HeadlessStandIn` plays it. One that exits needs no end.
      File.write!(Path.join(ctx.dir, "logged_out"), "logged_out stays")
      order(ctx, 2, "message", %{"uuid" => Stream.uuid(), "text" => "One more."})
      facts = facts_until(ctx, node, &told?(&1, "turn", 2))
      # Not `stopped`: that is told of the turns that a report waits for.
      assert [_, %{body: %{"error" => "authentication_failed"} = lost}] =
               Enum.filter(facts, &(&1.kind == "turn"))

      refute lost["stopped"]
      order(ctx, 3, "end", own("one"))
      assert %{kind: "refused", body: body} = fact(facts_until(ctx, node, &fact(&1, 3)), 3)
      assert body == %{"reason" => "stale", "cause" => "login"}

      # The next turn runs, and the last result is still that one.
      File.rm!(Path.join(ctx.dir, "logged_out"))
      order(ctx, 4, "message", %{"uuid" => Stream.uuid(), "text" => "ask"})
      facts_until(ctx, node, &fact(&1, 4))
      order(ctx, 5, "end", own("one"))
      assert %{body: body} = fact(facts_until(ctx, node, &fact(&1, 5)), 5)
      assert body == %{"reason" => "stale", "cause" => "passing"}
    end

    test "NoName: is stale in a later connection, and while there is none", ctx do
      node = finished(ctx)
      order(ctx, 2, "end", own("one"))
      named(ctx, "two")
      order(ctx, 3, "end", own("one"))
      facts = facts_until(ctx, node, &(fact(&1, 2) && fact(&1, 3)))
      passing = %{"reason" => "stale", "cause" => "passing"}

      for n <- [2, 3],
          do: assert(%{kind: "refused", body: ^passing} = fact(facts, n))

      refute told?(facts, "gone", 1)
      assert row(ctx).status == "running"
    end

    test "BehindUnread: is stale with a message behind it, and the agent reads that", ctx do
      named(ctx, "one")
      node = finished(ctx)
      uuid = Stream.uuid()
      # The message is there first, so no look finds the end alone.
      order_row(ctx, 3, "message", %{"uuid" => uuid, "text" => "One more."})
      order(ctx, 2, "end", own("one"))
      facts = facts_until(ctx, node, &(fact(&1, 2) && fact(&1, 3)))
      assert %{kind: "refused", body: %{"cause" => "passing"}} = fact(facts, 2)
      assert %{kind: "done"} = fact(facts, 3)
      assert "message #{uuid}" in HeadlessStandIn.taken(ctx.dir)
    end

    test "SecondFault: two ends for one run are both done, in either order", ctx do
      named(ctx, "one")
      node = finished(ctx)
      order(ctx, 2, "end", own("one"))
      order(ctx, 3, "end", %{"how" => "after_messages"})
      order(ctx, 4, "end", own("one"))
      facts = facts_until(ctx, node, &(fact(&1, 2) && fact(&1, 3) && fact(&1, 4)))
      assert for(n <- 2..4, do: fact(facts, n).kind) == ["done", "done", "done"]
    end
  end

  # The first turn stays open, and the test plays what the log says of the line.
  describe "an interrupt (HostInterrupt)" do
    setup ctx do
      named(ctx, "one")
      uuid = Stream.uuid()
      node = start_node(ctx, interrupt_within: scaled(5_000))
      order(ctx, 1, "start", put_in(start(uuid), ["first", "text"], "retry"))
      facts_until(ctx, node, &fact(&1, 1))
      %{node: node, uuid: uuid, body: %{"turn" => uuid, "connection" => "one"}}
    end

    test "stops the named turn, passes the message before it, and that one has its turn", ctx do
      waits = Stream.uuid()
      order(ctx, 2, "message", %{"uuid" => waits, "text" => "go on"})
      order(ctx, 3, "interrupt", ctx.body)
      asked(ctx, 3)
      # Its outcome is not known yet. The answer says nothing.
      log(ctx, [answer(ctx, 3)])
      settled(ctx.node)
      refute fact(facts(ctx), 3)
      log(ctx, [interrupted(), result(ctx)])
      facts = facts_until(ctx, ctx.node, &(fact(&1, 3) && fact(&1, 2)))

      assert %{kind: "done", body: body} = fact(facts, 3)

      assert body ==
               %{"interrupted" => "turn", "subagents" => [], "count" => 0, "reason" => nil}

      assert %{kind: "done"} = fact(facts, 2)
      taken = ["message #{ctx.uuid}", "interrupt", "message #{waits}"]
      assert HeadlessStandIn.taken(ctx.dir) == taken
    end

    test "goes one at a time, and names the subagents that it ended", ctx do
      task = %{type: "system", task_id: "t1", description: "Read all", status: "stopped"}
      log(ctx, [Map.put(task, :subtype, "task_started")])
      order(ctx, 2, "interrupt", ctx.body)
      asked(ctx, 2)
      order(ctx, 3, "interrupt", ctx.body)
      settled(ctx.node)
      assert [_, [2, "begun"]] = marks(ctx)
      # The turn ended by itself first.
      ended = Map.put(task, :subtype, "task_notification")
      log(ctx, [result(ctx), ended, answer(ctx, 2)])
      facts = facts_until(ctx, ctx.node, &fact(&1, 3))
      assert %{kind: "done", body: body} = fact(facts, 2)
      assert %{"interrupted" => "subagents", "subagents" => ["Read all"], "count" => 1} = body
      assert %{kind: "refused", body: %{"reason" => "turn_ended"}} = fact(facts, 3)
    end

    test "is refused with its reason, and nothing is written", ctx do
      order(ctx, 2, "interrupt", %{ctx.body | "connection" => "none"})
      order(ctx, 3, "interrupt", %{ctx.body | "turn" => Stream.uuid()})
      order(ctx, 4, "interrupt", ctx.body, "d1", 2)
      order(ctx, 5, "interrupt", ctx.body, "d9")
      order(ctx, 6, "interrupt", Map.delete(ctx.body, "turn"))
      facts = facts_until(ctx, ctx.node, fn facts -> Enum.all?(2..6, &fact(facts, &1)) end)
      reasons = for n <- 2..6, do: {fact(facts, n).kind, fact(facts, n).body["reason"]}
      assert Enum.all?(reasons, &match?({"refused", _}, &1))

      assert ["stale", "no_message", "no_process", "no_process", _] =
               Enum.map(reasons, &elem(&1, 1))

      assert HeadlessStandIn.taken(ctx.dir) == ["message #{ctx.uuid}"]
    end

    test "has its outcome from the log over a node that starts again", ctx do
      order(ctx, 2, "interrupt", ctx.body)
      asked(ctx, 2)
      stop_supervised!(Sessions.Node)
      log(ctx, [answer(ctx, 2), interrupted(), result(ctx)])
      node = start_node(ctx)
      facts = facts_until(ctx, node, &fact(&1, 2))
      assert %{kind: "done", body: %{"interrupted" => "turn"}} = fact(facts, 2)

      # It is told once: one more start tells nothing of it, and writes nothing.
      stop_supervised!(Sessions.Node)
      settled(start_node(ctx))
      assert Enum.count(facts(ctx), &(&1.about == 2)) == 1
      assert HeadlessStandIn.taken(ctx.dir) == ["message #{ctx.uuid}", "interrupt"]
    end

    test "is unknown when an end behind it ends the process first", ctx do
      order(ctx, 2, "interrupt", ctx.body)
      asked(ctx, 2)
      order(ctx, 3, "end", %{"how" => "now"})
      facts = facts_until(ctx, ctx.node, &(fact(&1, 2) && told?(&1, "gone", 1)))
      assert %{kind: "unknown", body: %{"reason" => "exited"}} = fact(facts, 2)
    end

    # The stand-in took the line of order `n`.
    defp asked(ctx, n) do
      cues_until(ctx, ctx.node, fn ->
        Interrupt.outcome(fold(ctx, row(ctx).session_id), id(ctx, n)) == :open
      end)

      read = fn -> if "interrupt" in HeadlessStandIn.taken(ctx.dir), do: {:ok, :taken} end
      assert {:ok, _} = await(read, scaled(10_000))
    end

    defp id(ctx, n), do: "interrupt-" <> Orders.key(ctx.store, %{n: n, fence: 1})

    defp answer(ctx, n),
      do: %{type: "control_response", response: %{subtype: "success", request_id: id(ctx, n)}}

    defp interrupted,
      do: %{type: "user", message: %{content: [%{text: "[Request interrupted by user]"}]}}

    defp result(ctx),
      do: %{type: "result", result: "", uuid: "r1", user_message_uuids: [ctx.uuid]}

    defp log(ctx, events) do
      log = Path.join([ctx.dir, "streams", row(ctx).session_id, "events.jsonl"])
      File.write!(log, for(e <- events, do: [JSON.encode!(e), "\n"]), [:append])
      {:ok, _} = Stream.read(ctx.stream)
    end
  end

  defp setup_of(ctx, script) do
    mark = Path.join(ctx.dir, "mark")
    env = %{"PATH" => Path.dirname(program!(:sleep))}
    app = %{setup: [[program!(:sh), "-c", script]], setup_timeout: scaled(60_000), env: env}

    %{
      project: &if(&1 == "app", do: app),
      read: fn _agent, _start -> {:ok, if(File.exists?(mark), do: :done, else: :owed)} end,
      begin: fn _agent, _start -> :ok end,
      mark: fn _agent, _start -> File.write(mark, "") end,
      programs: programs(),
      reaper: nil,
      grace: 300,
      every: 50
    }
  end

  defp exists(path) do
    read = fn -> if File.exists?(path), do: {:ok, :there}, else: {:not_yet, path} end
    assert {:ok, _} = await(read, scaled(20_000))
  end

  # Starts a node, waits until its act of `kind` runs, kills the node, and sees the act over.
  defp dies(ctx, kind, more, begin) do
    node = start_node(ctx, [again_after: 60_000] ++ more)
    begin.(node)

    act = fn ->
      Enum.find_value(state_of(node).jobs, fn {_ref, {_agent, _n, job, pid}} ->
        if elem(job, 0) == kind, do: {:ok, pid}
      end)
    end

    {:ok, pid} = await(act, scaled(10_000))
    ref = Process.monitor(pid)

    # It still runs, so what ends it is the node's end.
    assert Process.alive?(pid)
    Process.exit(node, :kill)

    # Another process kills the act, so the monitor may find it gone. Either reason says that it is over.
    assert_receive {:DOWN, ^ref, :process, ^pid, why}, scaled(5_000)
    assert why in [:killed, :noproc]
  end

  defp hangs(_agent, _what), do: receive(do: (:never -> :ok))

  # The order `n` was never there.
  defp drop(ctx, n) do
    for table <- ~w(node_orders node_acts),
        do: Store.query(ctx.db, "DELETE FROM #{table} WHERE n = ?1", [n])
  end

  # d1 runs by order 1, its first turn is told, and no node is there.
  defp runs(ctx) do
    node = start_node(ctx)
    if marks(ctx) == [], do: order(ctx, 1, "start", start(Stream.uuid()))
    facts_until(ctx, node, &(told?(&1, "turn", 1) && fact(&1, 1)))
    stop_supervised!(Sessions.Node)
  end

  # The setup of a start that was settled left a group, and `ps` waits for the gate. No process can have
  # its number, and this host's `kill` reaches nothing. A test of an act that dies held never opens the
  # gate: the node dies while its `ps` waits, and that `ps` outlives it. So the gate opens at the test's end.
  defp old_setup(ctx, agent) do
    Store.query(ctx.db, Setups.schema(), [])
    run = Orders.key(ctx.store, %{n: 9, fence: 1})
    Setups.keep(ctx.db, agent, run, "b1", {99_999_999, "never"})
    {slow, gate} = gated(ctx, program!(:ps))
    on_exit(fn -> write_pipe!(gate, "") end)
    deaf = put_in(programs().host.kill, program!(true))
    {%{setup_of(ctx, "") | programs: put_in(deaf.paths.ps, slow)}, gate}
  end

  # The store is busy at the first read about `agent`.
  defp busy_once(agent) do
    me = self()
    first = :atomics.new(1, [])

    fn db, order ->
      if order.agent == agent and :atomics.add_get(first, 1, 1) == 1 do
        send(me, :busy)
        raise Store.Busy
      end

      Link.Node.behind(db, order)
    end
  end

  # The start of order 1 dies once its message is marked, and the message reads undelivered. The order has
  # no outcome yet, and no node is there.
  defp lost_message(ctx) do
    dies = Path.join(ctx.dir, "dies")
    File.write!(dies, "#!#{program!(:sh)}\nexit 3\n")
    File.chmod!(dies, 0o755)
    lost = Stream.uuid()
    {claude, gate} = gated(ctx, dies)
    node = start_node(ctx, launch: launches(ctx, claude))
    order(ctx, 1, "start", start(lost))

    # It dies only once its message is marked, else there is none to pass over, and once the line is in
    # its pipe: a claim that opens the pipe of a dead program waits its whole 5 s, and `Sessions` with it.
    cues_until(ctx, node, fn ->
      outcome(ctx, lost) == :writing and
        not is_map_key(fold(ctx, row(ctx).session_id).lines, lost)
    end)

    stop_supervised!(Sessions.Node)
    write_pipe!(gate, "")
    Agent.update(ctx.clock, &(&1 + 60_000))
    # `Cues` hands `Sessions` the stream's cue in an app; it finds the program gone.
    cue = fn -> Sessions.cue(ctx.sessions, %{topic: "stream:test"}) end
    read = fn -> {:ok, {row(ctx).status, outcome(ctx, lost)}} end
    {:ok, _} = await_cued(ctx.sessions, cue, read, &(&1 == {"stopped", :undelivered}))
    {lost, row(ctx).session_id}
  end

  # The row as `Sessions` leaves it when it lost the start, and the order's mark.
  defp refused_start(ctx, n, name) do
    launch = headless(ctx, :on_message) ++ [order: Orders.key(ctx.store, %{n: n, fence: 1})]
    {:ok, _} = Sessions.start(ctx.sessions, name, ctx.account, launch)
    %{id: id} = Table.get(ctx.table, "test", name)
    Table.update(ctx.table, id, status: "refused", reason: "interrupted", session_id: nil)
    Store.insert(ctx.db, "node_acts", n: n, state: "begun", boot: "b1", deadline: 0)
  end

  # It looks only when the test says so.
  defp own_sessions(ctx) do
    child = {Sessions, Keyword.put(ctx.opts, :look, 600_000)}
    start_supervised!(Supervisor.child_spec(child, id: make_ref(), restart: :temporary))
  end

  defp in_state(pid, ok?) do
    read = fn -> if ok?.(:sys.get_state(pid, scaled(20_000))), do: {:ok, :so} end
    assert {:ok, _} = await(read, scaled(20_000))
  end

  defp db(ctx), do: Path.join(ctx.dir, "caf.db")
  defp row(ctx), do: Table.get(ctx.table, "test", "d1")
  defp fold(ctx, session), do: Stream.Table.get(ctx.db, "test", session)

  defp outcome(ctx, uuid) do
    with %{session_id: session} when session != nil <- row(ctx),
         %{} = fold <- fold(ctx, session),
         do: Fold.outcome(fold, uuid)
  end

  defp start_node(ctx, more \\ []) do
    me = self()

    write = fn fun ->
      answer = Link.Node.write(ctx.link, fun)
      send(me, :wrote)
      answer
    end

    opts = [
      db: db(ctx),
      home: ctx.dir,
      host: "test",
      store: ctx.store,
      commit: "c1",
      boot: "b1",
      orders: fn -> Link.Node.orders(ctx.link, 0) end,
      behind: &Link.Node.behind/2,
      write: write,
      sessions: ctx.sessions,
      stream: ctx.stream,
      press: ctx.press,
      launch: launches(ctx, ctx.claude),
      tree: fn _agent, _start -> {:ok, headless(ctx, :on_message)[:cwd]} end,
      mcp: fn _agent, _start -> {:ok, "/none/mcp.json"} end,
      left: fn _groups -> {:ok, []} end,
      head: fn _agent, _run -> {:unknown, :no_checkout} end,
      setup: nil,
      again_after: 200
    ]

    # One that crashes stays away, so no test passes over it.
    child = Supervisor.child_spec({Sessions.Node, Keyword.merge(opts, more)}, restart: :temporary)
    node = start_supervised!(child)
    Process.put(:node, node)
    node
  end

  defp launches(ctx, claude) do
    own = Keyword.take(headless(ctx, :on_message), [:env, :tool_timeout])
    fn _agent, _start -> {:ok, ctx.account, [claude: claude] ++ own} end
  end

  defp start(uuid) do
    %{
      "commit" => "c1",
      "start_id" => 7,
      "account" => "work",
      "project" => "app",
      "branch" => "unit/a",
      "model" => "opus",
      "effort" => nil,
      "parent" => "main",
      "meta" => nil,
      "resume" => nil,
      "permission_mode" => "plan",
      "viewer" => [120, 40],
      "variables" => %{},
      "first" => %{"uuid" => uuid, "text" => "begin"}
    }
  end

  defp order(ctx, n, kind, body, agent \\ "d1", fence \\ 1) do
    order_row(ctx, n, kind, body, agent, fence)
    Sessions.Node.look(Process.get(:node))
  end

  defp order_row(ctx, n, kind, body, agent \\ "d1", fence \\ 1) do
    row = [n: n, agent: agent, kind: kind, fence: fence, body: JSON.encode!(body), at: 0]
    Store.insert(ctx.db, "node_orders", row)
  end

  defp marks(ctx), do: Store.query(ctx.db, "SELECT n, state FROM node_acts ORDER BY n", [])

  defp facts(ctx) do
    columns = [:n, :agent, :kind, :fence, :about, :body]

    for f <- Store.select(ctx.db, "node_facts", columns, "1 ORDER BY n", []),
        do: Map.merge(f, %{body: JSON.decode!(f.body), outcome: {f.about, f.kind}})
  end

  defp fact(facts, n), do: Enum.find(facts, &(&1.about == n))
  defp head(facts), do: Enum.find(Enum.reverse(facts), &(&1.kind == "head")).body
  defp told?(facts, kind, n), do: Enum.count(facts, &(&1.kind == kind)) >= n

  defp facts_until(ctx, node, ok?) do
    cues_until(ctx, node, fn -> ok?.(facts(ctx)) end)
    facts(ctx)
  end

  # Hands the node each cue, as `Cues` does, until one makes it true.
  defp cues_until(ctx, node, ok?, deadline \\ nil) do
    deadline = deadline || System.monotonic_time(:millisecond) + scaled(20_000)

    unless ok?.() do
      receive do
        {:cue, cue} -> Sessions.Node.cue(node, cue)
        :wrote -> :ok
      after
        max(deadline - System.monotonic_time(:millisecond), 0) ->
          flunk("no cue made it so: #{inspect({facts(ctx), marks(ctx), row(ctx)})}")
      end

      cues_until(ctx, node, ok?, deadline)
    end
  end

  # The node has read that the turn of `uuid` ended, and holds it.
  defp held_until(ctx, node, uuid) do
    cues_until(ctx, node, fn ->
      Enum.any?(state_of(node).held, fn {_agent, held} -> is_map_key(held, uuid) end)
    end)
  end

  defp told_turns(ctx), do: for(%{kind: "turn", body: body} <- facts(ctx), do: body)

  # It read once with nothing left to do: a look asked for before this was made.
  defp settled(node) do
    :ok = Sessions.Node.look(node)
    for _ <- 1..2, do: state_of(node)
  end
end
