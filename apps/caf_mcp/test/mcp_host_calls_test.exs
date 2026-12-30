defmodule CodingAgentFramework.MCPHostCallsTest do
  # The calls of agents on other hosts (F-891, unit 8b), named after the invariants of
  # `model/tla/HostCall.tla` they hold. The test plays the link: it applies a node's facts and keeps the
  # orders that a write answers. The mail and the app's tools tell the test what they were given.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost, only: [await: 1, scaled: 1, state_of: 1, test_dir: 0]
  import CodingAgentFramework.TestLog

  alias CodingAgentFramework.{Grants, MCP, Store}
  alias CodingAgentFramework.MCP.{HostCaller, HostCalls}

  doctest CodingAgentFramework.MCP.HostCalls

  defmodule StandIn do
    @moduledoc false
    # The mail keeps one message for each key.
    def notify(test, to, text, opts) do
      :now = Keyword.fetch!(opts, :mode)
      send(test, {:mail, self(), to, opts[:key], text})
      receive(do: ({:stored, answer} -> answer), after: (30_000 -> {:unknown, :no_word}))
    end

    def commit(test, caller), do: send(test, {:git_was_read, caller})
  end

  @id "0c5ed4b1-7d0f-4b0e-9a53-3a1f0c0a7a11"
  @other "0c5ed4b1-7d0f-4b0e-9a53-3a1f0c0a7a12"

  setup do
    me = self()
    tree = fn -> [%{name: "app-fix", project: "app", parent: nil}] end

    # The act waits for the test's word.
    act = fn caller, args ->
      send(me, {:act, self(), caller, args})
      receive(do: ({:done, answer} -> answer), after: (30_000 -> {:unknown, :no_word}))
    end

    here = &Map.merge(tool(&1, act), %{place: :instance})

    tools = [
      here.("kb_put"),
      Map.put(here.("kb_early"), :later, fn _ -> true end),
      Map.put(here.("kb_land"), :commit, true),
      Map.put(here.("kb_now"), :moment, true),
      tool("kb_nowhere", act),
      Map.put(tool("kb_there", act), :place, :node)
    ]

    names = ~w(delegates mains services tracker stream unit_git mailbox)a
    parts = for name <- names, do: {name, {StandIn, me}}

    mcp =
      [dir: test_dir(), port: 4791, grants: Grants.new(tree, operator: "op"), acts: :unused] ++
        [
          workstation: "ws",
          transcripts: nil,
          live: fn _ -> :ok end,
          last_run: fn _ -> nil end,
          place: fn _ -> {:refused, :no_worktree} end
        ] ++
        [tool_timeout: 600_000, margin: 60_000, efforts: ~w(low)] ++
        [extensions: [%{name: "kb", scope: %{projects: ["app"]}, tools: tools}]] ++ parts

    path = Path.join(test_dir(), "ws.db")
    {:ok, db} = HostCalls.open(path)
    fence = :atomics.new(1, [])
    :atomics.put(fence, 1, 2)

    # One process writes, as a host's `Link` does.
    link = start_supervised!({Agent, fn -> db end})

    write = fn "mac", fun ->
      orders = written(link, fun)
      for order <- orders, do: send(me, {:order, order})
      {:ok, orders}
    end

    commit = fn "mac", "app-fix", commit, asked? ->
      send(me, {:commit, self(), commit, asked?})
      receive(do: ({:fetched, answer} -> answer), after: (30_000 -> {:waits, :no_word, asked?}))
    end

    caller = [commit: commit, path: path, hosts: ["mac"], mailbox: {StandIn, me}, write: write]
    caller = caller ++ [fence: fn _db, "mac", "app-fix" -> :atomics.get(fence, 1) end]

    c = %{db: db, link: link, fence: fence, mcp_opts: mcp, caller_opts: caller}
    start_mcp(c)
    start_caller(c)
    c
  end

  defp written(link, fun),
    do: Agent.get(link, fn db -> Store.transaction(db, fn -> fun.(db) end) end, scaled(5_000))

  defp tool(name, act) do
    schema = %{type: "object", properties: %{}}
    %{name: name, description: "Its #{name}.", schema: schema, call: act}
  end

  defp start_mcp(c), do: start_supervised!({MCP, c.mcp_opts})

  defp start_caller(c, more \\ []) do
    {_, mcp, _, _} = List.keyfind(Supervisor.which_children(sup()), MCP, 0)
    start_supervised!({HostCaller, more ++ [mcp: mcp] ++ c.caller_opts})
  end

  defp sup, do: ExUnit.fetch_test_supervisor() |> elem(1)

  defp caller_pid do
    {_, pid, _, _} = List.keyfind(Supervisor.which_children(sup()), HostCaller, 0)
    pid
  end

  defp fact(tool, more \\ []) do
    {id, more} = Keyword.pop(more, :id, @id)
    {behind, more} = Keyword.pop(more, :after, [])
    body = %{"call" => id, "tool" => tool, "args" => %{"a" => 1}, "after" => behind}
    fact = %{agent: "app-fix", kind: "call", fence: 2, age: 40, body: body}
    Map.merge(fact, Map.new(more))
  end

  # A fact of the node, applied and cued as the link does it.
  defp tell(c, fact) do
    now = :atomics.get(c.fence, 1)

    {:ok, orders, _} = written(c.link, &HostCalls.apply_fact(&1, "mac", now, fact))

    HostCaller.cue(caller_pid())
    orders
  end

  defp settle(c, order, word) do
    written(c.link, &HostCalls.settle(&1, "mac", order, word))
    HostCaller.cue(caller_pid())
  end

  defp acts(tool, answer) do
    assert_receive {:act, pid, "app-fix", %{"a" => 1}}, scaled(5_000), tool
    send(pid, {:done, answer})
  end

  defp ordered do
    assert_receive {:order, %{kind: "answer", agent: "app-fix", fence: 2} = order}, scaled(5_000)
    order
  end

  defp outcome(order), do: order.body["outcome"]

  defp mailed(answer \\ {:ok, {:queued, 1}}) do
    assert_receive {:mail, pid, "app-fix", key, text}, scaled(5_000)
    send(pid, {:stored, answer})
    {key, text}
  end

  defp state(c, id \\ @id),
    do: HostCalls.get(c.db, %{host: "mac", agent: "app-fix", call: id}).state

  defp when_state(c, state),
    do: await(fn -> if state(c) == state, do: {:ok, state}, else: {:not_yet, state(c)} end)

  # The caller has looked, and no process of it is at a row.
  defp idle do
    pid = caller_pid()
    await(fn -> if state_of(pid).at == %{}, do: {:ok, pid}, else: :not_yet end)
  end

  test "OnceActed: a call is made once, and a fact that comes again gets the same answer", c do
    assert tell(c, fact("kb_put")) == []
    # The same fact while the call goes on.
    assert tell(c, fact("kb_put")) == []
    acts("kb_put", {:ok, 7})
    order = ordered()
    assert order.body == %{"call" => @id, "outcome" => %{"ok" => 7}}

    # A node that lost its store tells it once more.
    assert tell(c, fact("kb_put")) == [order]
    settle(c, order, "done")
    idle()
    assert state(c) == "told"
    refute_received {:act, _, _, _}
    refute_received {:mail, _, _, _, _}
  end

  test "OnceActed: a call that a restart cut is unknown, and is not made again", c do
    tell(c, fact("kb_put"))
    assert_receive {:act, _pid, _, _}, scaled(5_000)
    stop_supervised!(HostCaller)
    start_caller(c)
    assert outcome(ordered()) == %{"unknown" => "cut"}
    refute_received {:act, _, _, _}
  end

  test "an outcome that the call log has is answered from it after a restart", c do
    me = self()

    # The link takes nothing, so the outcome is in the call log alone.
    down = fn "mac", _fun ->
      send(me, :link_is_down)
      {:refused, :no_link}
    end

    stop_supervised!(HostCaller)

    capture_log(fn ->
      start_caller(c, write: down)
      tell(c, fact("kb_put"))
      acts("kb_put", {:refused, :full})
      assert_receive :link_is_down, scaled(5_000)
      stop_supervised!(HostCaller)
    end)

    assert state(c) == "owed"
    start_caller(c)
    assert outcome(ordered()) == %{"refused" => "full"}
    refute_received {:act, _, _, _}
  end

  test "NoStaleAct: a call under an older fence is refused by name, as it comes and as it begins",
       c do
    old = %{"refused" => ["old_fence", 3]}
    :atomics.put(c.fence, 1, 3)
    assert [%{kind: "answer", fence: 2} = order] = tell(c, fact("kb_put"))
    assert outcome(order) == old

    # This one was applied before the agent was given up.
    second = fact("kb_put", id: @other)
    {:ok, [], [_]} = HostCalls.apply_fact(c.db, "mac", 2, second)
    HostCaller.cue(caller_pid())
    assert %{body: %{"call" => @other}} = order = ordered()
    assert outcome(order) == old
    refute_received {:act, _, _, _}
  end

  test "AllHeard: an answer that was refused, or may not have been read, comes as one message",
       c do
    for {word, id} <- [{"refused", @id}, {"unknown", @other}] do
      tell(c, fact("kb_put", id: id))
      acts("kb_put", {:ok, word})
      settle(c, ordered(), word)
      text = ~s(Outcome of your kb_put call #{id}: {"ok":"#{word}"})
      assert mailed() == {"mcp-call:" <> id, text}
    end

    when_state(c, "told")
    idle()
    refute_received {:mail, _, _, _, _}
  end

  test "NotToldUnstored: an outcome that the mail refuses for the agent's host is no told one",
       c do
    tell(c, fact("kb_put"))
    acts("kb_put", {:ok, "stored"})
    settle(c, ordered(), "refused")

    capture_log(fn ->
      {key, text} = mailed({:refused, {:on_host, "mac"}})
      {_, state} = {idle(), state(c)}
      assert state == "mail"
      HostCaller.cue(caller_pid())
      assert {^key, ^text} = mailed()
    end)

    when_state(c, "told")
  end

  test "CommandNotMailed: the outcome of a call that its node keeps is never a message", c do
    for {word, id} <- [{"refused", @id}, {"unknown", @other}] do
      told = fact("kb_put", id: id)
      tell(c, put_in(told.body["kept"], true))
      acts("kb_put", {:ok, word})
      settle(c, ordered(), word)
    end

    when_state(c, "told")
    idle()
    refute_received {:mail, _, _, _, _}

    # The node lost its store, and the caller asks again: the same outcome, and no second act.
    told = fact("kb_put")

    assert [%{body: %{"outcome" => %{"ok" => "refused"}}}] =
             tell(c, put_in(told.body["kept"], true))

    refute_received {:act, _, _, _}

    bad = put_in(told.body["kept"], "yes")

    assert written(c.link, &HostCalls.apply_fact(&1, "mac", 2, bad)) ==
             {:refused, {:bad_fact, "call"}}
  end

  test "CommandNotMailed: nor is that of one whose fact a person passed over", c do
    kept = put_in(fact("kb_put").body["kept"], true)
    # Such a fact may be one that could not be read, so only `true` counts.
    odd = put_in(fact("kb_put", id: @other).body["kept"], "yes")

    for {told, state} <- [{kept, "told"}, {odd, "mail"}] do
      {:ok, [order], [], _} = written(c.link, &HostCalls.passed(&1, "mac", told))
      assert outcome(order) == %{"unknown" => "passed"}
      # The node lost its store before the answer was settled.
      written(c.link, &HostCalls.settle(&1, "mac", order, "unknown"))
      call = %{host: "mac", agent: "app-fix", call: told.body["call"]}
      assert HostCalls.get(c.db, call).state == state
    end
  end

  test "a message that was not stored is stored later, under the same key", c do
    stop_supervised!(HostCaller)
    start_caller(c, again_after: 10)
    tell(c, fact("kb_put"))
    acts("kb_put", {:ok, 7})
    order = ordered()

    log =
      capture_log(fn ->
        settle(c, order, "refused")
        {key, _} = mailed({:unknown, :busy})
        assert {^key, _} = mailed()
        when_state(c, "told")
      end)

    assert log =~ "waits 10 ms"
  end

  test "OutcomeMailed: an early answer is no message, and its outcome is one with the call's id",
       c do
    tell(c, fact("kb_early"))
    order = ordered()
    assert outcome(order) == %{"ok" => %{"call" => @id, "outcome" => "message"}}
    settle(c, order, "refused")
    acts("kb_early", {:ok, 7})
    assert mailed() == {"mcp-call:" <> @id, ~s(Outcome of your kb_early call #{@id}: {"ok":7})}
    idle()
    assert state(c) == "told"
    refute_received {:mail, _, _, _, _}
  end

  test "a restart of MCP tells an early call's outcome unknown, under the call's own id", c do
    tell(c, fact("kb_early"))
    ordered()
    assert_receive {:act, act, _, _}, scaled(5_000)
    stop_supervised!(HostCaller)
    stop_supervised!(MCP)
    start_mcp(c)
    text = ~s(Outcome of your kb_early call #{@id}: {"unknown":"cut"})
    assert mailed() == {"mcp-call:" <> @id, text}

    # The act went on past that restart. What it comes to has the same key, so the mail keeps the first.
    send(act, {:done, {:ok, 7}})
    assert {"mcp-call:" <> @id, _} = mailed()
  end

  test "a tool with another place or none is refused by name, and git is not read here", c do
    reasons = %{
      "kb_nowhere" => "no_place",
      "kb_there" => "on_node",
      "kb_land" => "no_caller_commit"
    }

    for {{tool, reason}, n} <- Enum.with_index(reasons) do
      tell(c, fact(tool, id: String.replace_suffix(@id, "1", "#{n}")))
      assert outcome(ordered()) == %{"refused" => [reason, tool]}
    end

    refute_received {:git_was_read, _}
    refute_received {:act, _, _, _}
  end

  test "NoLateAct: a call of the moment that is too old, or of unknown age, is refused by name",
       c do
    unit_git = put_in(fact("unit_git").body["args"], %{"op" => "remove_worktree"})
    late = [fact("kb_now"), fact("interrupt"), unit_git, fact("service_send")]

    for {fact, n} <- Enum.with_index(late), age <- [60_001, -1] do
      id = String.replace_suffix(@id, "11", "#{n}#{if age < 0, do: 0, else: 1}")
      tell(c, put_in(%{fact | age: age}.body["call"], id))
      assert %{"refused" => ["too_old", ms]} = outcome(ordered())
      assert if(age < 0, do: ms == age, else: ms >= age)
    end

    refute_received {:act, _, _, _}
    # Any other call may come late.
    tell(c, fact("kb_put", id: @other, age: 86_400_000))
    acts("kb_put", {:ok, 1})
    assert outcome(ordered()) == %{"ok" => 1}
  end

  test "NoLateAct: a call of the moment ages while it is here, also over a restart", c do
    stop_supervised!(HostCaller)
    now = fact("kb_now", age: 30_000)
    {:ok, [], _} = written(c.link, &HostCalls.apply_fact(&1, "mac", 2, now))
    back = &Store.query(&1, "UPDATE host_calls SET at = at - 40000", [])
    written(c.link, back)
    start_caller(c)
    assert %{"refused" => ["too_old", ms]} = outcome(ordered())
    assert ms >= 70_000

    # This host's clock was set back after the call came.
    ahead = %{HostCalls.get(c.db, %{host: "mac", agent: "app-fix", call: @id}) | at: 1}
    assert HostCalls.age(ahead) > 30_000
    assert HostCalls.age(%{ahead | at: System.system_time(:millisecond) + 90_000}) < 0
  end

  test "InOrder: a call waits for each earlier one that it names, also over a restart", c do
    third = String.replace_suffix(@id, "11", "13")
    gone = String.replace_suffix(@id, "11", "19")
    tell(c, fact("kb_put"))
    tell(c, fact("kb_early", id: @other))
    # The two were made at once, so neither waits for the other.
    assert_receive {:act, first, _, _}, scaled(5_000)
    assert_receive {:act, second, _, _}, scaled(5_000)

    # It names itself and one that is not known too. Neither holds it.
    tell(c, fact("kb_now", id: third, after: [@id, @other, gone, third]))
    # `kb_early` has answered at once, which is an outcome.
    assert %{body: %{"call" => @other}} = ordered()
    row = %{host: "mac", agent: "app-fix", call: third}
    assert %{state: "owed", waits: [@id]} = HostCalls.get(c.db, row)
    refute Enum.any?(HostCalls.due(c.db, ["mac"]), &(&1.call == third))
    refute_received {:act, _, _, _}

    stop_supervised!(HostCaller)
    start_caller(c)
    # The restart cut the first one: `unknown` is its outcome.
    assert %{body: %{"call" => @id, "outcome" => %{"unknown" => "cut"}}} = ordered()
    acts("kb_now", {:ok, 3})
    assert %{body: %{"call" => ^third, "outcome" => %{"ok" => 3}}} = ordered()
    assert HostCalls.get(c.db, row).waits == []
    for pid <- [first, second], do: send(pid, {:done, {:ok, 1}})
  end

  @commit String.duplicate("a1", 20)

  defp land, do: put_in(fact("kb_land").body["commit"], @commit)

  defp looks(asked?, answer) do
    assert_receive {:commit, pid, @commit, ^asked?}, scaled(5_000)
    send(pid, {:fetched, answer})
  end

  test "a call about a commit waits until it is here, and its tool gets that commit", c do
    tell(c, land())
    # The first look could ask for no fetch, so the next one is told so.
    looks(false, {:waits, {:unknown, :timeout}, false})
    HostCaller.cue(caller_pid())
    looks(false, {:waits, :not_fetched, true})
    refute_received {:act, _, _, _}
    # A cue of another agent's fetch, a restart, and then its own.
    HostCaller.cue(caller_pid())
    looks(true, {:waits, :not_fetched, true})
    stop_supervised!(HostCaller)
    start_caller(c)
    looks(false, {:waits, :not_fetched, true})
    HostCaller.cue(caller_pid())
    looks(true, :here)
    assert_receive {:act, pid, "app-fix", %{"caller_commit" => @commit}}, scaled(5_000)
    send(pid, {:done, {:ok, 1}})
    assert outcome(ordered()) == %{"ok" => 1}
    refute_received {:git_was_read, _}
  end

  # Every look gets this answer, until the call's own is written.
  defp in_vain(answer) do
    receive do
      {:commit, pid, @commit, _asked?} ->
        send(pid, {:fetched, answer})
        in_vain(answer)

      {:order, order} ->
        order
    after
      scaled(5_000) -> flunk("no answer")
    end
  end

  # How long the caller waits for a commit in the test of that bound.
  @subject_within 200

  test "a commit that does not come, or that the branch has no more, is refused by name", c do
    tell(c, land())
    looks(false, {:rewritten, "b2"})
    lost = %{"refused" => ["commit_not_here", @commit, ["rewritten", "b2"]]}
    assert outcome(ordered()) == lost

    stop_supervised!(HostCaller)
    start_caller(c, commit_within: @subject_within)
    tell(c, put_in(land().body["call"], @other))
    # No cue comes: it looks once more as its time is over. On a slow host that is at once.
    waits = %{"refused" => ["commit_not_here", @commit, ["host", "mac"]]}
    assert outcome(in_vain({:waits, {:host, "mac"}, true})) == waits
    refute_received {:act, _, _, _}
  end

  # A person removes the host: the link's transaction ends its calls, and it takes nothing from then on.
  defp remove(c) do
    assert [%{topic: "host_calls:mac"}] = written(c.link, &HostCalls.removed(&1, "mac"))
    HostCaller.cue(caller_pid())
  end

  test "RemovedOwesNothing: a call that began keeps its row in the log, and nobody hears of it",
       c do
    link = c.link
    removed = :atomics.new(1, [])

    write = fn "mac", fun ->
      if :atomics.get(removed, 1) == 1,
        do: {:refused, :removed},
        else: {:ok, written(link, fun)}
    end

    stop_supervised!(HostCaller)
    start_caller(%{c | caller_opts: Keyword.put(c.caller_opts, :write, write)})

    tell(c, fact("kb_put"))
    tell(c, fact("kb_put", id: @other, after: [@id]))
    assert_receive {:act, pid, "app-fix", _}, scaled(5_000)
    :atomics.put(removed, 1, 1)

    {_, log} =
      CodingAgentFramework.TestLog.with_log(fn ->
        remove(c)
        send(pid, {:done, {:ok, 7}})
        idle()
      end)

    refute log =~ "a call from another host waits"
    assert {state(c), state(c, @other)} == {"told", "told"}
    # The one that waited for it was not made.
    refute_received {:act, _, _, _}
    refute_received {:mail, _, _, _, _}
    {_, mcp, _, _} = List.keyfind(Supervisor.which_children(sup()), MCP, 0)
    assert [%{tool: "kb_put", state: "answered"}] = MCP.calls(mcp)

    # A host that comes back tells the id again: no second call.
    assert [order] = tell(c, fact("kb_put"))
    assert outcome(order) == %{"unknown" => "removed"}
    idle()
    refute_received {:act, _, _, _}
  end

  test "RemovedOwesNothing: a call that waits for its commit is not made", c do
    tell(c, land())
    looks(false, {:waits, :not_fetched, true})
    remove(c)
    idle()
    assert state(c) == "told"
    refute_received {:act, _, _, _}
    refute_received {:order, _}
  end

  test "RemovedOwesNothing: an outcome that was owed as a message is not sent, nor after a restart",
       c do
    tell(c, fact("kb_put"))
    acts("kb_put", {:ok, 7})
    order = ordered()
    stop_supervised!(HostCaller)
    written(c.link, &HostCalls.settle(&1, "mac", order, "unknown"))
    assert state(c) == "mail"
    written(c.link, &HostCalls.removed(&1, "mac"))
    start_caller(c)
    idle()
    assert state(c) == "told"
    refute_received {:mail, _, _, _, _}
  end

  test "an answer too long for the link keeps its word, and says its size", c do
    tell(c, fact("kb_put"))
    acts("kb_put", {:ok, String.duplicate("a", 1_100_000)})
    assert outcome(ordered()) == %{"ok" => %{"too_large" => 1_100_009, "call" => @id}}
  end

  test "a call whose fact a person passed over is unknown, and a fact out of shape is refused",
       c do
    bad = fact("kb_put", body: %{"call" => @id})
    assert HostCalls.apply_fact(c.db, "mac", 2, bad) == {:refused, {:bad_fact, "call"}}
    # A number is the id of a call made here, and its message would take that one's key.
    number = fact("kb_put", id: "42")
    assert HostCalls.apply_fact(c.db, "mac", 2, number) == {:refused, {:bad_fact, "call"}}
    # No `after`, or one out of shape, is never read as an empty one.
    good = fact("kb_put")
    no_age = %{good | age: nil}
    no_after = %{good | body: Map.delete(good.body, "after")}
    ids = for ids <- [nil, @other, [7], ["x"]], do: put_in(good.body["after"], ids)
    commits = for name <- ["--all", 7], do: put_in(good.body["commit"], name)

    for bad <- [no_age, no_after] ++ ids ++ commits,
        do: assert(HostCalls.apply_fact(c.db, "mac", 2, bad) == {:refused, {:bad_fact, "call"}})

    assert HostCalls.passed(c.db, "mac", number) == {:ok, [], [], %{call: nil}}

    assert {:ok, [order], [], %{call: "answered"}} = HostCalls.passed(c.db, "mac", bad)
    assert outcome(order) == %{"unknown" => "passed"}
    assert HostCalls.passed(c.db, "mac", bad) == {:ok, [], [], %{call: "answered"}}
    settle(c, order, "refused")
    assert {_, ~s(Outcome of your unknown call ) <> _} = mailed()
  end

  test "a call is open until its outcome is told, or is owed as a message no more", c do
    open = fn agent, fence -> HostCalls.open(c.db, "mac", agent, fence) end

    set = fn state, early ->
      sql = "UPDATE host_calls SET state = ?1, early = ?2"
      Store.query(c.db, sql, [state, early])
    end

    sql =
      "INSERT INTO host_calls (host, agent, call, fence, tool, args, state, at) " <>
        "VALUES ('mac', 'app-fix', 'c1', 2, 'kb_put', '{}', 'owed', 1)"

    Store.query(c.db, sql, [])
    assert open.("app-fix", 2) == ["c1"]
    assert open.("app-fix", 3) == []
    assert open.("other", 2) == []

    for {state, early, ids} <- [
          {"answered", 0, ["c1"]},
          {"answered", 1, []},
          {"mail", 0, ["c1"]},
          {"told", 0, []}
        ] do
      set.(state, early)
      assert open.("app-fix", 2) == ids
    end
  end
end
