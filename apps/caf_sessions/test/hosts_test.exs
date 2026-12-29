defmodule CodingAgentFramework.SessionsHostsTest do
  # What an instance keeps of an agent on another host. Each rule is one of `HostAgents.tla` or
  # `PassedOver.tla`; the last tests run on a real link.
  use ExUnit.Case, async: true

  import CodingAgentFramework.LinkPair, except: [start: 0, start: 1, row: 1, row: 2]
  import CodingAgentFramework.TestLog, only: [capture_log: 1]

  alias CodingAgentFramework.{Link, LinkPair, Store, TestHost}
  alias CodingAgentFramework.Sessions.Hosts

  doctest Hosts

  setup do
    path = Path.join(TestHost.test_dir(), "hosts.db")
    {:ok, db} = Hosts.open(path)
    %{db: db, path: path}
  end

  defp order(kind, n, more \\ []) do
    body =
      case kind do
        "start" -> %{"first" => %{"uuid" => "m#{n}", "text" => "hi"}}
        kind when kind in ["message", "now"] -> %{"uuid" => "m#{n}", "text" => "hi"}
        "end" -> %{"how" => "now"}
        "interrupt" -> %{"turn" => "m1", "connection" => "c"}
      end

    Map.merge(%{n: n, agent: "a", kind: kind, fence: 1, body: body}, Map.new(more))
  end

  # An order as the link stores it, and answers it with its outcome.
  defp ordered(db, order) do
    [^order] = Hosts.orders(db, "mac", [order])
    order
  end

  defp apply_fact(db, kind, body, more) do
    fact = %{n: 1, agent: "a", kind: kind, fence: 1, body: body, order: nil}
    Hosts.apply_fact(db, "ws", "mac", Map.merge(fact, Map.new(more)))
  end

  defp told(db, kind, body, more \\ []) do
    assert {:ok, [], [%{topic: "host_agents:mac", ids: ["a"]}]} = apply_fact(db, kind, body, more)
    agent(db)
  end

  defp settled(db, order, outcome, reason \\ nil),
    do: told(db, outcome, %{"reason" => reason}, order: order, fence: order.fence)

  defp state(db, status, run, more \\ []),
    do: told(db, "agent", %{"status" => status, "run" => run}, more)

  defp turn(db, n, more \\ []) do
    {messages, more} = Keyword.pop(more, :body, ["m1"])
    body = %{"turn" => n, "id" => "t#{n}", "messages" => messages, "report" => "r#{n}"}
    told(db, "turn", Map.merge(body, %{"is_error" => false, "offset" => 7}), more)
  end

  defp gone(db, more \\ []) do
    {exited, more} = Keyword.pop(more, :body, ["m9"])
    told(db, "gone", %{"exited" => exited}, more)
  end

  defp agent(db), do: Hosts.agent(db, "mac", "a")
  defp word(db, message), do: for(w <- Hosts.words(db, message), do: {w.host, w.word})

  test "a turn is open from the message that went in until a turn names it, or its run is over",
       %{db: db} do
    open? = fn -> Hosts.turn_open?(db, "mac", "a") end
    start = ordered(db, order("start", 1))
    refute open?.()
    settled(db, start, "done")
    assert open?.()
    refute Hosts.turn_open?(db, "mac", "b")
    refute Hosts.turn_open?(db, "box", "a")
    turn(db, 1)
    refute open?.()

    settled(db, ordered(db, order("message", 2)), "done")
    assert open?.()
    gone(db, body: ["m2"])
    refute open?.()
  end

  test "the open turn has the name of the newest message that began one, not of one that went in with it",
       %{db: db} do
    open = fn -> Hosts.open_turn(db, "mac", "a") end
    start = ordered(db, order("start", 1))
    assert open.() == nil
    settled(db, start, "done")
    assert open.() == "m1"
    assert Hosts.open_turn(db, "box", "a") == nil

    message = order("message", 2)
    Hosts.orders(db, "mac", [Map.merge(message, %{hand: 1, rides: [{"r1", 1}]})])
    assert open.() == "m1"
    settled(db, message, "done")
    assert open.() == "m2"
    turn(db, 1, body: ["m1", "m2", "r1"])
    assert open.() == nil
  end

  test "the outcome of an interrupt changes no row, and a line of the log has it, also after a give-up",
       %{db: db} do
    ordered(db, order("start", 1))
    order = ordered(db, order("interrupt", 2))
    before = agent(db)
    body = %{"interrupted" => "turn", "reason" => nil}
    more = [order: order, fence: 1]

    log = capture_log(fn -> assert told(db, "done", body, more) == before end)
    assert log =~ "the interrupt of a on mac, order 2: turn"
    refute log =~ "give-up"

    Hosts.fence(db, "mac", "a", 2)
    refused = %{"reason" => "ended"}
    log = capture_log(fn -> told(db, "refused", refused, more) end)
    assert log =~ "order 2: refused, ended, after its give-up"
  end

  describe "the state" do
    test "comes from the agent's facts, and no order or outcome changes it", %{db: db} do
      first = ordered(db, order("start", 1))
      assert %{status: nil, start_outcome: nil, fence: 1} = agent(db)
      assert %{status: nil, start_outcome: "done"} = settled(db, first, "done")
      assert %{status: "running", run: "s:1:1", run_n: 1} = state(db, "running", "s:1:1")

      second = ordered(db, order("start", 2))
      assert %{status: "running"} = agent(db)

      assert %{status: "running", start_outcome: "refused", start_reason: "lives", began_n: 1} =
               settled(db, second, "refused", "lives")
    end

    test "is not of a fact under an older fence", %{db: db} do
      ordered(db, order("start", 1))
      state(db, "running", "s:1:1")
      assert Hosts.fence(db, "mac", "a", 2) == :ok
      assert %{status: nil, run: nil, fence: 2} = agent(db)

      assert %{status: nil} = state(db, "stopped", "s:1:1")
      assert %{gone: false} = gone(db)
      assert Hosts.fence(db, "mac", "a", 1) == {:refused, {:old_fence, 2}}
    end

    test "is gone until another run is told", %{db: db} do
      ordered(db, order("start", 1))
      state(db, "stopped", "s:1:1")
      assert %{gone: true, exited: ["m9"]} = gone(db)
      assert %{gone: true} = state(db, "ended", "s:1:1")
      assert %{gone: false, exited: []} = state(db, "running", "s:2:1")
    end

    test "of a node that names no run is of a run that may live", %{db: db} do
      ordered(db, order("start", 1))
      state(db, "stopped", nil)
      gone(db)
      assert %{gone: false, run: nil, run_n: 0} = state(db, "stopped", nil)
    end
  end

  describe "a turn" do
    test "is kept before its start has an outcome, and once when it is told again", %{db: db} do
      ordered(db, order("start", 1))
      turn(db, 1)
      turn(db, 1)
      turn(db, 2)

      assert [
               %{turn: 1, report: "r1", messages: ["m1"], mine: true, is_error: false} = first,
               two
             ] =
               Hosts.turns(db, "mac", "a", 0, 10)

      assert [^first] = Hosts.turns(db, "mac", "a", 0, 1)
      assert [^two] = Hosts.turns(db, "mac", "a", first.id, 10)
      assert Hosts.turns(db, "other", "a", 0, 10) == []
    end

    test "keeps what was open, why it stopped, and the reply from outside", %{db: db} do
      ordered(db, order("start", 1))
      body = %{"id" => "b", "turn" => 1, "messages" => ["b"], "report" => "It runs."}
      told(db, "turn", Map.put(body, "open", ["mix test"]))

      told(
        db,
        "turn",
        Map.merge(body, %{"id" => "c", "stopped" => "limit", "outside" => "Hello."})
      )

      assert [
               %{open: ["mix test"], stopped: nil, outside: nil},
               %{open: [], stopped: "limit", outside: "Hello."}
             ] = Hosts.turns(db, "mac", "a", 0, 10)
    end

    test "of an older fence is kept, and is not the agent's", %{db: db} do
      ordered(db, order("start", 1))
      turn(db, 1)
      Hosts.fence(db, "mac", "a", 2)
      turn(db, 2)
      assert for(t <- Hosts.turns(db, "mac", "a", 0, 10), do: t.mine) == [true, false]
    end
  end

  describe "a message" do
    test "has the link's last word, and none while an order is open", %{db: db} do
      start = ordered(db, order("start", 1))
      message = ordered(db, order("message", 2))
      assert {word(db, "m1"), word(db, "m2")} == {[{"mac", nil}], [{"mac", nil}]}

      settled(db, start, "done")
      settled(db, message, "refused", "no_process")
      assert {word(db, "m1"), word(db, "m2")} == {[{"mac", "done"}], [{"mac", "refused"}]}

      ordered(db, message)
      assert word(db, "m2") == [{"mac", nil}]
      settled(db, message, "unknown")
      told(db, "late", %{"message" => "m2"})
      assert word(db, "m2") == [{"mac", "late"}]
    end

    test "keeps a word for each host", %{db: db} do
      message = order("message", 2)
      for host <- ["mac", "pc"], do: Hosts.orders(db, host, [order("start", 1), message])
      settled(db, message, "refused")
      assert Enum.sort(word(db, "m2")) == [{"mac", "refused"}, {"pc", nil}]
    end

    test "that went in is ordered to no host again", %{db: db} do
      for host <- ["mac", "pc"], do: Hosts.orders(db, host, [order("start", 1)])
      late = ordered(db, order("message", 2))
      settled(db, late, "unknown")
      told(db, "late", %{"message" => "m2"})
      settled(db, ordered(db, order("message", 3)), "done")

      # The mail read the word before the fact came.
      for host <- ["mac", "pc"], n <- [2, 3], kind <- ["message", "start"] do
        order = order(kind, 4, body: again(kind, "m#{n}"))
        went_in = {:refused, {:went_in, "m#{n}", "mac"}}
        assert {host, kind, catch_throw(Hosts.orders(db, host, [order]))} == {host, kind, went_in}
      end

      assert {word(db, "m2"), word(db, "m3")} == {[{"mac", "late"}], [{"mac", "done"}]}
    end

    defp again("start", uuid), do: %{"first" => %{"uuid" => uuid, "text" => "hi"}}
    defp again("message", uuid), do: %{"uuid" => uuid, "text" => "hi"}

    test "that is late stays so when a later order has another outcome than done", %{db: db} do
      ordered(db, order("start", 1))
      settled(db, ordered(db, order("message", 2)), "unknown")
      # A person sent it again, and then the first one turned up.
      again = ordered(db, order("message", 3, body: again("message", "m2")))
      told(db, "late", %{"message" => "m2"})
      Hosts.lost(db, "mac", [again])
      assert word(db, "m2") == [{"mac", "late"}]
      settled(db, again, "refused")
      assert word(db, "m2") == [{"mac", "late"}]
      settled(db, again, "done")
      assert word(db, "m2") == [{"mac", "done"}]
    end

    test "that is a now order has a word that says which way it went in", %{db: db} do
      ordered(db, order("start", 1))
      way = fn m -> for(w <- Hosts.words(db, m), do: {w.word, w.way}) end

      for {n, way} <- [{2, "tool_call"}, {3, "line"}] do
        order = ordered(db, order("now", n))
        told(db, "done", %{"reason" => nil, "way" => way}, order: order)
      end

      settled(db, ordered(db, order("now", 4)), "unknown", "tool_call")
      settled(db, ordered(db, order("message", 5)), "done")

      assert Enum.map(~w(m2 m3 m4 m5), way) ==
               [[{"done", "tool_call"}], [{"done", "line"}], [{"unknown", nil}], [{"done", nil}]]

      Hosts.fence(db, "mac", "a", 2)

      assert catch_throw(Hosts.orders(db, "mac", [order("now", 6)])) ==
               {:refused, {:old_fence, 2}}
    end

    test "under an older fence is refused, and an end under it goes out", %{db: db} do
      ordered(db, order("start", 1))
      Hosts.fence(db, "mac", "a", 2)
      old = {:refused, {:old_fence, 2}}
      assert catch_throw(Hosts.orders(db, "mac", [order("message", 2)])) == old
      assert catch_throw(Hosts.orders(db, "mac", [order("start", 2)])) == old
      assert catch_throw(Hosts.orders(db, "mac", [order("interrupt", 2)])) == old
      assert word(db, "m2") == []
      ordered(db, order("end", 2))
    end
  end

  describe "a message with a hand" do
    test "is ordered once for it, and the order keeps no hand and no rides", %{db: db} do
      ordered(db, order("start", 1))
      order = order("message", 2)
      asked = Map.merge(order, %{hand: 2, rides: [{"r1", 1}]})
      assert Hosts.orders(db, "mac", [asked]) == [order]
      settled(db, order, "refused")

      for hand <- [1, 2] do
        assert catch_throw(Hosts.orders(db, "mac", [%{asked | hand: hand}])) ==
                 {:refused, {:hand_taken, "m2", hand}}
      end

      assert [%{hand: 2, carrier: nil, word: "refused"}] = Hosts.words(db, "m2")
      assert [%{hand: 1, carrier: "m2", word: "refused"}] = Hosts.words(db, "r1")
      assert Hosts.orders(db, "mac", [%{asked | hand: 3}]) == [order]
      assert [%{hand: 3, word: nil}] = Hosts.words(db, "m2")
    end

    test "gets a number that only grows, with each order and each word", %{db: db} do
      assert {Hosts.last_word(db), Hosts.words_after(db, 0, 9)} == {0, []}
      ordered(db, order("start", 1))
      order = order("message", 2)
      asked = Map.merge(order, %{hand: 1, rides: [{"r1", 1}]})
      Hosts.orders(db, "mac", [asked])
      assert news(db, 0) == [{1, "m1"}, {2, "m2"}, {3, "r1"}]
      settled(db, order, "refused")
      assert news(db, 3) == [{4, "m2"}, {5, "r1"}]

      # The order replaces the row with the highest number, which is not used again.
      Hosts.orders(db, "mac", [%{order("message", 3) | body: %{"uuid" => "r1", "text" => "hi"}}])
      assert news(db, 5) == [{6, "r1"}]
      told(db, "late", %{"message" => "r1"})
      assert news(db, 6) == [{7, "r1"}]

      # A word that `late` stands against changes nothing.
      settled(db, %{order("message", 3) | body: %{"uuid" => "r1"}}, "unknown")
      assert {word(db, "r1"), Hosts.last_word(db)} == {[{"mac", "late"}], 7}
      assert [%{n: 1, message: "m1"}] = Hosts.words_after(db, 0, 1)
    end

    defp news(db, n), do: for(w <- Hosts.words_after(db, n, 9), do: {w.n, w.message})

    test "in a store from before the numbers gets one with its next word" do
      path = Path.join(TestHost.test_dir(), "old.db")

      {:ok, old} =
        Store.open(path, """
        CREATE TABLE host_messages (message TEXT NOT NULL, host TEXT NOT NULL,
          agent TEXT NOT NULL, word TEXT, reason TEXT, at INTEGER NOT NULL, hand INTEGER,
          carrier TEXT, run_over TEXT, way TEXT, PRIMARY KEY (message, host));
        """)

      for m <- ~w(m1 m2) do
        row = [message: m, host: "mac", agent: "a", word: "unknown", at: 1, hand: 1]
        Store.insert(old, "host_messages", row)
      end

      {:ok, db} = Hosts.open(path)
      assert {Hosts.last_word(db), news(db, 0)} == {0, []}
      ordered(db, order("start", 9))
      told(db, "late", %{"message" => "m2"})
      assert news(db, 1) == [{2, "m2"}]
      assert word(db, "m1") == [{"mac", "unknown"}]
    end

    test "gives its word to the messages in its text, until it goes without them", %{db: db} do
      ordered(db, order("start", 1))
      order = order("message", 2)
      asked = Map.merge(order, %{hand: 1, rides: [{"r1", 1}, {"r2", 1}]})
      Hosts.orders(db, "mac", [asked])
      settled(db, order, "unknown", "deadline")
      for m <- ~w(m2 r1 r2), do: assert(word(db, m) == [{"mac", "unknown"}])

      settled(db, order, "refused")
      Hosts.orders(db, "mac", [%{asked | hand: 2, rides: [{"r2", 2}]}])
      told(db, "late", %{"message" => "m2"})
      for m <- ~w(m2 r2), do: assert(word(db, m) == [{"mac", "late"}])
      assert word(db, "r1") == [{"mac", "refused"}]

      # What went in goes in no other text.
      asked = Map.merge(order("message", 3), %{hand: 1, rides: [{"r1", 2}, {"r2", 3}]})
      went_in = {:refused, {:went_in, "r2", "mac"}}
      assert catch_throw(Hosts.orders(db, "mac", [asked])) == went_in
      assert word(db, "m3") == []
    end
  end

  # `HostReply.tla`.
  describe "a turn that names a message" do
    test "says that it went in, and what its text carried, when no word does", %{db: db} do
      ordered(db, order("start", 1))
      order = order("message", 2)
      Hosts.orders(db, "mac", [Map.merge(order, %{hand: 1, rides: [{"r1", 1}]})])
      settled(db, order, "unknown")
      settled(db, ordered(db, order("message", 3)), "done")
      turn(db, 1, body: ["m2", "m3", "never sent"])

      assert for(m <- ["m2", "r1", "m3", "never sent"], do: word(db, m)) ==
               [[{"mac", "late"}], [{"mac", "late"}], [{"mac", "done"}], []]
    end

    test "is read with those of every host, in the order they came", %{db: db} do
      for host <- ["mac", "pc"], do: Hosts.orders(db, host, [order("start", 1)])
      turn(db, 1)
      body = %{"turn" => 1, "id" => "t1", "messages" => [], "is_error" => false, "offset" => 7}
      fact = %{n: 1, agent: "a", kind: "turn", fence: 1, body: body, order: nil}
      {:ok, [], _} = Hosts.apply_fact(db, "ws", "pc", fact)
      turn(db, 2)

      assert [%{host: "mac", messages: ["m1"]} = first, %{host: "pc"}] =
               Hosts.turns_after(db, 0, 2)

      assert for(t <- Hosts.turns_after(db, first.id, 9), do: {t.host, t.turn}) ==
               [{"pc", 1}, {"mac", 2}]
    end
  end

  describe "no answer is waited for any more" do
    # m1 went in with the start, m2 with r1 in its text, and m3 did not go in.
    setup %{db: db} do
      settled(db, ordered(db, order("start", 1)), "done")
      state(db, "running", "s:1:1")
      order = order("message", 2)
      Hosts.orders(db, "mac", [Map.merge(order, %{hand: 1, rides: [{"r1", 1}]})])
      settled(db, order, "done")
      settled(db, ordered(db, order("message", 3)), "unknown")
      :ok
    end

    defp over(db),
      do: for(m <- ~w(m1 m2 r1 m3), do: Enum.find_value(Hosts.words(db, m), & &1.run_over))

    test "once their run is gone, and certainly so for those it left in a turn", %{db: db} do
      assert over(db) == [nil, nil, nil, nil]
      gone(db, body: ["m2"])
      assert over(db) == ["gone", "exited", "exited", nil]

      # The next run's message is not of the one that is gone, and the first reason stays.
      settled(db, ordered(db, order("start", 4)), "done")
      state(db, "running", "s:2:4")
      Hosts.fence(db, "mac", "a", 2)
      assert over(db) == ["gone", "exited", "exited", nil]
      assert [%{run_over: "given_up"}] = Hosts.words(db, "m4")
    end

    test "once their run was given up, though its host tells of its end later", %{db: db} do
      Hosts.fence(db, "mac", "a", 2)
      assert over(db) == ["given_up", "given_up", "given_up", nil]
      gone(db, body: ["m2"])
      assert over(db) == ["given_up", "given_up", "given_up", nil]
    end

    test "once their host lost its store", %{db: db} do
      Hosts.lost(db, "mac", [])
      assert over(db) == ["store_lost", "store_lost", "store_lost", nil]
    end

    for kind <- ["turn", "gone"] do
      test "once a person passed over a #{kind}, of an older fence too", %{db: db} do
        fact = %{n: 9, agent: "a", kind: unquote(kind), fence: 0, body: %{}, order: nil}
        cue = %{topic: "host_agents:mac", ids: ["a"]}
        assert {:ok, [], [^cue], _} = Hosts.passed(db, "mac", fact)
        assert over(db) == ["passed", "passed", "passed", nil]
        assert {:ok, [], [], _} = Hosts.passed(db, "mac", fact)
      end
    end

    test "but a passed state or news says nothing of a turn", %{db: db} do
      for kind <- ["agent", "news"] do
        fact = %{n: 9, agent: "a", kind: kind, fence: 1, body: %{}, order: nil}
        assert {:ok, [], [_], _} = Hosts.passed(db, "mac", fact)
      end

      assert over(db) == [nil, nil, nil, nil]
    end

    test "when one is told late of a run that is over already", %{db: db} do
      gone(db)
      told(db, "late", %{"message" => "m3"})
      assert over(db) == ["gone", "gone", "gone", "gone"]
    end

    test "when one is told late, or done, of a run that was given up", %{db: db} do
      open = ordered(db, order("message", 4))
      Hosts.fence(db, "mac", "a", 2)
      told(db, "late", %{"message" => "m3"})
      settled(db, open, "done")
      assert List.last(over(db)) == "given_up"
      assert [%{run_over: "given_up"}] = Hosts.words(db, "m4")
    end

    test "when one is told late, passed over or not, of a run that is not in sight", %{db: db} do
      Hosts.lost(db, "mac", [])
      fact = %{n: 9, agent: "a", kind: "late", fence: 1, body: %{"message" => "m3"}, order: nil}
      assert {:ok, [], [_], _} = Hosts.passed(db, "mac", fact)
      assert List.last(over(db)) == "lost"
    end
  end

  test "an end that is unknown says so until its run is gone or another one runs", %{db: db} do
    start = ordered(db, order("start", 1))
    ended = ordered(db, order("end", 2))
    unknown = %{end_outcome: "unknown", end_reason: "deadline", end_fence: 1}
    assert ^unknown = db |> settled(ended, "unknown", "deadline") |> Map.take(Map.keys(unknown))

    # The give-up moves the fence, and that end is still what a person must know.
    Hosts.fence(db, "mac", "a", 2)
    assert ^unknown = Map.take(agent(db), Map.keys(unknown))
    assert %{end_outcome: nil} = gone(db)

    settled(db, ended, "unknown")
    assert %{end_outcome: nil} = settled(db, %{start | n: 3, fence: 2}, "done")
    assert %{end_outcome: "done"} = settled(db, ended, "done")
    assert %{end_outcome: "done"} = gone(db)
  end

  test "an end that is refused leaves one that is unknown", %{db: db} do
    ordered(db, order("start", 1))
    ended = ordered(db, order("end", 2))
    settled(db, ended, "unknown", "deadline")
    assert %{end_outcome: "unknown", end_reason: "deadline"} = settled(db, ended, "refused", "no")
    assert %{end_outcome: "done"} = settled(db, ended, "done")
    assert %{end_outcome: "refused", end_reason: "no"} = settled(db, ended, "refused", "no")
  end

  test "a node that could not end a run says why, until the run is gone or ended", %{db: db} do
    ordered(db, order("start", 1))
    state(db, "running", "s:1:1")
    ended = ordered(db, order("end", 2))
    settled(db, ended, "unknown", "deadline")
    body = %{"run" => "s:1:1", "tries" => 3, "reason" => "not_dead"}
    # The give-up came before it.
    Hosts.fence(db, "mac", "a", 2)
    reason = ~s(["left",3,"not_dead"])

    assert %{end_outcome: "unknown", end_reason: ^reason, end_fence: 1, gone: false} =
             told(db, "left", body)

    assert %{end_outcome: nil, end_reason: nil} = gone(db)
    told(db, "left", body)
    assert %{end_outcome: "done"} = settled(db, ended, "done")
    assert apply_fact(db, "left", %{"tries" => 3}, []) == {:refused, {:bad_fact, "left"}}

    # A lost store stays the reason: no `gone` clears it.
    Hosts.lost(db, "mac", [ended])
    assert %{end_reason: "store_lost"} = told(db, "left", body)
  end

  # `HostAgents.tla`, rule 8.
  describe "a fact that a person passed over" do
    defp passed(db, kind, more \\ []) do
      fact = %{n: 9, agent: "a", kind: kind, fence: 1, body: %{}, order: nil}
      Hosts.passed(db, "mac", Map.merge(fact, Map.new(more)))
    end

    @cues [%{topic: "host_agents:mac", ids: ["a"]}]

    for kind <- ~w(agent turn gone news) do
      test "leaves the last state, as lost, until the next one: #{kind}", %{db: db} do
        ordered(db, order("start", 1))
        state(db, "running", "s:1:1")
        now = %{fence: 1, status: "running", lost: true, gone: false}
        now = Map.merge(now, %{start_outcome: nil, end_outcome: nil})
        assert passed(db, unquote(kind)) == {:ok, [], @cues, %{agent: now}}
        assert %{status: "running", lost: true, gone: false} = agent(db)
        assert Hosts.turns(db, "mac", "a", 0, 10) == []
        assert %{status: "stopped", lost: false} = state(db, "stopped", "s:1:1")
      end
    end

    test "makes the outcome of its order unknown, whatever it said", %{db: db} do
      start = ordered(db, order("start", 1))
      ended = ordered(db, order("end", 2))
      message = ordered(db, order("message", 3))

      for order <- [start, ended],
          do: assert({:ok, [], @cues, _} = passed(db, "done", order: order))

      assert {:ok, [], @cues, %{agent: %{end_outcome: "unknown"}, message: said}} =
               passed(db, "done", order: message)

      assert said == %{id: "m3", word: "unknown"}
      assert %{start_outcome: "unknown", start_reason: "passed", lost: false} = agent(db)
      assert %{end_outcome: "unknown", end_reason: "passed", end_fence: 1} = agent(db)
      assert {word(db, "m1"), word(db, "m3")} == {[{"mac", "unknown"}], [{"mac", "unknown"}]}
      # With no order there is nothing that it was the outcome of.
      assert {:ok, [], [], _} = passed(db, "done")
      # A person goes on: each may be ordered again.
      for order <- [ended, message, %{start | n: 4}], do: ordered(db, order)
    end

    test "still says of a message that it went in late", %{db: db} do
      ordered(db, order("start", 1))
      settled(db, ordered(db, order("message", 2)), "refused")
      assert {:ok, [], @cues, _} = passed(db, "late", body: %{"message" => "m2"})
      assert word(db, "m2") == [{"mac", "late"}]
      assert %{lost: false} = agent(db)
    end

    test "changes no row of an older fence, and writes none for an unknown agent", %{db: db} do
      ordered(db, order("start", 1))
      Hosts.fence(db, "mac", "a", 2)
      assert {:ok, [], [], %{agent: %{fence: 2}}} = passed(db, "gone")
      assert %{lost: false} = agent(db)

      assert passed(db, "gone", agent: "b") == {:ok, [], [], %{agent: nil}}
      start = order("start", 4, agent: "b")
      assert {:ok, [], [%{ids: ["b"]}], reads} = passed(db, "done", agent: "b", order: start)
      assert reads == %{agent: nil, message: %{id: "m4", word: "unknown"}}
      assert Hosts.agent(db, "mac", "b") == nil
      assert word(db, "m4") == [{"mac", "unknown"}]
    end
  end

  describe "a node with a new store" do
    # What was told of the agent, and whether a process of it may live.
    for {name, facts, lost?} <- [
          {"a run in its row", [{:state, "running"}], true},
          {"a row that stopped and was not told gone", [{:state, "stopped"}], true},
          {"a start that is done, before its row", [{:start, "done"}], true},
          {"a start that is unknown, before its row", [{:start, "unknown"}], true},
          {"a start that was refused", [{:start, "refused"}, {:state, "refused"}], false},
          {"a run that was told gone", [{:start, "done"}, {:state, "stopped"}, :gone], false},
          {"nothing at all", [], false}
        ] do
      test "after #{name}: lost is #{lost?}", %{db: db} do
        start = ordered(db, order("start", 1))

        for fact <- unquote(Macro.escape(facts)) do
          case fact do
            {:state, status} -> state(db, status, "s:1:1")
            {:start, outcome} -> settled(db, start, outcome)
            :gone -> gone(db)
          end
        end

        ends = if unquote(lost?), do: [Map.delete(order("end", 1), :n)], else: []
        assert {:ok, ^ends, [%{ids: ["a"]}]} = Hosts.lost(db, "mac", [])
        assert agent(db).lost == unquote(lost?)
      end
    end

    test "makes each open order unknown, and its message too", %{db: db} do
      open = for o <- [order("start", 1), order("message", 2)], do: ordered(db, o)
      assert {:ok, [%{kind: "end"}], _} = Hosts.lost(db, "mac", open)
      assert %{lost: true, start_outcome: "unknown", start_reason: "store_lost"} = agent(db)
      assert {word(db, "m1"), word(db, "m2")} == {[{"mac", "unknown"}], [{"mac", "unknown"}]}
    end

    test "is lost again until it tells of the agent, and then no more", %{db: db} do
      ordered(db, order("start", 1))
      state(db, "running", "s:1:1")
      assert {:ok, [_], _} = Hosts.lost(db, "mac", [])
      assert {:ok, [_], _} = Hosts.lost(db, "mac", [])
      assert %{lost: false} = state(db, "running", "new:1:1")
    end

    test "leaves a process that is in sight until a start there is done", %{db: db} do
      ordered(db, order("start", 1))
      state(db, "running", "s:1:1")
      assert {:ok, [%{fence: 1}], _} = Hosts.lost(db, "mac", [])
      left = %{end_outcome: "unknown", end_reason: "store_lost", end_fence: 1}
      shown = &Map.take(&1, Map.keys(left))
      assert shown.(agent(db)) == left

      # The new node has no row of the agent, so it refuses the end. Then a person gives it up.
      settled(db, order("end", 1), "refused", "no_session")
      Hosts.fence(db, "mac", "a", 2)
      assert %{lost: false} = agent(db)
      assert shown.(agent(db)) == left

      # The process that was left refuses a start under its name. What is told of that start says
      # nothing of the process.
      start = ordered(db, order("start", 2, fence: 2))
      settled(db, start, "refused", "live")
      state(db, "refused", "n:2:2", fence: 2)
      settled(db, order("end", 3, fence: 2), "done")
      for fence <- [1, 2], do: gone(db, fence: fence)
      assert shown.(agent(db)) == left

      start = ordered(db, order("start", 4, fence: 2))
      assert %{end_outcome: nil, end_reason: nil} = settled(db, start, "done")
    end

    test "leaves an older run in sight whose end was unknown", %{db: db} do
      ordered(db, order("start", 1))
      settled(db, ordered(db, order("end", 2)), "unknown", "deadline")
      Hosts.fence(db, "mac", "a", 2)
      assert {:ok, [], _} = Hosts.lost(db, "mac", [])
      assert %{end_outcome: "unknown", end_reason: "store_lost", end_fence: 1} = agent(db)
    end

    test "numbers from 1 again, and a start there counts as later than the row", %{db: db} do
      ordered(db, order("start", 17))
      state(db, "stopped", "s:17:1")
      gone(db)
      assert {:ok, [], _} = Hosts.lost(db, "mac", [])
      settled(db, ordered(db, order("start", 1)), "done")
      assert {:ok, [%{kind: "end"}], _} = Hosts.lost(db, "mac", [])
    end

    test "leaves the agents of another host as they are", %{db: db} do
      ordered(db, order("start", 1))
      state(db, "running", "s:1:1")
      assert Hosts.lost(db, "pc", []) == {:ok, [], []}
      assert %{lost: false} = agent(db)
    end
  end

  # HostGit.tla, rule 8.
  test "a head counts for the run it names alone", %{db: db} do
    :ok = Hosts.fence(db, "mac", "a", 1)
    told(db, "agent", %{"status" => "stopped", "run" => "5f:1:1"})
    assert Hosts.head(db, "mac", "a") == nil
    told(db, "head", %{"run" => "5f:1:1", "held" => [%{"pid" => 9}], "since" => 1})
    assert %{"held" => [%{"pid" => 9}]} = Hosts.head(db, "mac", "a")
    told(db, "head", %{"run" => "5f:1:1", "commit" => "c0ffee"})
    assert Hosts.head(db, "mac", "a") == %{"run" => "5f:1:1", "commit" => "c0ffee"}

    # A new run is the agent's from its first word on, and a late head of the old one is not its own.
    told(db, "agent", %{"status" => "starting", "run" => "5f:2:1"})
    assert Hosts.head(db, "mac", "a") == nil
    told(db, "head", %{"run" => "5f:1:1", "commit" => "c0ffee"})
    assert Hosts.head(db, "mac", "a") == nil
    # Nor is one of a fence that is not the agent's any more.
    :ok = Hosts.fence(db, "mac", "a", 2)
    told(db, "head", %{"run" => "5f:2:1", "commit" => "c0ffee"})
    assert Hosts.head(db, "mac", "a") == nil
    assert apply_fact(db, "head", %{"run" => "5f:2:1"}, []) == {:refused, {:bad_fact, "head"}}
  end

  test "a fact that breaks a rule is refused, and writes nothing", %{db: db} do
    start = ordered(db, order("start", 1))
    before = agent(db)

    for {kind, body, more, reason} <- [
          {"cost", %{}, [], {:unknown_kind, "cost"}},
          {"done", %{"reason" => nil}, [], :no_order},
          {"agent", %{"run" => "s:1:1"}, [], {:bad_fact, "agent"}},
          {"agent", %{"status" => "running", "run" => "17"}, [], {:bad_fact, "agent"}},
          {"turn", %{"turn" => 1, "messages" => []}, [], {:bad_fact, "turn"}},
          {"gone", %{}, [], {:bad_fact, "gone"}},
          {"late", %{}, [], {:bad_fact, "late"}},
          {"done", %{}, [order: start, fence: 2], {:not_ordered, "a", 2}},
          {"gone", %{"exited" => []}, [agent: "b"], {:not_ordered, "b", 1}}
        ] do
      assert {kind, apply_fact(db, kind, body, more)} == {kind, {:refused, reason}}
    end

    own = %{n: 1, agent: "a", kind: "gone", fence: 1, body: %{"exited" => []}, order: nil}
    assert Hosts.apply_fact(db, "mac", "mac", own) == {:refused, {:own_host, "mac"}}
    assert agent(db) == before
    assert Hosts.turns(db, "mac", "a", 0, 10) == []
  end

  test "a read finds an agent's rows by an index", %{db: db} do
    for sql <- [
          "SELECT * FROM host_agents WHERE host = 'mac' AND agent = 'a'",
          "SELECT * FROM host_turns WHERE host = 'mac' AND agent = 'a' AND id > 3 ORDER BY id",
          "SELECT * FROM host_messages WHERE host = 'mac' AND agent = 'a'",
          "SELECT * FROM host_messages WHERE message = 'm1'",
          "SELECT * FROM host_messages WHERE host = 'mac' AND carrier = 'm1'",
          "SELECT MAX(n) FROM host_messages WHERE n IS NOT NULL",
          "SELECT n, message FROM host_messages WHERE n > 3 ORDER BY n LIMIT 9"
        ] do
      plan = for [_, _, _, step] <- Store.query(db, "EXPLAIN QUERY PLAN " <> sql, []), do: step
      assert [step] = plan
      assert step =~ "SEARCH"
      assert step =~ "INDEX"
    end
  end

  describe "on a link" do
    setup do
      pair = LinkPair.start(apply: &Hosts.apply_fact(&1, "ws", "mac", &2), lost: &lost/2)
      {:ok, db} = Hosts.open(pair.opts.link[:path])
      write = &Link.write(pair.link, fn db -> Hosts.orders(db, "mac", &1) end)
      %{pair: pair, db: db, write: write}
    end

    defp lost(db, orders), do: Hosts.lost(db, "mac", orders)

    defp running,
      do: LinkPair.row("agent", body: %{"status" => "running", "run" => "s:1:1"})

    test "an order that its owner refuses is not stored", %{pair: pair, db: db, write: write} do
      message = Map.delete(order("message", 1), :n)
      assert write.([message]) == {:refused, {:not_ordered, "a", 1}}
      assert status(pair, :link).written == 0
      assert Hosts.words(db, "m1") == []
    end

    test "a change and the link's cursor are one commit", %{pair: pair, db: db, write: write} do
      assert write.([Map.delete(order("start", 1), :n)]) == {:ok, [1]}
      pair |> connect() |> carry_all()

      # The cursor is written after the change. Here that write fails.
      Store.query(
        db,
        """
        CREATE TRIGGER cut BEFORE INSERT ON link_nodes WHEN NEW.applied > 0
        BEGIN SELECT RAISE(ABORT, 'cut'); END
        """,
        []
      )

      done = LinkPair.row("done", about: 1, body: %{"reason" => nil})
      {:ok, [1, 2]} = Link.Node.write(pair.node, [done, running()])
      CodingAgentFramework.TestLog.capture_log(fn -> carry_all(pair) end)
      assert %{status: nil, start_outcome: nil} = agent(db)
      assert read(pair, :link, "SELECT applied FROM link_nodes") == [[0]]
      assert word(db, "m1") == [{"mac", nil}]

      Store.query(db, "DROP TRIGGER cut", [])
      pair |> restart(:link) |> connect() |> carry_all()
      assert %{status: "running", start_outcome: "done"} = agent(db)
      assert read(pair, :link, "SELECT applied FROM link_nodes") == [[2]]
      assert word(db, "m1") == [{"mac", "done"}]
    end
  end
end
