defmodule CodingAgentFramework.Sessions.FactsTest do
  use ExUnit.Case, async: true

  alias CodingAgentFramework.Sessions.Facts
  alias CodingAgentFramework.Stream.Fold

  doctest Facts
  doctest CodingAgentFramework.Sessions.Due
  doctest CodingAgentFramework.Sessions.Heads

  @row %{
    name: "app-fix",
    status: "running",
    reason: nil,
    session_id: "s1",
    account: "work",
    model: "opus",
    started_at: 1,
    ended_at: nil,
    start_order: "3:1:2"
  }

  defp now(row, fold \\ nil, more \\ %{}),
    do: Map.merge(%{row: Map.merge(@row, row), fold: fold, start: :done, open?: false}, more)

  defp message(fold, uuid, at \\ 0) do
    fold
    |> Fold.mark({:message, uuid, "hi"}, "", at)
    |> Fold.event(%{"type" => "user", "isReplay" => true, "uuid" => uuid})
  end

  defp result(fold, text, uuids, uuid \\ "r0") do
    event = %{"type" => "result", "subtype" => "success", "is_error" => false, "uuid" => uuid}
    Fold.event(fold, Map.merge(event, %{"result" => text, "user_message_uuids" => uuids}))
  end

  # What is due, told, and due again: each is told once.
  defp due(told, now) do
    {facts, told} = Facts.due(told, now)
    assert Facts.due(told, now) == {[], told}
    # What was told is kept as JSON.
    {facts, JSON.decode!(JSON.encode!(told))}
  end

  defp kinds(facts), do: Enum.map(facts, & &1.kind)

  # HostNow.tla, rules 3 and 5.
  test "a turn that a hook brought a message into is told once the hook's end is known" do
    turns = fn fold, more ->
      {facts, _} = due(%{}, now(%{}, fold, more))
      for %{kind: "turn", body: b} <- facts, do: {b["messages"], b["report"]}
    end

    {:ok, fold} = Fold.new() |> message("u1") |> Fold.hook(["u2"], 1)
    fold = result(fold, "one", ["u1"])
    assert turns.(fold, %{hooked?: true}) == []
    assert turns.(fold, %{}) == [{["u1", "u2"], "one"}]
    assert turns.(Fold.unhook(fold, ["u2"]), %{}) == [{["u1"], "one"}]

    # A turn of the agent's own is the message's too, and stays when the message did not go in.
    own = %{Fold.new() | idle: false, session_id: "s1"}
    {:ok, fold} = Fold.hook(own, ["u2"], 1)
    fold = result(fold, "two", [])
    assert turns.(fold, %{}) == [{["u2"], "two"}]
    assert turns.(Fold.unhook(fold, ["u2"]), %{}) == [{[], "two"}]
  end

  test "the agent's row is told when it changed, under the fence of its run" do
    {[fact], told} = due(%{}, now(%{status: "starting"}))
    assert %{agent: "app-fix", kind: "agent", fence: 2, body: %{"status" => "starting"}} = fact
    refute Map.has_key?(fact, :about)

    {[fact], told} = due(told, now(%{reason: {:late, 5}}))
    assert %{"status" => "running", "reason" => ~s(["late",5]), "run" => "3:1:2"} = fact.body
    assert {[], _} = due(told, now(%{reason: {:late, 5}}))
  end

  test "a row that no order made has nothing to tell" do
    assert Facts.due(%{}, now(%{start_order: nil})) == {[], %{}}
    assert Facts.due(%{}, %{row: nil, fold: nil, start: nil, open?: false}) == {[], %{}}
  end

  describe "a turn" do
    test "is told once with its report, each one that a read found, in their order" do
      fold = Fold.new() |> message("u2", 1) |> result("one", ["u2"])
      {facts, told} = due(%{}, now(%{}, fold))
      assert kinds(facts) == ["agent", "turn"]

      assert %{"turn" => 1, "report" => "one", "messages" => ["u2"], "id" => "u2"} =
               List.last(facts).body

      # Two turns ended between two looks, and then one that no message began.
      fold = fold |> message("u1", 2) |> result("two", ["u1"]) |> message("u0", 3)
      fold = fold |> result("three", ["u0"]) |> result("four", [], "r4")
      {facts, told} = due(told, now(%{}, fold))

      assert for(%{body: b} <- facts, do: {b["turn"], b["report"], b["id"]}) ==
               [{2, "two", "u1"}, {3, "three", "u0"}, {4, "four", "r4"}]

      # A resume keeps the session: nothing is told anew. Another session counts from 1.
      fold = Fold.again(fold)
      assert {[], told} = due(told, now(%{}, fold))
      other = Fold.new() |> message("v1") |> result("new", ["v1"])
      {facts, _} = due(told, now(%{session_id: "s2"}, other))
      assert [_, %{kind: "turn", body: %{"turn" => 1, "report" => "new"}}] = facts
    end

    test "that answered two messages is one turn" do
      fold = Fold.new() |> message("u1") |> message("u2") |> result("both", ["u1", "u2"])
      {facts, _} = due(%{}, now(%{}, fold))

      assert [%{"turn" => 1, "messages" => ["u1", "u2"]}] =
               for(%{kind: "turn"} = f <- facts, do: f.body)
    end

    test "with a long report has its first part, whole characters only, and the size" do
      # A control character takes 6 bytes in JSON, the most there is.
      for {text, first} <- [
            {String.duplicate("\x01", 2_000_000), 131_072},
            # The cut falls in the middle of a character of 3 bytes.
            {String.duplicate("€", 100_000), 131_070}
          ] do
        fold = Fold.new() |> message("u1") |> result(text, ["u1"])
        {facts, _} = due(%{}, now(%{}, fold))
        body = List.last(facts).body
        assert %{"cut" => true} = body
        assert body["size"] == byte_size(text)
        assert byte_size(body["report"]) == first
        assert String.valid?(body["report"])
        # Longest line of the link (`Link.Wire.longest/0`), with room for the row's other fields.
        assert byte_size(JSON.encode!(body)) < 1_000_000
      end
    end
  end

  # HostChain.tla, rules 1 and 2.
  describe "the turn of a start's first message" do
    defp task(fold, id, kind),
      do: Fold.event(fold, %{"type" => "system", "subtype" => kind, "task_id" => id})

    # The brief's turn ended with a command open.
    defp runs do
      Fold.new() |> message("b") |> task("t1", "task_started") |> result("It runs.", ["b"])
    end

    defp turns(facts), do: for(%{kind: "turn", body: body} <- facts, do: body)

    test "waits for the commands that it left, and has the chain's last reply" do
      chained = %{"chains" => ["b"]}
      {facts, told} = due(chained, now(%{}, runs()))
      assert turns(facts) == []
      assert Facts.held(told, now(%{}, runs())) == ["b"]

      # Its end starts a turn of the agent's own, told as it ends, and then the brief's.
      fold = runs() |> task("t1", "task_notification") |> result("All pass.", [], "r1")
      {facts, told} = due(told, now(%{}, fold))
      assert [brief, own] = Enum.sort_by(turns(facts), & &1["id"])
      assert %{"report" => "All pass.", "messages" => ["b"]} = brief
      assert %{"report" => "All pass.", "messages" => []} = own
      refute is_map_key(brief, "open") or is_map_key(brief, "stopped")
      assert told["chains"] == []
      assert Facts.held(told, now(%{}, fold)) == []

      # Any other message's turn is told at once.
      assert [%{"report" => "It runs."}] = turns(elem(due(%{}, now(%{}, runs())), 0))
    end

    test "has the reply of another message's turn that closed it" do
      fold = message(runs(), "p") |> task("t1", "task_notification") |> result("Hello.", ["p"])
      {facts, _} = due(%{"chains" => ["b"]}, now(%{}, fold))
      by_id = Map.new(turns(facts), &{&1["id"], &1})
      assert %{"b" => %{"report" => "It runs.", "outside" => "Hello."}} = by_id
      refute is_map_key(by_id["p"], "outside")

      # Two long texts fit in one row of the link.
      long = String.duplicate("\x01", 200_000)
      fold = Fold.new() |> message("b") |> task("t1", "task_started") |> result(long, ["b"])
      fold = message(fold, "p") |> task("t1", "task_notification") |> result(long, ["p"])
      {facts, _} = due(%{"chains" => ["b"]}, now(%{}, fold))
      body = Enum.find(turns(facts), &(&1["id"] == "b"))
      assert %{"cut" => true, "size" => 400_000} = body
      assert byte_size(JSON.encode!(body)) < 1_000_000
    end

    test "names what is open when the process is gone, before `gone`, or the bound is over" do
      chained = %{"chains" => ["b"]}
      {facts, told} = due(chained, now(%{}, runs(), %{late: ["b"]}))
      assert [%{"report" => "It runs.", "open" => ["t1"]}] = turns(facts)
      # The chain closes after that: it is not told twice.
      fold = runs() |> task("t1", "task_notification") |> result("", [], "r1")
      assert {facts, _} = due(told, now(%{}, fold))
      assert for(b <- turns(facts), do: b["messages"]) == [[]]

      over = Fold.exit_seen(runs(), fn _ -> false end)
      {facts, _} = due(chained, now(%{status: "stopped"}, over))
      assert kinds(facts) == ["agent", "turn", "gone"]
      assert [%{"report" => "It runs.", "open" => ["t1"]}] = turns(facts)
    end

    test "that ended at a usage limit or with no login is told at once, and says so" do
      for {more, why} <- [
            {%{"api_error" => "usage_limit_reached"}, "limit"},
            {%{"error" => "authentication_failed"}, "logged_out"}
          ] do
        event = %{"type" => "result", "subtype" => "success", "uuid" => "r0", "result" => "Stop."}
        event = Map.merge(event, Map.put(more, "user_message_uuids", ["b"]))
        fold = Fold.new() |> message("b") |> Fold.event(event)
        fold = update_in(fold.messages["b"].result, &Map.merge(&1, raw(more)))
        {facts, _} = due(%{"chains" => ["b"]}, now(%{}, fold))
        assert [%{"stopped" => ^why, "report" => "Stop."}] = turns(facts)
      end
    end

    # HostChain.tla, rule 9.
    test "that waits is told as stopped once a later turn ends at a limit or with no login" do
      limit = &Fold.event(&1, Map.put(ended(&2), "api_error", "usage_limit_reached"))

      lost = fn fold, uuids ->
        line = %{"type" => "assistant", "error" => "authentication_failed"}

        fold
        |> Fold.event(Map.put(line, "message", %{"content" => []}))
        |> Fold.event(ended(uuids))
      end

      one = task(runs(), "t1", "task_notification")
      two = runs() |> task("t2", "task_started") |> task("t1", "task_notification")

      # With a command left or none, in a turn of the agent's own or of another message.
      for {stop, why} <- [{limit, "limit"}, {lost, "logged_out"}],
          fold <- [one, two],
          uuids <- [[], ["p"]] do
        fold = if uuids == [], do: fold, else: message(fold, "p")
        fold = stop.(fold, uuids)
        chained = %{"chains" => ["b"]}
        assert Facts.held(chained, now(%{}, fold)) == []
        {facts, told} = due(chained, now(%{}, fold))
        brief = Enum.find(turns(facts), &(&1["id"] == "b"))
        assert %{"stopped" => ^why, "report" => "It runs."} = brief
        refute is_map_key(brief, "open")
        assert told["chains"] == []
      end

      # A limit that is past stops nothing.
      past = Fold.new() |> message("a") |> limit.(["a"]) |> message("b")
      past = past |> task("t1", "task_started") |> result("It runs.", ["b"])
      assert Facts.held(%{"chains" => ["b"]}, now(%{}, past)) == ["b"]
    end

    defp ended(uuids) do
      event = %{"type" => "result", "subtype" => "success", "uuid" => "r9", "result" => "Stop."}
      Map.put(event, "user_message_uuids", uuids)
    end

    # The login's error is read from the turn's last assistant line, which this log does not have.
    defp raw(%{"error" => error}), do: %{error: error}
    defp raw(_more), do: %{}
  end

  # PassedOver.tla, `TellsLate`.
  test "a message that turns up after its outcome is told late, once, before its turn" do
    lost =
      Fold.mark(Fold.new(), {:message, "u1", "x"}, "", 0) |> Fold.exit_seen(fn _ -> false end)

    passed = lost |> Fold.again() |> Fold.pass_over("u1")
    {facts, told} = due(%{"unsure" => ["u0", "u1"]}, now(%{}, passed))
    assert kinds(facts) == ["agent"]

    {[late, turn], told} = due(told, now(%{}, result(passed, "done", ["u1"])))
    assert %{kind: "late", fence: 2, body: %{"message" => "u1"}} = late
    refute is_map_key(late, :about)
    assert turn.body["messages"] == ["u1"]
    assert told["unsure"] == ["u0"]
  end

  describe "gone" do
    test "comes after the report of the last turn, once for a run" do
      lived = Fold.new() |> message("u1") |> result("done", ["u1"]) |> message("u2")
      stopped = %{status: "stopped", reason: "exit 1"}

      # The log is not read to its end yet.
      {facts, told} = due(%{}, now(stopped, lived))
      assert kinds(facts) == ["agent", "turn"]

      over = lived |> Fold.mark({:message, "u3", "x"}, "", 0) |> Fold.exit_seen(fn _ -> false end)
      {[gone], told} = due(told, now(stopped, over))
      assert gone.kind == "gone"

      # It says nothing of u3, which reads undelivered: the outcome of u3's order says what it is.
      assert gone.body == %{"run" => "3:1:2", "reason" => "exit 1", "exited" => ["u2"]}

      # The next run of the name is told, and has a gone of its own.
      {facts, _} = due(told, now(Map.put(stopped, :start_order, "3:9:2"), over))
      assert [%{kind: "agent"} = agent, %{kind: "gone"} = gone] = facts
      assert {agent.body["run"], gone.body["run"]} == {"3:9:2", "3:9:2"}

      # Found together, the report still comes first.
      {facts, _} = due(%{}, now(stopped, over))
      assert kinds(facts) == ["agent", "turn", "gone"]
    end

    test "waits for each order that was begun, and for the outcome of the start" do
      over = Fold.new() |> message("u1") |> Fold.exit_seen(fn _ -> false end)

      for more <- [%{open?: true}, %{start: nil}] do
        {facts, _} = due(%{}, now(%{status: "stopped"}, over, more))
        assert kinds(facts) == ["agent"]
      end
    end

    test "is not told of a refused start, and is of one whose outcome is unknown" do
      refused = %{status: "refused", reason: "no login"}
      {facts, _} = due(%{}, now(refused, nil, %{start: :refused}))
      assert kinds(facts) == ["agent"]
      {facts, _} = due(%{}, now(refused, nil, %{start: :unknown}))
      assert kinds(facts) == ["agent", "gone"]
    end

    test "is not told while the process may live" do
      for status <- ~w(starting running stopping unknown orphan) do
        {facts, _} = due(%{}, now(%{status: status}))
        assert kinds(facts) == ["agent"]
      end
    end
  end

  test "an outcome names its order, with a reason that is text" do
    order = %{n: 7, agent: "app-fix", fence: 2}
    assert %{about: 7, kind: "done", body: %{"reason" => nil}} = Facts.outcome(order, :done, nil)

    assert Facts.outcome(order, :unknown, {:no_exit, 5}).body == %{"reason" => ~s(["no_exit",5])}
    long = Facts.outcome(order, :refused, String.duplicate("x", 9_000)).body["reason"]
    assert byte_size(long) == 4_096
  end

  test "the outcome of an interrupt says what it stopped, and what is open, with short names" do
    order = %{n: 7, agent: "app-fix", fence: 2, kind: "interrupt"}
    named = %{names: ["Read all", String.duplicate("é", 150)], count: 25}
    short = ["Read all", String.duplicate("é", 100)]

    for what <- [:turn, :own_turn, :subagents] do
      body = Facts.outcome(order, :done, Map.put(named, :interrupted, what)).body
      told = %{"interrupted" => "#{what}", "subagents" => short, "count" => 25}
      assert body == Map.put(told, "reason", nil)
    end

    assert Facts.outcome(order, :refused, {:commands_open, named}).body ==
             %{"reason" => "commands_open", "open" => short, "count" => 25}
  end
end
