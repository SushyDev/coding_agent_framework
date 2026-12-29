defmodule CodingAgentFramework.MCPNodeCallsTest do
  # The calls of a node's agents (F-891, unit 8c), named after the invariants of `model/tla/HostCall.tla`
  # they hold. The test plays the link and the instance: it keeps the facts of a write, and gives the orders.
  # A process plays each request, and the test says what its connection does.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost, only: [await: 1, scaled: 1, state_of: 1, test_dir: 0]
  import CodingAgentFramework.TestLog

  alias CodingAgentFramework.MCP.{NodeCaller, NodeCalls}
  alias CodingAgentFramework.Store

  doctest CodingAgentFramework.MCP.NodeCalls

  setup do
    path = Path.join(test_dir(), "node.db")
    {:ok, db} = NodeCalls.open(path)
    me = self()
    state = %{db: db, orders: [], down: false, up: true, holds: false}
    link = start_supervised!({Agent, fn -> state end})

    write = fn fun ->
      link
      |> Agent.get(fn
        %{down: true} ->
          {:refused, :no_link}

        %{db: db, down: down} ->
          facts = Store.transaction(db, fn -> fun.(db) end)
          for fact <- facts, do: send(me, {:fact, fact})
          # It was written, and the word of that came too late.
          if down == :unknown, do: {:unknown, :timeout}, else: {:ok, facts}
      end)
      |> tap(fn _said ->
        # The caller has stored what it wrote, and is kept from its next step.
        if Agent.get(link, & &1.holds),
          do: receive(do: (:go_on -> :ok), after: (30_000 -> :ok))
      end)
    end

    orders = fn -> {:ok, Agent.get(link, & &1.orders)} end

    c = %{
      db: db,
      link: link,
      opts: [path: path, write: write, orders: orders, up?: fn -> Agent.get(link, & &1.up) end]
    }

    Map.put(c, :caller, start(c))
  end

  defp start(c, more \\ []), do: start_supervised!({NodeCaller, Keyword.merge(c.opts, more)})

  # A request of the agent. Its connection asks the test before each step.
  # `lives`: its process goes on after the call, as that of a connection that is kept alive.
  defp request(c, more \\ [], bound \\ 60_000, lives \\ false) do
    me = self()
    call = %{agent: "app-fix", fence: 2, tool: "message", args: %{"a" => 1}, commit: nil}
    call = Map.merge(call, Map.new([when_down: :store] ++ more))

    asks = fn what ->
      send(me, {what, self()})
      receive(do: ({^what, answer} -> answer), after: (30_000 -> {:unknown, :no_word}))
    end

    write = fn said ->
      send(me, {:said, self(), said})
      with :raise <- asks.(:write), do: raise("closed")
    end

    opts = [client: fn -> asks.(:client) end, write: write, bound: bound]
    make = fn -> NodeCaller.call(c.caller, call, opts) end

    spawn(fn ->
      if lives do
        send(me, {:ended, self(), catch_error(make.())})
        receive(do: (:end -> :ok), after: (30_000 -> :ok))
      else
        make.()
      end
    end)
  end

  defp client(pid, answer) do
    assert_receive {:client, ^pid}, scaled(5_000)
    send(pid, {:client, answer})
  end

  defp made(c, more \\ [], bound \\ 60_000) do
    pid = request(c, more, bound)
    client(pid, :waiting)
    {pid, fact("call").body}
  end

  defp said(pid) do
    assert_receive {:said, ^pid, said}, scaled(5_000)
    said
  end

  defp fact(kind) do
    assert_receive {:fact, %{kind: ^kind} = fact}, scaled(5_000)
    fact
  end

  defp order(n, id) do
    body = %{"call" => id, "outcome" => %{"ok" => n}}
    %{n: n, agent: "app-fix", kind: "answer", fence: 2, body: body}
  end

  # The orders that are there now, told as the link does.
  defp orders(c, orders) do
    Agent.update(c.link, &%{&1 | orders: orders})
    NodeCaller.look(c.caller)
  end

  defp link(c, up?) do
    Agent.update(c.link, &%{&1 | up: up?})
    NodeCaller.link(c.caller)
  end

  defp calls(c), do: Store.query(c.db, "SELECT id, state FROM node_calls ORDER BY rowid", [])

  test "a call is one fact, and its answer is written to the connection that waits", c do
    {pid, body} = made(c, commit: "c1")
    assert %{"tool" => "message", "args" => %{"a" => 1}, "after" => [], "commit" => "c1"} = body
    id = body["call"]
    assert calls(c) == [[id, "open"]]

    # Another agent's order, of another kind, is not its work.
    orders(c, [%{order(3, id) | kind: "start"}, order(4, id)])
    client(pid, :waiting)
    assert said(pid) == {:outcome, %{"ok" => 4}}
    # It is marked before it is written.
    assert Store.query(c.db, "SELECT n, state FROM node_answers", []) == [[4, "writing"]]
    refute_received {:fact, _}
    send(pid, {:write, {:ok, :conn}})
    assert %{about: 4, kind: "done", fence: 2, agent: "app-fix"} = fact("done")
    assert calls(c) == []

    # The order stays until the instance has its fact. It is not taken again, and its row goes with it.
    NodeCaller.look(c.caller)
    state_of(c.caller)
    refute_received {:fact, _}
    orders(c, [])
    state_of(c.caller)
    assert Store.query(c.db, "SELECT n FROM node_answers", []) == []
  end

  test "a client that is gone gets nothing made, or its outcome as a message", c do
    pid = request(c)
    client(pid, {:gone, :closed})
    assert said(pid) == {:refused, :caller_gone}
    assert calls(c) == []

    # It went while the call was made.
    {pid, %{"call" => id}} = made(c)
    orders(c, [order(1, id)])
    client(pid, {:gone, :reset})
    assert %{about: 1} = fact("refused")

    # The write failed: nobody knows whether it was read.
    {pid, %{"call" => id}} = made(c)
    orders(c, [order(2, id)])
    client(pid, :waiting)
    said(pid)
    send(pid, {:write, {:failed, :closed}})
    assert %{about: 2} = fact("unknown")

    # The request's process ended in the middle of its write, and before any answer.
    {pid, %{"call" => id}} = made(c)
    orders(c, [order(3, id)])
    client(pid, :waiting)
    said(pid)
    Process.exit(pid, :kill)
    assert %{about: 3} = fact("unknown")

    {pid, %{"call" => id}} = made(c)
    Process.exit(pid, :kill)
    orders(c, [order(4, id)])
    assert %{about: 4} = fact("refused")
    refute_received {:fact, _}
  end

  test "AllHeard: a request whose write raised is over, though its process lives on", c do
    pid = request(c, [], 60_000, true)
    client(pid, :waiting)
    %{body: %{"call" => id}} = fact("call")
    orders(c, [order(1, id)])
    client(pid, :waiting)
    said(pid)
    send(pid, {:write, :raise})
    assert_receive {:ended, ^pid, %RuntimeError{}}, scaled(5_000)
    assert %{about: 1} = fact("unknown")
    assert Process.alive?(pid)
    send(pid, :end)
  end

  test "a call whose write is not known is not made to wait for, and the next one names it", c do
    # What the start owes is written, so the next write owes nothing but this call.
    state_of(c.caller)
    Agent.update(c.link, &%{&1 | down: :unknown})
    pid = request(c)
    client(pid, :waiting)
    %{body: %{"call" => id}} = fact("call")
    assert said(pid) == {:unknown, {:call, id, :timeout}}
    Agent.update(c.link, &%{&1 | down: false})
    {_, %{"after" => [^id]}} = made(c)
  end

  # How long an agent waits in the test of that bound.
  @subject_bound 50

  test "LaterIsStored: past the bound the row is later first, and the answer then finds nobody",
       c do
    {pid, %{"call" => id}} = made(c, [], @subject_bound)
    assert said(pid) == {:later, id, nil}
    assert calls(c) == [[id, "later"]]

    # The next call comes after it. One whose answer waits for another agent holds up none.
    {_, %{"call" => run, "after" => [^id]}} = made(c, [tool: "run_delegate"], @subject_bound)
    assert_receive {:said, _, {:later, ^run, nil}}, scaled(5_000)
    {_, %{"after" => [^id]}} = made(c)
    {_, %{"after" => []}} = made(c, agent: "app-other")

    orders(c, [order(1, id)])
    assert %{about: 1} = fact("refused")
    {_, %{"after" => []}} = made(c)
  end

  test "AllHeard: after a restart no call waits, and an answer that was being written is unknown",
       c do
    {pid, %{"call" => id}} = made(c)
    {waits, %{"call" => open}} = made(c, [], @subject_bound)
    orders(c, [order(1, id)])
    client(pid, :waiting)
    said(pid)
    stop_supervised!(NodeCaller)
    # Its server is gone, or told it before that.
    assert said(waits) == {:later, open, nil}
    c = %{c | caller: start(c)}
    assert %{about: 1} = fact("unknown")
    assert calls(c) == [[open, "later"]]

    orders(c, [order(1, id), order(2, open)])
    assert %{about: 2} = fact("refused")
    refute_received {:fact, _}
  end

  # How long the link is down before its calls are told `later`, in the test of that time.
  @subject_down 50

  test "a link that is down for long tells who waits, and refuses a call of the moment", c do
    stop_supervised!(NodeCaller)
    c = %{c | caller: start(c, down_after: @subject_down)}
    {pid, %{"call" => id}} = made(c)
    link(c, false)
    assert {:later, ^id, since} = said(pid)
    assert is_integer(since)

    now = request(c, when_down: :refuse)
    client(now, :waiting)
    assert said(now) == {:refused, {:link_down, since}}
    refute_received {:fact, _}

    # Another is stored, and told so at once.
    {pid, %{"call" => next, "after" => [^id]}} = made(c)
    assert said(pid) == {:later, next, since}

    # The link came up, and this process was not told.
    Agent.update(c.link, &%{&1 | up: true})
    {pid, %{"call" => last}} = made(c, when_down: :refuse)
    orders(c, [order(1, last)])
    client(pid, :waiting)
    assert said(pid) == {:outcome, %{"ok" => 1}}
  end

  # Rule 8: a call with an id of the caller's own.
  describe "a call that is taken up" do
    @id "0c5ed4b1-7d0f-4b0e-9a53-3a1f0c0a7a11"

    defp own(more \\ []) do
      call = %{agent: "app-fix", fence: 2, tool: "land", args: %{"b" => 1}, commit: nil}
      Map.merge(call, Map.new([when_down: :store] ++ more))
    end

    defp takes(c, call, bound \\ 60_000),
      do: Task.async(fn -> NodeCaller.take(c.caller, "app-fix", @id, call, bound) end)

    defp take(c, call, bound \\ 60_000), do: c |> takes(call, bound) |> Task.await(scaled(5_000))

    defp taken_by(c, n) do
      await(fn ->
        now = map_size(state_of(c.caller).takers)
        if now == n, do: {:ok, n}, else: {:not_yet, now}
      end)
    end

    test "is made once, and each that asks has its outcome, which is stored first", c do
      first = takes(c, own())
      assert %{"call" => @id, "tool" => "land", "kept" => true} = fact("call").body

      # Its shell is gone. Two ask again: with the call, and with the id alone.
      Task.shutdown(first, :brutal_kill)
      again = [takes(c, own(commit: "c2")), takes(c, nil)]
      for task <- again, do: assert(Task.yield(task, 0) == nil)

      taken_by(c, 2)
      assert calls(c) == [[@id, "open"]]

      # An outcome that can't be stored is told to nobody.
      log =
        capture_log(fn ->
          Agent.update(c.link, &%{&1 | down: true})
          orders(c, [order(4, @id)])
          state_of(c.caller)
          for task <- again, do: assert(Task.yield(task, 0) == nil)
          Agent.update(c.link, &%{&1 | down: false})
          NodeCaller.look(c.caller)

          for task <- again,
              do: assert(Task.await(task, scaled(5_000)) == {:outcome, %{"ok" => 4}})
        end)

      assert log =~ "a node's calls wait"
      assert %{about: 4} = fact("done")

      # The order is gone. It is read again, and nothing crosses.
      orders(c, [])
      assert take(c, nil) == {:outcome, %{"ok" => 4}}
      assert take(c, own()) == {:outcome, %{"ok" => 4}}
      taken_by(c, 0)
      refute_received {:fact, _}
    end

    test "stays open over a restart, and its outcome is kept though nobody waits", c do
      assert take(c, own(), 1) == {:open, @id, nil}
      taken_by(c, 0)
      fact("call")
      stop_supervised!(NodeCaller)
      c = %{c | caller: start(c)}
      state_of(c.caller)
      assert calls(c) == [[@id, "open"]]
      # No later call waits for it.
      {_pid, %{"after" => []}} = made(c)

      orders(c, [order(1, @id)])
      assert %{about: 1} = fact("done")
      assert take(c, nil) == {:outcome, %{"ok" => 1}}
    end

    # Long enough for the caller to stop first.
    @subject_wait 500
    test "is open, and not refused, when the node's caller is gone at the bound", c do
      task = takes(c, own(), @subject_wait)
      fact("call")
      # The fact is told before the caller answers the taker, and the test below has that moment.
      taken_by(c, 1)
      stop_supervised!(NodeCaller)
      assert Task.await(task, scaled(5_000)) == {:open, @id, nil}
      # Asked now, nobody can say. It is stored, so this is no refusal.
      for call <- [nil, own()], do: assert(take(c, call) == {:unknown, :no_caller})
    end

    test "is unknown when the node's caller ends before it says that the call is stored", c do
      # What the start owes is written.
      state_of(c.caller)
      Agent.update(c.link, &%{&1 | holds: true})
      task = takes(c, own())
      fact("call")
      stop_supervised!(NodeCaller)
      assert Task.await(task, scaled(5_000)) == {:unknown, {:exit, :shutdown}}

      # It was stored all the same, so the next caller has it, and tells no second one.
      Agent.update(c.link, &%{&1 | holds: false})
      c = %{c | caller: start(c)}
      assert take(c, own(), 1) == {:open, @id, nil}
      refute_received {:fact, _}
    end

    test "is refused under an id that is not known, not its own, or no uuid", c do
      assert take(c, nil) == {:refused, {:unknown_call, @id}}
      assert take(c, own(), 1) == {:open, @id, nil}
      fact("call")
      assert take(c, own(args: %{"b" => 2})) == {:refused, {:other_call, @id}}
      assert take(c, own(tool: "merge")) == {:refused, {:other_call, @id}}
      other = {:refused, {:other_call, @id}}
      assert NodeCaller.take(c.caller, "app-two", @id, nil, 1) == other

      # That of a call of the agent's own turn is no such id, and one that is none would stop the link.
      {_pid, %{"call" => id}} = made(c)
      assert NodeCaller.take(c.caller, "app-fix", id, nil, 1) == {:refused, {:other_call, id}}

      for id <- ["", "x", String.upcase(@id), @id <> "\n"],
          do:
            assert(
              {:refused, {:bad_id, ^id}} = NodeCaller.take(c.caller, "app-fix", id, own(), 1)
            )

      refute_received {:fact, _}
    end

    test "is stored while the link is down, and one of the moment is not", c do
      stop_supervised!(NodeCaller)
      c = %{c | caller: start(c, down_after: 0)}
      link(c, false)
      await(fn -> if state_of(c.caller).late, do: {:ok, :late}, else: :not_yet end)

      assert {:refused, {:link_down, since}} = take(c, own(when_down: :refuse))
      refute_received {:fact, _}
      assert take(c, own(), 1) == {:open, @id, since}
      # It is there now, so it is joined.
      assert take(c, own(when_down: :refuse), 1) == {:open, @id, since}
      fact("call")
      refute_received {:fact, _}
    end

    test "is dropped some time after its outcome, and never before it has one", c do
      assert take(c, own(), 1) == {:open, @id, nil}
      Store.query(c.db, "UPDATE node_calls SET at = 0", [])
      orders(c, [])
      state_of(c.caller)
      assert calls(c) == [[@id, "open"]]

      day = 86_400_000
      orders(c, [order(1, @id)])
      fact("done")

      aged = fn days ->
        at = System.system_time(:millisecond) - days * day
        Store.query(c.db, "UPDATE node_calls SET over_at = ?1", [at])
        NodeCaller.look(c.caller)
        state_of(c.caller)
        calls(c)
      end

      assert aged.(6) == [[@id, "answered"]]
      assert aged.(8) == []
      assert take(c, nil) == {:refused, {:unknown_call, @id}}
    end
  end

  test "a call that can't be stored is refused, and a fact that can't be is told once it can",
       c do
    stop_supervised!(NodeCaller)
    c = %{c | caller: start(c, again_after: 10)}
    {pid, %{"call" => id}} = made(c)

    log =
      capture_log(fn ->
        orders(c, [order(1, id)])
        client(pid, :waiting)
        said(pid)
        Agent.update(c.link, &%{&1 | down: true})
        refused = request(c)
        client(refused, :waiting)
        assert said(refused) == {:refused, :no_link}
        ref = Process.monitor(pid)
        send(pid, {:write, {:ok, :conn}})
        # Its last word to the server is sent by then.
        assert_receive {:DOWN, ^ref, _, _, _}, scaled(5_000)
        state_of(c.caller)
        Agent.update(c.link, &%{&1 | down: false})
        assert %{about: 1} = fact("done")
      end)

    assert log =~ "a node's calls wait 10 ms"
    refute_received {:fact, _}
    assert calls(c) == []
  end
end
