defmodule CodingAgentFramework.HostSeatsTest do
  # Each test is named for the HostSeat.tla step or invariant that it checks.
  use ExUnit.Case, async: true

  doctest CodingAgentFramework.HostSeats, only: [same_wait?: 2]
  doctest CodingAgentFramework.HostSeats.Shown

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{HostSeats, Store}
  alias CodingAgentFramework.HostGit.Starts
  alias CodingAgentFramework.HostSeats.{Shown, Symptoms}
  alias CodingAgentFramework.Sessions.{Hosts, Orders, Table}

  @base String.duplicate("a", 40)
  @at %{cap: 1, node: "c1", commit: "c1"}

  setup do
    path = Path.join(test_dir(), "seats.db")
    {:ok, _} = Table.open(path)
    {:ok, db} = HostSeats.open(path)
    %{db: db, path: path}
  end

  defp want(agent, more \\ []) do
    work = %{
      "account" => "work",
      "model" => "opus",
      "permission_mode" => "auto",
      "viewer" => [200, 50],
      "first" => %{"uuid" => "m-" <> agent, "text" => "The brief."}
    }

    ask = %{project: "app", agent: agent, branch: "fix/" <> agent, host: "mac", base: @base}
    Map.merge(Map.merge(ask, %{parent: "main", work: work}), Map.new(more))
  end

  defp ask(db, want, opts \\ []) do
    none = [cap: 9, taken: fn _, _ -> false end, holding: fn _, _ -> [] end]
    HostSeats.ask(db, want, Keyword.merge(none, opts))
  end

  defp asked(db, agent, more \\ []) do
    {:ok, row} = ask(db, want(agent, more))
    row.id
  end

  # As `Link.write/2` runs its function.
  defp write(db, fun) do
    Store.transaction(db, fn -> {:ok, fun.(db)} end)
  catch
    refused -> refused
  end

  defp order(db, id, at \\ @at), do: write(db, &HostSeats.order(&1, id, at))
  defp stop(db, id, how \\ :now), do: write(db, &HostSeats.stop(&1, id, how))

  test "Ask: a start waits, without a seat, and holds its branch", %{db: db} do
    {:ok, row} = ask(db, want("a"))
    assert %{state: "waiting", reason: "new", seat: false, fence: 1, host: "mac"} = row
    refute Map.has_key?(row, :body)
    assert %{id: id, agent: "a"} = Starts.holder(db, "app", "fix/a")
    assert id == row.id
    assert {:refused, {:held, %{agent: "a"}}} = ask(db, want("b", branch: "fix/a", host: "box"))
    assert [%{agent: "a"}] = HostSeats.open_on(db, "mac")
    assert HostSeats.open_on(db, "box") == []
  end

  test "a name is one agent's over all hosts, this one too", %{db: db} do
    id = asked(db, "a")
    again = want("a", branch: "fix/two", host: "box")
    assert ask(db, again) == {:refused, {:taken, "mac"}}
    assert ask(db, want("b"), taken: fn _, "b" -> true end) == {:refused, {:taken, :here}}
    # What is refused holds no branch.
    assert Starts.holder(db, "app", "fix/two") == nil
    assert Starts.holder(db, "app", "fix/b") == nil
    assert {:ok, []} = stop(db, id)
    assert {:ok, %{fence: 2}} = ask(db, again)
  end

  test "a parent's cap counts its agents on every host, this one too", %{db: db} do
    {:ok, [_]} = order(db, asked(db, "a"))
    asked(db, "b", host: "box")
    asked(db, "other", parent: "another")
    here = fn _, "main" -> [{"c", :active}] end
    why = [%{name: "a", why: :active}, %{name: "b", why: :waiting}, %{name: "c", why: :active}]
    assert ask(db, want("d"), cap: 3, holding: here) == {:refused, {:cap, 3, why}}
    assert {:ok, _} = ask(db, want("d"), cap: 4, holding: here)
  end

  test "a start that no node could read never waits", %{db: db} do
    bad = Map.delete(want("a").work, "account")
    assert ask(db, want("a", work: bad)) == {:refused, {:bad, "account"}}
    assert HostSeats.open_on(db, "mac") == []
  end

  test "Grant: the seat and the order are one step, and the order is one a node reads", %{db: db} do
    id = asked(db, "a")
    assert {:ok, [order]} = order(db, id)
    assert %{agent: "a", kind: "start", fence: 1} = order
    assert {:ok, {:start, start}} = Orders.read(order)
    assert %{commit: "c1", start_id: ^id, account: "work", permission_mode: "auto"} = start
    assert %{state: "ordered", seat: true, reason: nil, since: nil} = HostSeats.get(db, id)
    assert %{fence: 1} = Hosts.agent(db, "mac", "a")
    assert order(db, id) == {:refused, {:state, "ordered"}}

    # Its transaction did not go through: neither did the seat.
    two = asked(db, "b", host: "box")

    fun = fn db ->
      HostSeats.order(db, two, @at)
      throw({:refused, :cut})
    end

    assert write(db, fun) == {:refused, :cut}
    assert %{state: "waiting", seat: false} = HostSeats.get(db, two)
  end

  test "CapHolds: two that ask at once never both take the last seat", %{db: db, path: path} do
    ids = for name <- ~w(a b c), do: asked(db, name)

    answers =
      ids
      |> Enum.map(fn id ->
        Task.async(fn ->
          {:ok, own} = HostSeats.open(path)
          order(own, id, %{@at | cap: 2})
        end)
      end)
      |> Task.await_many(scaled(10_000))

    assert [{:refused, {:waits, {:cap, 2, seated}}}] = Enum.reject(answers, &match?({:ok, _}, &1))
    assert length(seated) == 2
    # Each host has its own cap.
    assert {:ok, [_]} = order(db, asked(db, "d", host: "box"))
  end

  test "a node that runs another commit, or is not heard, gets no order", %{db: db} do
    id = asked(db, "a")
    assert {:refused, {:waits, why}} = order(db, id, %{@at | node: "c0"})
    assert {:ok, %{reason: ~s(["commit","c0"]), since: since}} = HostSeats.waits(db, id, why)
    # The same reason again keeps the time.
    assert {:ok, %{since: ^since}} = HostSeats.waits(db, id, why)
    assert {:refused, {:waits, {:commit, nil}}} = order(db, id, %{@at | node: nil})
    assert {:ok, [_]} = order(db, id)
    assert HostSeats.waits(db, id, :quiet) == {:refused, {:state, "ordered"}}
  end

  test "a node that told what it runs with is compared by that, and not by its commit", %{db: db} do
    id = asked(db, "a")
    # The same commit does not count then.
    assert {:refused, {:waits, why}} = order(db, id, Map.put(@at, :runs_with, {"3-aa", "3-bb"}))
    assert {:ok, %{reason: ~s(["runs_with","3-aa","3-bb"])}} = HostSeats.waits(db, id, why)

    at = Map.put(%{@at | node: "c0"}, :runs_with, {"3-bb", "3-bb"})
    assert HostSeats.ready(db, id, at) == :ok
    assert {:ok, [start]} = order(db, id, at)
    assert start.body["commit"] == "3-bb"

    # The node was switched meanwhile, to a release that tells none.
    outcome(db, start, "refused", ~s(["commit","c0"]))
    assert %{state: "waiting", seat: true} = read(db, id)
    assert {:refused, {:waits, {:commit, "c0"}}} = order(db, id, %{@at | node: "c0"})
    assert {:ok, [%{body: %{"commit" => "c1"}}]} = order(db, id)
  end

  test "Stop: a start that waits is over; one that was ordered keeps its seat", %{db: db} do
    id = asked(db, "a")
    assert stop(db, id) == {:ok, []}
    assert %{state: "over", seat: false} = HostSeats.get(db, id)
    assert order(db, id) == {:refused, {:state, "over"}}

    two = asked(db, "b")
    {:ok, [_]} = order(db, two)
    assert {:ok, [%{kind: "end", fence: 1} = soft]} = stop(db, two, :after_messages)
    assert {:ok, {:end, :after_messages}} = Orders.read(soft)
    assert stop(db, two, :after_messages) == {:ok, []}
    assert {:ok, [hard]} = stop(db, two, :now)
    assert {:ok, {:end, :now}} = Orders.read(hard)
    assert stop(db, two, :now) == {:ok, []}
    assert stop(db, two, :after_messages) == {:ok, []}
    assert %{state: "ordered", seat: true, ending: "now"} = HostSeats.get(db, two)
    assert stop(db, 99) == {:refused, {:no_start, 99}}
  end

  test "home: the newest start says where an agent is, with its fence", %{db: db} do
    assert HostSeats.home(db, "a") == :here
    id = asked(db, "a")
    assert HostSeats.home(db, "a") == {:unknown, :starting}
    {:ok, [_]} = order(db, id)
    assert HostSeats.home(db, "a") == {:host, "mac", 1}

    # A fence that moved in the host's row alone is not given twice.
    :ok = Hosts.fence(db, "mac", "b", 5)
    assert {:ok, %{fence: 6}} = ask(db, want("b", host: "box"))
    {:ok, []} = stop(db, HostSeats.get(db, id + 1).id)
    assert HostSeats.home(db, "b") == {:host, "box", 6}
  end

  test "a name that starts here is here, until a host has it again", %{db: db} do
    assert HostSeats.here(db, "a") == :ok
    id = asked(db, "a")
    assert HostSeats.here(db, "a") == {:refused, {:taken, "mac"}}
    {:ok, [_]} = order(db, id)
    assert HostSeats.here(db, "a") == {:refused, {:taken, "mac"}}
    assert HostSeats.home(db, "a") == {:host, "mac", 1}
    assert HostSeats.edges(db, "ws") == [edge("a", "main", "mac")]

    # Its process may still run there, and the agent goes on here.
    {:ok, [_]} = write(db, &HostSeats.give_up(&1, id))
    assert HostSeats.home(db, "a") == {:unknown, :given_up}
    assert HostSeats.here(db, "a") == :ok
    assert HostSeats.home(db, "a") == :here
    assert HostSeats.edges(db, "ws") == []
    assert %{state: "given_up", seat: true} = HostSeats.get(db, id)

    asked(db, "a", host: "box", branch: "fix/other", parent: "other-main")
    assert HostSeats.home(db, "a") == {:unknown, :starting}
    assert HostSeats.edges(db, "ws") == [edge("a", "other-main", "box")]
  end

  defp edge(name, parent, host), do: %{name: name, project: "app", parent: parent, on_host: host}

  # An agent of the workstation, as `Sessions` writes its row.
  defp here(db, name, status, more \\ []) do
    row = [
      name: name,
      host: "ws",
      kind: "delegate",
      parent: "main",
      project: "app",
      status: status
    ]

    row = Keyword.merge(row ++ [socket: name, started_at: 1, updated_at: 1], more)
    Store.query(db, "DELETE FROM agents WHERE name = ?1", [name])
    Store.insert(db, "agents", row, "RETURNING id")
  end

  defp edges(db) do
    for e <- HostSeats.edges(db, "ws"), into: %{}, do: {e.name, {e.parent, e[:on_host]}}
  end

  test "the tree has each name once: an agent here that has not ended wins", %{db: db} do
    here(db, "main", "running", kind: "main", parent: nil)
    here(db, "far", "running", host: "another")
    asked(db, "b", parent: "other")
    main = %{"main" => {nil, nil}, "b" => {"other", "mac"}}
    assert edges(db) == main

    # A start waits, was ordered, and is over: the same edge.
    id = asked(db, "a", parent: "other")
    there = Map.put(main, "a", {"other", "mac"})
    assert edges(db) == there
    {:ok, [_]} = order(db, id)
    assert edges(db) == there

    for {status, wins} <- [
          {"starting", :here},
          {"running", :here},
          {"stopped", :here},
          {"ended", :host},
          {"refused", :host}
        ] do
      here(db, "a", status)
      want = if wins == :here, do: Map.put(main, "a", {"main", nil}), else: there
      assert {status, edges(db)} == {status, want}
    end
  end

  test "an agent that started here after its time on a host stands, once it ended too", %{db: db} do
    here(db, "a", "ended")
    id = asked(db, "a", parent: "other")
    assert edges(db) == %{"a" => {"other", "mac"}}
    {:ok, []} = stop(db, id)
    assert edges(db) == %{"a" => {"other", "mac"}}

    :ok = HostSeats.here(db, "a")
    here(db, "a", "running")
    assert edges(db) == %{"a" => {"main", nil}}
    here(db, "a", "ended")
    assert edges(db) == %{"a" => {"main", nil}}

    # Until a host has the name again: that start is the later one.
    id = asked(db, "a", parent: "third", host: "box")
    assert edges(db) == %{"a" => {"third", "box"}}

    # Its first start there does not come back once it starts here again.
    {:ok, []} = stop(db, id)
    :ok = HostSeats.here(db, "a")
    assert edges(db) == %{"a" => {"main", nil}}
  end

  test "ended_names: an agent has ended where it was last, here or on a host", %{db: db} do
    ended = &HostSeats.ended_names(db, "ws", &1)
    [run, old] = for {n, s} <- [{"run", "running"}, {"old", "ended"}], do: hd(hd(here(db, n, s)))
    here(db, "far", "ended", host: "another")
    main = hd(hd(here(db, "main", "stopped", kind: "main", parent: nil)))
    [waits, over, gave] = for n <- ["waits", "over", "gave"], do: asked(db, n)
    {:ok, []} = stop(db, over)
    {:ok, [_]} = order(db, gave)

    assert ended.(:all) == ["old", "over"]
    {:ok, [_]} = write(db, &HostSeats.give_up(&1, gave))
    assert ended.(:all) == ["gave", "old", "over"]
    assert ended.({:names, ["gave", "waits", "none", "old", "old"]}) == ["gave", "old"]
    assert ended.([run, old, main, 99]) == ["old"]

    # One that ended here and has a newer start there has not ended, until that is over.
    id = asked(db, "old")
    assert ended.([old]) == []
    assert ended.(:all) == ["gave", "over"]
    {:ok, []} = stop(db, id)
    assert ended.([old]) == ["old"]

    # One that was there and runs here now has not ended.
    :ok = HostSeats.here(db, "over")
    refute "over" in ended.(:all)
    here(db, "over", "running")
    refute "over" in ended.(:all)
    here(db, "over", "ended")
    assert "over" in ended.(:all)

    # All that had a start on one host, whoever has them now.
    {:ok, []} = stop(db, asked(db, "boxed", host: "box"))
    assert ended.({:host, "box"}) == ["boxed"]
    assert ended.({:host, "mac"}) == ended.(:all) -- ["boxed"]
    assert ended.({:host, "none"}) == []

    # A main session declared here has no start yet, so nothing marked its name.
    here(db, "gave", "declared", kind: "main", parent: nil)
    assert ended.({:names, ["gave"]}) == []

    # A main session that was there and is stopped here can go on.
    id = asked(db, "waits2")
    {:ok, []} = stop(db, id)
    here(db, "waits2", "stopped", kind: "main", parent: nil)
    :ok = HostSeats.here(db, "waits2")
    assert ended.({:names, ["waits2"]}) == []
    assert %{state: "waiting"} = HostSeats.get(db, waits)
  end

  test "an agent that is over keeps its place in the tree", %{db: db} do
    {:ok, []} = stop(db, asked(db, "a"))
    assert [%{name: "a"}] = HostSeats.edges(db, "ws")
  end

  # A fact of the mac's node, for the agent's newest order of `kind` when it settles one.
  defp fact(db, kind, order, body, more \\ []) do
    fact = %{n: 1, agent: "a", kind: kind, fence: 1, body: body, order: order}
    fact = Map.merge(fact, Map.new(more))
    Store.transaction(db, fn -> HostSeats.apply_fact(db, "ws", "mac", fact) end)
  end

  defp outcome(db, order, kind, reason \\ nil, more \\ []),
    do: {:ok, [], _} = fact(db, kind, Map.put(order, :n, 1), %{"reason" => reason}, more)

  defp gone(db), do: {:ok, [], _} = fact(db, "gone", nil, %{"exited" => []})

  defp shown(db, host \\ "mac", ids \\ :all),
    do: for(r <- Shown.read(db, host, ids), do: {r.name, r.state, r.why})

  test "Shown: a start waits, is ordered, runs, and is over", %{db: db} do
    id = asked(db, "a")
    assert shown(db) == [{"a", "starting", "new"}]
    {:ok, [start]} = order(db, id)
    assert shown(db) == [{"a", "starting", "ordered"}]
    outcome(db, start, "done")
    runs(db, %{"session" => "s1"})
    # Its first message went in, and no turn names it yet.
    assert shown(db) == [{"a", "working", nil}]

    turn = %{"turn" => 1, "id" => "t1", "messages" => ["m-a"], "report" => "Done."}
    {:ok, [], _} = fact(db, "turn", nil, Map.merge(turn, %{"is_error" => false, "offset" => 7}))
    assert shown(db) == [{"a", "idle", nil}]

    assert [%{id: "a", host: "mac", project: "app", parent: "main", fence: 1, here: false}] =
             Shown.read(db, "mac", ["a", "b"])

    assert shown(db, "mac", ["b"]) == []
    assert shown(db, "box") == []

    # Its one resume, and then its end.
    gone(db)
    assert shown(db) == [{"a", "gone", "gone"}]
    marked(db, id)
    first = %{"uuid" => "m2", "text" => "Go on."}
    {:ok, [_]} = order(db, id, Map.put(@at, :first, first))
    assert shown(db) == [{"a", "starting", "ordered"}]
    gone(db)
    assert shown(db) == [{"a", "ended", "gone"}]
  end

  test "Shown: what nobody can say is unread with its reason, never idle", %{db: db} do
    {id, start} = ordered(db)
    outcome(db, start, "unknown", "setup_left")
    assert [{"a", "unread", why}] = shown(db)
    assert why =~ "setup_left"
    :ok = Store.update(db, "host_seats", id, lost: 1)
    assert shown(db) == [{"a", "unread", "store_lost"}]
    :ok = Store.update(db, "host_seats", id, state: "given_up")
    assert shown(db) == [{"a", "unread", "given_up"}]
  end

  test "Shown: what the node said of an older start is not said of the newest", %{db: db} do
    {id, _start} = ordered(db)
    runs(db, %{"session" => "s1", "account" => "work"})
    gone(db)
    {:ok, []} = stop(db, id)
    assert [%{state: "ended", session_id: "s1", account: "work"}] = Shown.read(db, "mac", :all)
    asked(db, "a", branch: "fix/b")
    assert [%{state: "starting", session_id: nil, account: nil}] = Shown.read(db, "mac", :all)
  end

  test "Shown: a name's newest start on the host is its row, and one started here since says so",
       %{db: db} do
    {:ok, []} = stop(db, asked(db, "a"))
    assert [{"a", "ended", _}] = shown(db)
    id = asked(db, "a")
    assert [%{state: "starting", fence: 2}] = Shown.read(db, "mac", :all)
    {:ok, []} = stop(db, id)
    assert HostSeats.last_host(db, "a") == "mac"
    assert HostSeats.last_host(db, "b") == nil
    assert HostSeats.hosts(db) == ["mac"]
    :ok = HostSeats.here(db, "a")
    assert [%{here: true, state: "ended"}] = Shown.read(db, "mac", :all)
  end

  test "SetupResumed: a setup that hung and is gone frees the seat, and nothing is resumed",
       %{db: db} do
    {id, start} = ordered(db)
    outcome(db, start, "unknown", "setup_left")
    {:ok, [], _} = fact(db, "left", nil, %{"tries" => 3, "reason" => "not_dead"})
    assert %{doubt: doubt, seat: true} = HostSeats.get(db, id)
    assert JSON.decode!(doubt) == ["left", 3, "not_dead"]
    {:ok, [], _} = fact(db, "gone", nil, %{"exited" => [], "ran" => false})
    assert read(db, id) == %{state: "over", seat: false, reason: "never_ran"}
    # Its end is its base, so no head is waited for.
    assert %{ended: base, base: base} = Starts.get(db, id)
    assert base != nil
  end

  test "an end that the host refuses keeps the seat with its reason, until a person's word",
       %{db: db} do
    {id, start} = ordered(db)
    outcome(db, start, "done")
    why = ~s(["not_delegate","main"])
    {:ok, [first]} = stop(db, id, :after_messages)
    outcome(db, first, "unknown", "deadline")
    assert HostSeats.unsure(db) == []
    {:ok, [again]} = stop(db, id)
    outcome(db, again, "refused", why)
    assert [{%{id: ^id, seat: true}, doubt}] = HostSeats.unsure(db)
    assert JSON.decode!(doubt) == ["refused", why]

    # A doubt that is shown stays.
    outcome(db, again, "refused", "other")
    assert [{_, ^doubt}] = HostSeats.unsure(db)
    assert {:ok, %{state: "over", seat: false}} = HostSeats.word(db, id)
    assert HostSeats.unsure(db) == []
  end

  defp runs(db, more) do
    body = Map.merge(%{"status" => "running", "run" => "5f:1:1"}, Map.new(more))
    {:ok, [], _} = fact(db, "agent", nil, body)
  end

  defp ordered(db) do
    id = asked(db, "a")
    {:ok, [start]} = order(db, id)
    {id, start}
  end

  defp read(db, id), do: Map.take(HostSeats.get(db, id), [:state, :seat, :reason])
  defp holds?(db, id), do: Starts.get(db, id).holds

  test "a start stopped before anything went to its host frees its branch", %{db: db} do
    id = asked(db, "a")
    assert {:ok, []} = stop(db, id)
    assert HostSeats.owed(db) == []
    assert {:ok, _} = ask(db, want("a"))
  end

  test "a start stopped after something may be on its host still owes its branch", %{db: db} do
    id = asked(db, "a")
    assert {:ok, %{prepared: true}} = HostSeats.prepare(db, id)
    assert {:ok, []} = stop(db, id)
    assert [%{id: ^id, state: "over"}] = HostSeats.owed(db)
    assert {:refused, {:held, _}} = ask(db, want("a"))
    assert HostSeats.prepare(db, id) == {:refused, {:state, "over"}}

    {:ok, _} = Store.transaction(db, fn -> Starts.told(db, id, @base) end)
    {:ok, _} = Starts.fetched(db, id, @base)
    {:ok, _} = Starts.release(db, id)
    assert HostSeats.owed(db) == []
    assert {:ok, _} = ask(db, want("a"))
  end

  test "a stop of a resume that waits frees the seat, and the run's end stays", %{db: db} do
    {id, start} = ordered(db)
    outcome(db, start, "done")
    gone(db)
    assert read(db, id) == %{state: "waiting", seat: true, reason: "gone"}
    commit = String.duplicate("b", 40)
    {:ok, _} = Store.transaction(db, fn -> Starts.told(db, id, commit) end)
    marked(db, id)

    assert {:ok, []} = stop(db, id)
    assert Starts.get(db, id).again == nil
    assert read(db, id) == %{state: "over", seat: false, reason: "stopped"}
    assert %{ended: ^commit, holds: true, given: false} = Starts.get(db, id)
    assert [%{id: ^id}] = HostSeats.owed(db)
    assert {:ok, [_]} = order(db, asked(db, "b"))
  end

  test "Apply: an end that is done frees the seat, and one that is unknown does not", %{db: db} do
    {id, start} = ordered(db)
    outcome(db, start, "unknown")
    assert %{state: "ordered", seat: true} = read(db, id)
    {:ok, [ends]} = stop(db, id)
    outcome(db, ends, "unknown", "deadline")
    assert %{state: "ordered", seat: true} = read(db, id)
    # The healer ended it.
    gone(db)
    assert read(db, id) == %{state: "over", seat: false, reason: "gone"}

    {:ok, two} = ask(db, want("a", branch: "fix/two"))
    {:ok, [_]} = order(db, two.id)
    {:ok, [ends]} = stop(db, two.id)
    outcome(db, ends, "done", nil, fence: 2)
    assert read(db, two.id) == %{state: "over", seat: false, reason: "ended"}
  end

  test "NoDoomedStart: the end behind a start that was given up is that start's end", %{db: db} do
    {id, start} = ordered(db)
    {:ok, [ends]} = stop(db, id)
    outcome(db, start, "refused", "given_up")
    assert %{state: "ordered", seat: true} = read(db, id)
    outcome(db, ends, "refused", "no_session")
    assert %{state: "over", seat: false} = read(db, id)
  end

  # Its host marked the worktree's new use.
  defp marked(db, id) do
    {:ok, %{use: use}} = Starts.again(db, id)
    {:ok, _} = Starts.marked(db, id, {use, :marked})
  end

  test "a run that is gone gets one resume, in its seat and its session", %{db: db} do
    {id, _start} = ordered(db)
    runs(db, %{"session" => "s1"})
    gone(db)
    # Nobody takes the seat meanwhile.
    assert {:refused, {:waits, {:cap, 1, ["a"]}}} = order(db, asked(db, "b"))
    assert HostSeats.home(db, "a") == {:unknown, :starting}

    assert order(db, id) == {:refused, :no_first}
    first = %{"uuid" => "m2", "text" => "Go on."}
    assert order(db, id, Map.put(@at, :first, first)) == {:refused, :not_marked}
    assert %{state: "waiting", seat: true} = read(db, id)
    marked(db, id)
    assert {:ok, [order]} = order(db, id, Map.put(@at, :first, first))
    assert {:ok, {:start, %{resume: "s1", start_id: ^id} = start}} = Orders.read(order)
    assert start.first.uuid == "m2"
    assert order.fence == 1

    gone(db)
    assert read(db, id) == %{state: "over", seat: false, reason: "gone"}
  end

  test "EndForgotten: a resume that its host refuses leaves the end of the run before", %{db: db} do
    {id, _start} = ordered(db)
    runs(db, %{"session" => "s1"})
    gone(db)
    commit = String.duplicate("b", 40)
    {:ok, _} = Store.transaction(db, fn -> Starts.told(db, id, commit) end)
    first = Map.put(@at, :first, %{"uuid" => "m2", "text" => "Go on."})
    marked(db, id)
    {:ok, [start]} = order(db, id, first)

    # Another commit of the app: it waits again, and takes its tree up again.
    outcome(db, start, "refused", ~s(["commit","c0"]))
    assert %{state: "waiting", seat: true} = read(db, id)
    assert %{ended: ^commit, again: nil} = Starts.get(db, id)
    assert order(db, id, first) == {:refused, :not_marked}
    marked(db, id)
    {:ok, [start]} = order(db, id, first)

    outcome(db, start, "refused", "logged_out")
    assert %{state: "over", seat: false} = read(db, id)
    assert %{ended: ^commit, again: nil, holds: true} = Starts.get(db, id)
    assert [%{id: ^id}] = HostSeats.owed(db)
  end

  test "a resume that ran has no end until its own is told", %{db: db} do
    for {name, kind, reason} <- [
          {"a", "done", nil},
          {"b", "unknown", "deadline"},
          {"c", "refused", ~s(["ran","exited"])}
        ] do
      id = asked(db, name)
      {:ok, _} = order(db, id)
      {:ok, [], _} = fact(db, "gone", nil, %{"exited" => []}, agent: name)
      commit = String.duplicate("b", 40)
      {:ok, _} = Store.transaction(db, fn -> Starts.told(db, id, commit) end)
      marked(db, id)
      {:ok, [start]} = order(db, id)
      outcome(db, start, kind, reason, agent: name)
      assert %{ended: nil, again: nil} = Starts.get(db, id)
      {:ok, [], _} = fact(db, "gone", nil, %{"exited" => []}, agent: name)
      assert %{state: "over"} = read(db, id)
    end
  end

  # A resume that was ordered, after a run that told its end.
  defp resumed(db) do
    {id, _start} = ordered(db)
    gone(db)
    {:ok, _} = Store.transaction(db, fn -> Starts.told(db, id, @base) end)
    marked(db, id)
    {:ok, [start]} = order(db, id)
    {id, start}
  end

  test "a resume that ends where the run before ended is fetched again", %{db: db} do
    {id, start} = resumed(db)
    Store.update(db, "host_seats", id, prepared: 1)
    assert {:fetch, _start, asked} = HostSeats.due(db, id)
    # Something moved the branch after that end.
    {:ok, _} = Starts.fetched(db, id, String.duplicate("e", 40))
    {:ok, _} = HostSeats.fetched(db, id, asked, nil)
    assert HostSeats.due(db, id) == nil
    outcome(db, start, "done")
    {:ok, _} = Store.transaction(db, fn -> Starts.told(db, id, @base) end)
    assert {:fetch, _start, ^asked} = HostSeats.due(db, id)
  end

  test "OutcomeAwaited: a resume whose outcome was passed over does not wait for it", %{db: db} do
    {id, start} = resumed(db)
    passed(db, %{kind: "done", order: Map.put(start, :n, 3)})
    gone(db)
    assert %{state: "over"} = read(db, id)
    # The new run may have begun, so the earlier end counts no more.
    assert %{ended: nil, again: nil} = Starts.get(db, id)
  end

  test "OutcomeAwaited: a resume on a host that lost its store does not wait for it", %{db: db} do
    {id, start} = resumed(db)

    {:ok, _, _} =
      Store.transaction(db, fn -> HostSeats.lost(db, "mac", [Map.put(start, :n, 3)]) end)

    {:ok, _} = HostSeats.word(db, id)
    assert %{ended: nil, again: nil} = Starts.get(db, id)
  end

  test "a start whose head was passed over waits for a person, also when it is over", %{db: db} do
    {id, start} = ordered(db)
    outcome(db, start, "done")
    runs(db, %{})
    {:ok, [ends]} = stop(db, id)
    outcome(db, ends, "done")
    # The head can still come.
    assert HostSeats.unsure(db) == []
    assert HostSeats.word(db, id) == {:refused, :not_unsure}
    passed(db, %{kind: "head", body: %{"run" => "5f:7:1"}})
    assert HostSeats.unsure(db) == []

    passed(db, %{kind: "head", body: %{"run" => "5f:1:1"}})
    assert [{%{id: ^id, state: "over"}, "no_head"}] = HostSeats.unsure(db)
    assert {:ok, %{state: "over"}} = HostSeats.word(db, id)
    assert HostSeats.unsure(db) == []
    {:ok, _} = Starts.fetched(db, id, @base, Starts.get(db, id))
    assert {:ok, _} = Starts.release(db, id)
    assert HostSeats.word(db, id) == {:refused, {:state, "over"}}
  end

  test "a store that is lost before a head was told leaves an end for a person to give", %{db: db} do
    {id, _start} = ordered(db)
    gone(db)
    {:ok, _, _} = Store.transaction(db, fn -> HostSeats.lost(db, "mac", []) end)
    # The start waits for its resume, whose head will come.
    assert HostSeats.unsure(db) == []
    assert %{state: "waiting", headless: true, lost: false} = HostSeats.get(db, id)
    {:ok, []} = stop(db, id)
    assert [{%{id: ^id}, "no_head"}] = HostSeats.unsure(db)
    assert {:ok, _} = HostSeats.word(db, id)
  end

  test "a refusal that was passed over leaves an end for a person to give", %{db: db} do
    {id, start} = resumed(db)
    passed(db, %{kind: "refused", order: Map.put(start, :n, 3)})
    {:ok, [ends]} = stop(db, id)
    outcome(db, ends, "refused", "no_session")
    assert [{%{id: ^id, state: "over"}, "no_head"}] = HostSeats.unsure(db)
    assert {:ok, _} = HostSeats.word(db, id)
  end

  test "a give-up of a start that is over frees its branch when no end was told", %{db: db} do
    {id, start} = ordered(db)
    outcome(db, start, "done")
    {:ok, [ends]} = stop(db, id)
    outcome(db, ends, "done")
    assert {:refused, {:held, _}} = ask(db, want("a"))
    assert write(db, &HostSeats.give_up(&1, id)) == {:ok, []}
    refute holds?(db, id)
    assert %{fence: 2} = Hosts.agent(db, "mac", "a")
    assert write(db, &HostSeats.give_up(&1, id)) == {:ok, []}
    assert {:ok, %{fence: 3}} = ask(db, want("a"))
  end

  @b String.duplicate("b", 40)
  @c String.duplicate("c", 40)

  defp head(db, n, body),
    do: {:ok, [], _} = fact(db, "head", nil, Map.put(body, "run", "5f:#{n}:1"))

  test "the branches that no start holds are those of a project's newest head", %{db: db} do
    {_, start} = ordered(db)
    other = asked(db, "b")
    {:ok, [beside]} = order(db, other, %{@at | cap: 2})
    # A branch that another host's start holds is not held on this one.
    asked(db, "c", host: "box")
    began(db, start, 1)
    runs(db, %{})
    tip = String.duplicate("b", 40)
    told = [["fix/b", tip], ["spare", tip], ["fix/c", tip]]
    assert HostSeats.unheld(db) == []

    head(db, 1, %{"commit" => tip, "branches" => told, "more" => 3})
    assert [%{host: "mac", project: "app", more: 3, at: at} = one] = HostSeats.unheld(db)
    assert is_integer(at)
    assert one.branches == [{"spare", tip}, {"fix/c", tip}]

    # The node says the whole list each time, and a late head says none.
    head(db, 1, %{"commit" => tip, "branches" => [["fix/b", tip]], "more" => 0})
    assert HostSeats.unheld(db) == []

    head(db, 1, %{"commit" => tip, "branches" => [["old", tip]], "more" => 0})
    assert [%{branches: [{"old", ^tip}]}] = HostSeats.unheld(db)

    # Another agent of the project ends later, so its list is the newer one.
    {:ok, [], _} = fact(db, "done", Map.put(beside, :n, 2), %{"reason" => nil}, agent: "b")
    {:ok, [], _} = fact(db, "agent", nil, %{"status" => "running", "run" => "5f:2:1"}, agent: "b")
    body = %{"run" => "5f:2:1", "commit" => tip, "branches" => [["fix/a", tip], ["new", tip]]}
    {:ok, [], _} = fact(db, "head", nil, body, agent: "b")
    assert [%{branches: [{"new", ^tip}], more: 0}] = HostSeats.unheld(db)

    {:ok, [], _} = fact(db, "head", nil, %{body | "branches" => []}, agent: "b")
    assert HostSeats.unheld(db) == []
    {:ok, [], _} = fact(db, "head", nil, body, agent: "b")

    # A start that no longer holds its branch leaves it to a person.
    Store.query(db, "UPDATE host_starts SET holds = 0 WHERE agent = 'a'", [])
    assert [%{branches: [{"fix/a", _}, {"new", _}]}] = HostSeats.unheld(db)

    row = [host: "mac", who: "sam", at: 1, closes: "{}"]
    Store.insert(db, "host_removals", row)
    assert HostSeats.unheld(db) == []
  end

  # The outcome of the start that is order `n`.
  defp began(db, start, n),
    do: {:ok, [], _} = fact(db, "done", Map.put(start, :n, n), %{"reason" => nil})

  # Order 4 began a run, which told its session and is gone.
  defp ran(db) do
    {id, start} = ordered(db)
    began(db, start, 4)
    runs(db, %{"run" => "5f:4:1", "session" => "s1"})
    gone(db)
    id
  end

  defp resume(db, id) do
    marked(db, id)
    {:ok, [start]} = order(db, id, Map.put(@at, :first, %{"uuid" => "m-on", "text" => "Go on."}))
    start
  end

  test "AnyRun: a head is the end of the run it names, and of no later one", %{db: db} do
    id = ran(db)
    head(db, 4, %{"commit" => @b})
    assert %{ended: @b} = Starts.get(db, id)
    resume = resume(db, id)
    began(db, resume, 6)
    # The node's words of one agent come in turn, but nothing here relies on it.
    head(db, 4, %{"commit" => @b})
    assert %{ended: nil} = Starts.get(db, id)
    head(db, 6, %{"commit" => @c})
    assert %{ended: @c} = Starts.get(db, id)
  end

  test "the head of a start that was given up is its end, while a newer one of the name runs",
       c do
    {old, start} = ordered(c.db)
    began(c.db, start, 1)
    {:ok, [ends]} = write(c.db, &HostSeats.give_up(&1, old))
    outcome(c.db, ends, "done")
    {:ok, new} = ask(c.db, put_in(want("a"), [:work, "first", "uuid"], "m-new"))
    {:ok, [_]} = order(c.db, new.id)
    head(c.db, 1, %{"commit" => @b})
    assert %{ended: @b, given: true} = Starts.get(c.db, old)
    assert %{ended: nil} = Starts.get(c.db, new.id)
  end

  test "a head with another commit than the end is logged with both, and changes nothing", %{
    db: db
  } do
    {id, start} = ordered(db)
    began(db, start, 1)
    head(db, 1, %{"commit" => @b})
    log = CodingAgentFramework.TestLog.capture_log(fn -> head(db, 1, %{"commit" => @c}) end)
    assert log =~ @b and log =~ @c
    assert %{ended: @b} = Starts.get(db, id)
  end

  test "a head that will never come leaves the end to a person, one that is late does not", %{
    db: db
  } do
    {id, start} = ordered(db)
    began(db, start, 1)
    {:ok, [ends]} = stop(db, id)
    outcome(db, ends, "done")
    head(db, 1, %{"held" => [%{"pid" => 7}], "since" => 1})
    assert HostSeats.unsure(db) == []
    head(db, 1, %{"reason" => "no_branch", "final" => true})
    assert [{%{id: ^id}, "no_head"}] = HostSeats.unsure(db)
  end

  test "a first start that was refused with no run ends at its base, given up or not", %{db: db} do
    {id, start} = ordered(db)
    outcome(db, start, "refused", ~s(["no_login"]))
    assert %{ended: @base, got: @base} = Starts.get(db, id)
    assert {:ok, _} = Starts.release(db, id)

    {:ok, two} = ask(db, want("a"))
    {:ok, [start]} = order(db, two.id)
    {:ok, [ends]} = write(db, &HostSeats.give_up(&1, two.id))
    outcome(db, start, "refused", ~s(["ended"]), fence: 2)
    outcome(db, ends, "done", nil, fence: 2)
    assert %{ended: @base, given: true} = Starts.get(db, two.id)
    assert {:ok, %{removal: "asked"}} = Starts.removing(db, two.id)
  end

  test "a later start that was refused in the same tree leaves the end to the last run", %{db: db} do
    id = ran(db)
    outcome(db, resume(db, id), "refused", ~s(["no_login"]))
    assert %{state: "over"} = read(db, id)
    assert %{ended: nil} = Starts.get(db, id)
    head(db, 4, %{"commit" => @b})
    assert %{ended: @b} = Starts.get(db, id)
  end

  defp signs(db), do: for(s <- Symptoms.read(db), do: {s.kind, s.target, s.evidence.why})

  # The table as the first release with agents on hosts made it.
  @before """
  CREATE TABLE IF NOT EXISTS host_seats (id INTEGER PRIMARY KEY, host TEXT NOT NULL,
    agent TEXT NOT NULL, project TEXT NOT NULL, branch TEXT NOT NULL, parent TEXT NOT NULL,
    state TEXT NOT NULL, reason TEXT, since INTEGER, seat INTEGER NOT NULL DEFAULT 0,
    fence INTEGER NOT NULL, ending TEXT, doubt TEXT, prepared INTEGER NOT NULL DEFAULT 0,
    resumed INTEGER NOT NULL DEFAULT 0, lost INTEGER NOT NULL DEFAULT 0,
    headless INTEGER NOT NULL DEFAULT 0, run_n INTEGER,
    asked TEXT NOT NULL DEFAULT '0:-:0', stuck TEXT, stuck_since INTEGER,
    doubted INTEGER, held TEXT, seen INTEGER NOT NULL DEFAULT 0,
    noted INTEGER NOT NULL DEFAULT 0, clears INTEGER, tried TEXT, cleared INTEGER,
    here INTEGER NOT NULL DEFAULT 0, skipped INTEGER NOT NULL DEFAULT 0,
    began INTEGER,
    body TEXT NOT NULL, at INTEGER NOT NULL);
  """

  test "a store of an older build gains the column of the commands, and keeps its rows" do
    path = Path.join(test_dir(), "old.db")
    {:ok, old} = Store.open(path, @before)

    row = [host: "mac", agent: "a", project: "app", branch: "fix/one", parent: "main"]
    row = row ++ [state: "ordered", ending: "own", fence: 1, body: "{}", at: 1]
    Store.upsert(old, "host_seats", [id: 7] ++ row)

    {:ok, db} = HostSeats.open(path)
    assert %{agent: "a", ending: "own", busy: nil} = HostSeats.get(db, 7)
    assert HostSeats.busy(db) == []
    # Its end was ordered before, so the refusal has nothing to count from.
    assert HostSeats.Busy.refused(nil, %{"cause" => "login"}, 5) == nil
  end

  test "a look that changes nothing in the column takes no write lock" do
    path = Path.join(test_dir(), "looks.db")
    {:ok, db} = HostSeats.open(path)
    {:ok, other} = HostSeats.open(path)
    row = [host: "mac", agent: "a", project: "app", branch: "fix/one", parent: "main"]
    row = row ++ [state: "ordered", fence: 1, body: "{}", at: 1]
    Store.upsert(db, "host_seats", [id: 7] ++ row)

    Store.query(other, "BEGIN IMMEDIATE", [])
    assert HostSeats.Busy.at(db, 7, nil) == :ok
    Store.query(other, "ROLLBACK", [])
  end

  test "each start that waits for a person is a symptom, until it is settled", %{db: db} do
    {id, start} = ordered(db)
    began(db, start, 1)
    assert signs(db) == []
    passed(db, %{kind: "gone"})
    assert signs(db) == [{"host_unsure", "a", ["passed", "gone"]}]
    [%{state: state}] = Symptoms.read(db)
    assert [%{state: ^state}] = Symptoms.read(db)
    {:ok, _} = HostSeats.word(db, id)
    # The fetch after the word is still to come.
    assert signs(db) == []
    {:ok, _} = Starts.fetched(db, id, :lost)
    {:ok, _} = HostSeats.fetched(db, id, "-", {:lost, {:no_branch, "fix/a"}})
    assert signs(db) == [{"host_work", "a", ["lost", ["no_branch", "fix/a"]]}]
    {:ok, _} = HostSeats.stuck(db, id, nil)
    assert signs(db) == []
  end

  test "a store that was lost is a symptom of its own, and names the commits that are known", c do
    {id, start} = ordered(c.db)
    began(c.db, start, 1)
    {:ok, _} = Starts.fetched(c.db, id, @b)
    {:ok, _, _} = Store.transaction(c.db, fn -> HostSeats.lost(c.db, "mac", []) end)
    assert [%{kind: "host_unsure", evidence: evidence}] = Symptoms.read(c.db)
    assert %{why: "store_lost", host: "mac", base: @base, told: nil, fetched: @b} = evidence
  end

  test "a branch that is lost while its agent runs, or a step that failed, is no symptom", %{
    db: db
  } do
    {id, start} = ordered(db)
    began(db, start, 1)
    {:ok, _} = HostSeats.stuck(db, id, {:lost, {:no_branch, "fix/a"}})
    assert signs(db) == []
    {:ok, [ends]} = stop(db, id)
    outcome(db, ends, "done")
    # Its head is still to come, and its fetch.
    assert signs(db) == []
    head(db, 1, %{"commit" => @b})
    assert [{"host_work", "a", ["lost", _]}] = signs(db)
    {:ok, _} = HostSeats.stuck(db, id, {:fetch, :unknown, :timeout})
    assert signs(db) == []
  end

  test "a head that is late is a symptom until it comes, or never will", %{db: db} do
    {_id, start} = ordered(db)
    began(db, start, 1)
    {:ok, [ends]} = stop(db, 1)
    outcome(db, ends, "done")
    head(db, 1, %{"reason" => "timeout", "since" => 7})
    assert signs(db) == [{"host_head_held", "a", %{"reason" => "timeout", "since" => 7}}]
    head(db, 1, %{"reason" => "no_branch", "final" => true})
    assert signs(db) == [{"host_no_head", "a", "no_head"}]
  end

  test "a tree that is gone is a symptom until a person read it", %{db: db} do
    id = ran(db)
    none = fn _cue -> :ok end
    assert HostSeats.Acts.seen(db, id, none) == {:refused, :not_shown}
    {:ok, _} = HostSeats.tree_gone(db, id)
    assert {:ok, %{seen: true}} = HostSeats.Acts.seen(db, id, none)
    assert signs(db) == []
    assert HostSeats.Acts.seen(db, id, none) == {:refused, :not_shown}
  end

  test "a tree that is gone is a symptom until a later start has the name or the branch", %{
    db: db
  } do
    id = ran(db)
    {:ok, _} = HostSeats.tree_gone(db, id)
    assert signs(db) == [{"host_tree_gone", "a", "tree_gone"}]
    {:ok, _} = ask(db, want("b"))
    assert [_] = signs(db)
    {:ok, _} = ask(db, want("a", branch: "fix/two"))
    assert signs(db) == []
  end

  test "a give-up of a start that is over with an end changes nothing", %{db: db} do
    {id, _start} = ordered(db)
    {:ok, [ends]} = stop(db, id)
    outcome(db, ends, "done")
    {:ok, _} = Store.transaction(db, fn -> Starts.told(db, id, @base) end)
    assert write(db, &HostSeats.give_up(&1, id)) == {:ok, []}
    assert %{given: false, holds: true} = Starts.get(db, id)
    assert %{fence: 1} = Hosts.agent(db, "mac", "a")
  end

  test "a process that died before it told a session is started, not resumed", %{db: db} do
    {id, start} = ordered(db)
    outcome(db, start, "unknown")
    gone(db)
    marked(db, id)
    assert {:ok, [^start]} = order(db, id)
  end

  test "a start that the node refused is over, or waits again for its commit", %{db: db} do
    {id, start} = ordered(db)
    outcome(db, start, "refused", ~s(["commit","c0"]))
    assert read(db, id) == %{state: "waiting", seat: true, reason: ~s(["commit","c0"])}
    assert {:ok, [start]} = order(db, id)
    outcome(db, start, "refused", "logged_out")
    assert read(db, id) == %{state: "over", seat: false, reason: "logged_out"}
    # A worktree was made for it.
    assert [%{id: ^id}] = HostSeats.owed(db)
  end

  test "SeatCovers: a lost store frees no seat, but a person's word does", %{db: db} do
    {id, start} = ordered(db)
    assert HostSeats.word(db, id) == {:refused, :not_unsure}
    open = [Map.put(start, :n, 1)]
    {:ok, ends, _} = Store.transaction(db, fn -> HostSeats.lost(db, "mac", open) end)
    assert [%{kind: "end", agent: "a"}] = ends
    assert [{%{id: ^id, lost: true}, "store_lost"}] = HostSeats.unsure(db)

    # The new store knows nothing of it, whatever it says.
    outcome(db, %{start | kind: "end"}, "refused", "no_session")
    gone(db)
    assert %{state: "ordered", seat: true} = read(db, id)
    assert stop(db, id) == {:ok, []}
    assert {:ok, %{state: "over", seat: false, reason: "word"}} = HostSeats.word(db, id)
    assert HostSeats.unsure(db) == []
    # The next fetch gives its end.
    assert %{awaits: true} = Starts.get(db, id)
    assert HostSeats.word(db, id) == {:refused, :not_unsure}
  end

  test "an end that its node gave up on waits for a person", %{db: db} do
    {id, _start} = ordered(db)
    {:ok, [ends]} = stop(db, id)
    outcome(db, ends, "unknown", "deadline")
    assert HostSeats.unsure(db) == []
    left = left(db, id)
    assert [{%{id: ^id, seat: true}, ^left}] = HostSeats.unsure(db)
    assert {:ok, %{state: "over"}} = HostSeats.word(db, id)
  end

  test "an end that its node gave up on, then a process that is gone, frees the seat", %{db: db} do
    {id, start} = ordered(db)
    outcome(db, start, "done")
    {:ok, [ends]} = stop(db, id)
    outcome(db, ends, "unknown", "deadline")
    assert left(db, id) == ~s(["left",3,"not_dead"])
    # Another end has tries of its own, and the node's last word is the one that is shown.
    assert left(db, id, "read_failed") == ~s(["left",3,"read_failed"])
    assert %{state: "ordered", seat: true} = HostSeats.get(db, id)
    gone(db)
    assert %{state: "over", seat: false} = HostSeats.get(db, id)
    assert HostSeats.unsure(db) == []
  end

  # The node's `left` fact, with the body that `Recoveries.Ends` gives it. Answers the row's doubt.
  defp left(db, id, reason \\ "not_dead") do
    %{agent: agent, fence: fence} = HostSeats.get(db, id)
    body = %{"run" => "5f:1:#{fence}", "pid" => 4711, "start" => "Sat Dec 26 09:00:00 2026"}
    body = Map.merge(body, %{"tries" => 3, "reason" => reason})
    {:ok, [], _} = fact(db, "left", nil, body, agent: agent, fence: fence)
    HostSeats.get(db, id).doubt
  end

  defp passed(db, fact) do
    fact = Map.merge(%{n: 1, agent: "a", fence: 1, body: %{}, order: nil}, fact)
    {:ok, [], _, _} = Store.transaction(db, fn -> HostSeats.passed(db, "mac", fact) end)
  end

  defp given_up(db) do
    {id, start} = ordered(db)
    {:ok, [ends]} = write(db, &HostSeats.give_up(&1, id))
    {id, start, ends}
  end

  # `ask/3` refuses a second start of a name on a host it is still on. The rows keep apart anyway.
  defp second(db) do
    assert ask(db, want("a")) == {:refused, {:still_there, "mac"}}
    {:ok, row} = ask(db, want("a", host: "box"))
    Store.update(db, "host_seats", row.id, host: "mac")
    {:ok, [start]} = order(db, row.id, %{@at | cap: 2})
    {row.id, start}
  end

  test "a doubt of a start that was given up outlives the end of a newer one", %{db: db} do
    {old, _start, ends} = given_up(db)
    outcome(db, ends, "unknown", "deadline")
    left = left(db, old)
    {new, start} = second(db)
    outcome(db, start, "done", nil, fence: 3)
    {:ok, [ends]} = stop(db, new)
    outcome(db, ends, "done", nil, fence: 3)
    assert %{state: "over", seat: false} = read(db, new)
    assert [{%{id: ^old, seat: true, state: "given_up"}, ^left}] = HostSeats.unsure(db)
    assert {:ok, %{seat: false}} = HostSeats.word(db, old)
  end

  test "a doubt of one start frees no seat of another of its name", %{db: db} do
    {old, _start, _ends} = given_up(db)
    {new, start} = second(db)
    outcome(db, start, "done", nil, fence: 3)
    {:ok, [ends]} = stop(db, new)
    outcome(db, ends, "unknown", "deadline", fence: 3)
    passed(db, %{kind: "turn", fence: 3})
    assert HostSeats.word(db, old) == {:refused, :not_unsure}
    assert [{%{id: ^new}, ~s(["passed","turn"])}] = HostSeats.unsure(db)
    assert {:ok, _} = HostSeats.word(db, new)
    assert %{seat: true} = read(db, old)
  end

  test "a fact passed over leaves a doubt, also of a start that was given up", %{db: db} do
    {id, _start, ends} = given_up(db)
    passed(db, %{kind: "done", order: Map.put(ends, :n, 2)})
    assert [{%{id: ^id}, ~s(["passed","end"])}] = HostSeats.unsure(db)
    # The node told its one word on that end.
    runs(db, %{})
    assert [_] = HostSeats.unsure(db)
    assert {:ok, %{seat: false}} = HostSeats.word(db, id)
    assert {:ok, _} = ask(db, want("a"))
  end

  test "a later word of the node on the agent ends a doubt, but not that of its gone", %{db: db} do
    {id, start} = ordered(db)
    passed(db, %{kind: "done", order: Map.put(start, :n, 1)})
    assert [{_, ~s(["passed","start"])}] = HostSeats.unsure(db)
    runs(db, %{})
    assert HostSeats.unsure(db) == []
    assert HostSeats.word(db, id) == {:refused, :not_unsure}
    passed(db, %{kind: "gone"})
    runs(db, %{"status" => "stopped"})
    assert [{_, ~s(["passed","gone"])}] = HostSeats.unsure(db)
    passed(db, %{kind: "late", body: %{"message" => "m"}})
    assert [{_, ~s(["passed","gone"])}] = HostSeats.unsure(db)
  end

  test "a give-up lets the agent go on elsewhere, and keeps the seat", %{db: db} do
    {id, start} = ordered(db)

    assert {:ok, [%{kind: "end", fence: 1, body: %{"how" => "now"}} = ends]} =
             write(db, &HostSeats.give_up(&1, id))

    assert %{state: "given_up", seat: true} = read(db, id)
    # The mail settles what was on its way there by this fence.
    assert %{fence: 2} = Hosts.agent(db, "mac", "a")
    assert HostSeats.home(db, "a") == {:unknown, :given_up}
    refute holds?(db, id)
    assert write(db, &HostSeats.give_up(&1, id)) == {:ok, []}

    # The same name and branch, on another host.
    assert {:ok, %{fence: 3} = new} = ask(db, want("a", host: "box"))
    {:ok, [_]} = order(db, new.id)
    assert HostSeats.home(db, "a") == {:host, "box", 3}
    assert {:refused, {:waits, {:cap, 1, ["a"]}}} = order(db, asked(db, "b"))

    outcome(db, start, "refused", "given_up")
    outcome(db, ends, "refused", "no_session")
    assert %{state: "over", seat: false} = read(db, id)
    assert %{state: "ordered", seat: true} = read(db, new.id)
    assert HostSeats.home(db, "a") == {:host, "box", 3}
  end

  test "a give-up of a start that waits is over at once", %{db: db} do
    id = asked(db, "a")
    {:ok, _} = HostSeats.prepare(db, id)
    assert write(db, &HostSeats.give_up(&1, id)) == {:ok, []}
    assert read(db, id) == %{state: "over", seat: false, reason: "given_up"}
    refute holds?(db, id)
    assert Hosts.agent(db, "mac", "a") == nil
  end

  test "rule 7: after an end that was left or refused one more goes out, and its doubt goes", %{
    db: db
  } do
    {id, start} = ordered(db)
    began(db, start, 1)
    {:ok, [ends]} = stop(db, id, :after_messages)
    outcome(db, ends, "unknown", "not_dead")
    # The node goes on ending it.
    assert stop(db, id, :after_messages) == {:ok, []}

    left(db, id)
    assert HostSeats.back?(HostSeats.get(db, id))
    assert {:ok, [%{kind: "end"} = again]} = stop(db, id, :after_messages)
    assert %{doubt: nil, ending: "after_messages", seat: true} = HostSeats.get(db, id)
    assert stop(db, id, :after_messages) == {:ok, []}

    outcome(db, again, "refused", "store")
    assert {:ok, [_]} = stop(db, id, :after_messages)
    left(db, id)
    # A stronger one takes the doubt away too.
    assert {:ok, [now]} = stop(db, id)
    assert %{doubt: nil, ending: "now"} = HostSeats.get(db, id)

    # A person passed over what became of the end, then of the start.
    Store.update(db, "host_seats", id, doubt: ~s(["passed","end"]))
    assert {:ok, [_]} = stop(db, id)
    Store.update(db, "host_seats", id, doubt: ~s(["passed","start"]))
    assert stop(db, id) == {:ok, []}
    outcome(db, now, "done")
    assert %{state: "over", seat: false} = read(db, id)
  end

  test "a give-up of a resume that waits leaves its end, and its branch can be released", %{
    db: db
  } do
    {id, _start} = ordered(db)
    gone(db)
    commit = String.duplicate("b", 40)
    {:ok, _} = Store.transaction(db, fn -> Starts.told(db, id, commit) end)
    {:ok, _} = Starts.fetched(db, id, commit)
    marked(db, id)
    assert write(db, &HostSeats.give_up(&1, id)) == {:ok, []}
    assert [%{id: ^id, state: "over"}] = HostSeats.owed(db)
    assert {:ok, _} = Starts.release(db, id)
  end
end
