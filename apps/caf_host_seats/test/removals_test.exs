defmodule CodingAgentFramework.HostSeats.RemovalsTest do
  # A person removes a host: `HostSeat.tla`, rule 9, and `HostGit.tla`, rule 12. The link is a real one,
  # and its host is never heard. `link_removed_test.exs` has what a node on the other side sees of it.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{HostSeats, Link, Store}
  alias CodingAgentFramework.HostGit.Starts
  alias CodingAgentFramework.HostSeats.{Acts, Removals, Symptoms}
  alias CodingAgentFramework.Sessions.Hosts

  @base String.duplicate("a", 40)
  @told String.duplicate("b", 40)
  @other String.duplicate("c", 40)

  setup do
    path = Path.join(test_dir(), "seats.db")
    {:ok, db} = HostSeats.open(path)
    test = self()
    none = fn _, _ -> {:ok, [], []} end
    calls = [apply: none, lost: none, passed: none, notify: &send(test, {:link, &1})]
    opts = [host: "mac", path: path, commit: "c1"] ++ calls
    link = start_supervised!(%{id: :link, start: {Link, :start_link, [opts]}})
    %{db: db, link: link}
  end

  defp ask(c, agent, more \\ []) do
    work = %{
      "account" => "work",
      "model" => "opus",
      "permission_mode" => "auto",
      "viewer" => [200, 50],
      "first" => %{"uuid" => "m-" <> agent, "text" => "The brief."}
    }

    ask = %{project: "app", agent: agent, branch: "fix/" <> agent, host: "mac", base: @base}
    ask = Map.merge(Map.merge(ask, %{parent: "main", work: work}), Map.new(more))
    HostSeats.ask(c.db, ask, cap: 9, taken: fn _, _ -> false end, holding: fn _, _ -> [] end)
  end

  defp asked(c, agent) do
    {:ok, row} = ask(c, agent)
    row.id
  end

  defp ordered(c, agent) do
    id = asked(c, agent)
    at = %{cap: 9, node: "c1", commit: "c1"}
    {:ok, [n]} = Link.write(c.link, &HostSeats.order(&1, id, at))
    {id, n}
  end

  # A start whose order was carried out.
  defp runs(c, agent) do
    {id, n} = ordered(c, agent)
    Store.query(c.db, "UPDATE link_orders SET outcome = 'done' WHERE n = ?1", [n])
    fact(c, agent, "done", %{"reason" => nil}, %{n: n, agent: agent, kind: "start", fence: 1})
    {id, n}
  end

  # A start that is over, with the end that its host told.
  defp over(c, agent) do
    {id, n} = runs(c, agent)
    fact(c, agent, "head", %{"run" => "5f:#{n}:1", "commit" => @told})
    fact(c, agent, "done", %{"reason" => nil}, %{n: 99, agent: agent, kind: "end", fence: 1})
    assert %{state: "over"} = HostSeats.get(c.db, id)
    id
  end

  defp fact(c, agent, kind, body, order \\ nil) do
    fact = %{n: 1, agent: agent, kind: kind, fence: 1, body: body, order: order}

    {:ok, [], _} =
      Store.transaction(c.db, fn -> HostSeats.apply_fact(c.db, "ws", "mac", fact) end)
  end

  defp remove(c) do
    {:ok, closes} = Removals.shown(c.db, c.link, "mac")

    assert {:ok, ^closes} =
             Removals.remove(c.link, "mac",
               counts: counts(closes),
               who: "sam",
               calls: fn _, _ -> [] end
             )

    closes
  end

  defp counts(closes), do: Map.new(closes, fn {kind, items} -> {kind, length(items)} end)
  defp noted(c), do: for(%{noted: noted} <- Removals.list(c.db), row <- noted, do: row.agent)

  # The symptoms by the start.
  defp signs(c), do: for(s <- Symptoms.read(c.db), do: {s.evidence.start, s.kind, s.evidence.why})

  test "an open answer to a call or to a run is closed too, and the calls end in the same commit",
       c do
    answer = %{agent: "a", kind: "answer", fence: 1, body: %{"call" => "c1", "outcome" => %{}}}
    run = %{answer | kind: "run", body: %{"run" => "r1", "line" => "granted 7"}}
    {:ok, [1, 2]} = Link.write(c.link, fn _ -> [answer, run] end)
    {:ok, closes} = Removals.shown(c.db, c.link, "mac")
    test = self()

    # The removal is not yet to be seen from outside.
    calls = fn _db, host ->
      send(test, {:calls, host, Removals.at(c.db, host)})
      [%{topic: "host_calls:" <> host}]
    end

    opts = [counts: counts(closes), who: "sam", calls: calls]

    assert {:ok, %{orders: [%{kind: "answer"}, %{kind: "run"}]}} =
             Removals.remove(c.link, "mac", opts)

    assert_received {:calls, "mac", nil}
    assert_receive {:link, {:cue, %{topic: "host_calls:mac"}}}, scaled(5_000)
  end

  test "the person gives back what they were shown, and is refused when it has changed", c do
    {a, 1} = ordered(c, "a")
    {:ok, old} = Removals.shown(c.db, c.link, "mac")
    b = asked(c, "b")

    assert {:refused, {:changed, now}} =
             Removals.remove(c.link, "mac",
               counts: counts(old),
               who: "sam",
               calls: fn _, _ -> [] end
             )

    assert now == %{
             starts: [
               %{id: a, agent: "a", state: "ordered"},
               %{id: b, agent: "b", state: "waiting"}
             ],
             seats: ["a"],
             orders: [%{n: 1, agent: "a", kind: "start"}]
           }

    assert %{state: "ordered", noted: false} = HostSeats.get(c.db, a)
    assert {:ok, [%{n: 1}]} = Link.open_orders(c.link)
    assert Removals.list(c.db) == []

    assert remove(c) == now
    assert_received {:link, {:cue, %{topic: "host_agents:mac", ids: ["a", "b"]}}}
    assert [%{host: "mac", who: "sam", noted: [%{id: ^a, agent: "a"}]}] = Removals.list(c.db)

    assert Removals.remove(c.link, "mac",
             counts: counts(now),
             who: "sam",
             calls: fn _, _ -> [] end
           ) ==
             {:refused, :removed}
  end

  test "an order with no word from the host may run there: its agent is noted, its branch held",
       c do
    {id, _} = ordered(c, "a")
    remove(c)
    assert %{state: "over", reason: "removed", seat: false, noted: true} = HostSeats.get(c.db, id)
    assert [%{word: "unknown", reason: "removed"}] = Hosts.words(c.db, "m-a")
    assert %{ended: nil, holds: true} = Starts.get(c.db, id)
    assert signs(c) == [{id, "host_no_head", "no_head"}]
    assert [%{evidence: %{removed: true}}] = Symptoms.read(c.db)
    # Nobody can look there for the instance, so a word would wait for a fetch that never comes.
    assert HostSeats.word(c.db, id) == {:refused, {:removed, "mac"}}

    assert Removals.give_up(c.db, id) == {:ok, %{told: nil, fetched: nil}}
    assert %{holds: false, given: true} = Starts.get(c.db, id)
    assert signs(c) == []
    assert noted(c) == ["a"]
  end

  test "a start that never ran there loses nothing, and its branch is free", c do
    unsent = asked(c, "a")
    sent = asked(c, "b")
    {:ok, _} = HostSeats.prepare(c.db, sent)
    remove(c)
    assert %{state: "over", noted: false} = HostSeats.get(c.db, unsent)
    assert %{holds: false} = Starts.get(c.db, unsent)
    # Its worktree may be there, and it began at a commit that is here.
    assert {:release, %{ended: @base}} = HostSeats.due(c.db, sent)
    {:ok, _} = Starts.release(c.db, sent)
    assert HostSeats.due(c.db, sent) == nil
    assert {signs(c), noted(c)} == {[], []}
  end

  test "a commit that is only on the removed host holds its branch until a person gives it up",
       c do
    id = over(c, "a")
    assert {:fetch, _, _} = HostSeats.due(c.db, id)
    remove(c)
    assert HostSeats.due(c.db, id) == nil
    assert signs(c) == [{id, "host_work", ["lost", "removed"]}]
    # A fetch that began before the removal, and fails after it, hides nothing.
    {:ok, _} = HostSeats.stuck(c.db, id, ["fetch", "unknown", "cut"])
    assert [%{evidence: %{told: @told}}] = Symptoms.read(c.db)
    assert {:refused, {:held, _}} = ask(c, "b", host: "box", branch: "fix/a")

    test = self()
    assert Acts.give_up(c.db, c.link, id, &send(test, &1)) == {:ok, %{told: @told, fetched: nil}}
    assert_received %{topic: "host_agents:mac", ids: ["a"]}
    assert signs(c) == []
    assert {:ok, _} = ask(c, "b", host: "box", branch: "fix/a")
    assert Removals.give_up(c.db, id) == {:refused, :not_held}
  end

  test "a give-up names both commits when another one than the told is here", c do
    id = over(c, "a")
    {:ok, _} = Starts.fetched(c.db, id, @other, Starts.get(c.db, id))
    remove(c)
    assert Removals.give_up(c.db, id) == {:ok, %{told: @told, fetched: @other}}
  end

  test "a host that is not removed is asked for the commit, so no give-up lets it go", c do
    id = over(c, "a")
    give_up = fn -> Acts.give_up(c.db, c.link, id, fn _ -> :ok end) end
    assert give_up.() == {:refused, :told}
    assert Removals.give_up(c.db, id) == {:refused, {:not_removed, "mac"}}
    assert %{holds: true, given: false} = Starts.get(c.db, id)
    # Once it is here, the branch goes free by itself.
    {:ok, _} = Starts.fetched(c.db, id, @told, Starts.get(c.db, id))
    assert give_up.() == {:ok, []}
    remove(c)
    assert Removals.give_up(c.db, id) == {:refused, :here}
    assert {:release, _} = HostSeats.due(c.db, id)
  end

  test "an agent that was lost before stays lost, and is noted too", c do
    # The word on its start was in the store that was lost.
    {id, _} = ordered(c, "a")
    {:ok, _, _} = Store.transaction(c.db, fn -> HostSeats.lost(c.db, "mac", []) end)
    remove(c)
    assert %{state: "over", lost: true, noted: true} = HostSeats.get(c.db, id)
    assert [%{noted: [%{agent: "a", lost: true}]}] = Removals.list(c.db)
    # It may have run, so its end is not where it began.
    assert %{ended: nil} = Starts.get(c.db, id)
  end

  test "an agent given up before is noted, and shows no more than that", c do
    {id, _} = runs(c, "a")
    {:ok, [_]} = Link.write(c.link, &HostSeats.give_up(&1, id))
    assert %{orders: [%{kind: "end"}]} = remove(c)
    assert %{state: "over", noted: true} = HostSeats.get(c.db, id)
    assert {signs(c), noted(c)} == {[], ["a"]}
  end

  test "what only the host could still settle is shown no more", c do
    # The host refused to remove its worktree.
    kept = over(c, "a")
    {:ok, _} = Starts.fetched(c.db, kept, @told, Starts.get(c.db, kept))
    {:ok, _} = Starts.release(c.db, kept)
    {:ok, _} = HostSeats.stuck(c.db, kept, {:kept, {:dirty, 1}})
    # Given up, with no end that anybody will tell.
    {given, _} = runs(c, "d")
    {:ok, [_]} = Link.write(c.link, &HostSeats.give_up(&1, given))
    fact(c, "d", "gone", %{"exited" => []})
    {:ok, _, _} = Store.transaction(c.db, fn -> HostSeats.lost(c.db, "mac", []) end)
    # Its last commit was late.
    {late, n} = runs(c, "b")
    fact(c, "b", "head", %{"run" => "5f:#{n}:1", "held" => [], "since" => 5})

    before = [{kept, "host_work", ["kept", ["dirty", 1]]}, {given, "host_no_head", "no_head"}]
    assert before -- signs(c) == []
    assert [%{id: ^late}] = HostSeats.held(c.db)
    remove(c)
    assert signs(c) == [{late, "host_no_head", "no_head"}]
  end

  test "the host takes no start, and what is noted for it holds no name", c do
    {id, _} = runs(c, "a")
    remove(c)
    assert ask(c, "b") == {:refused, {:removed, "mac"}}
    assert Link.write(c.link, fn _ -> [] end) == {:refused, :removed}
    none = fn _ -> :ok end
    assert Acts.ask_again(c.db, id, none) == {:refused, {:removed, "mac"}}
    choice = %{told: @told, fetched: @other, take: @other}
    assert Acts.choose(c.db, %{}, id, choice, notify: none) == {:refused, {:removed, "mac"}}

    assert {:ok, %{fence: 3}} = ask(c, "a", host: "box", branch: "fix/two")
    # A message to it is not written for the run that is over.
    assert %{fence: 2} = Hosts.agent(c.db, "mac", "a")
  end

  # The host is back: `LinkReturn.tla`. Answers the number of the first new end.
  defp back(c, ends, word \\ []) do
    forget_cues()
    [[last]] = Store.query(c.db, "SELECT count(*) FROM link_orders", [])
    assert Removals.take_back(c.link, "mac") == {:ok, %{ends: ends, word: word}}
    last + 1
  end

  defp forget_cues do
    receive do
      {:link, _} -> forget_cues()
    after
      0 -> :ok
    end
  end

  defp told_end(c, agent, n, kind, reason),
    do: fact(c, agent, kind, %{"reason" => reason}, order(agent, n))

  defp order(agent, n), do: %{n: n, agent: agent, kind: "end", fence: 2}
  defp cleared?(c, id), do: HostSeats.get(c.db, id).cleared != nil

  test "only the answer to the new end clears an agent, and until then the host takes no start",
       c do
    {id, 1} = runs(c, "a")
    # Its agent has no row here, so nobody is noted for it.
    message = %{agent: "z", kind: "message", fence: 1, body: %{"text" => "late"}}
    {:ok, [2]} = Link.write(c.link, fn _ -> [message] end)
    remove(c)
    assert 3 = back(c, ["a"])
    assert Removals.take_back(c.link, "mac") == {:refused, :not_removed}

    sql = "SELECT n, agent, kind, fence, body FROM link_orders ORDER BY n"
    now = ~s({"how":"now"})
    ends = [[1, "a", "end", 1, now], [2, "z", "end", 1, now], [3, "a", "end", 2, now]]
    assert Store.query(c.db, sql, []) == ends

    # What it tells of the time before.
    told_end(c, "a", 1, "done", nil)
    fact(c, "a", "gone", %{"exited" => []})
    fact(c, "a", "agent", %{"status" => "running", "run" => "5f:1:1"})
    assert %{state: "over", seat: false, cleared: nil} = HostSeats.get(c.db, id)
    assert ask(c, "b") == {:refused, {:returning, "mac", ["a"]}}
    assert HostSeats.word(c.db, id) == {:refused, :not_unsure}
    assert signs(c) == []

    told_end(c, "a", 3, "done", nil)
    assert cleared?(c, id)
    assert {:ok, %{host: "mac"}} = ask(c, "b")
  end

  test "a restart after the return changes nothing of it", c do
    {id, _} = runs(c, "a")
    remove(c)
    n = back(c, ["a"])
    :ok = stop_supervised(:link)
    none = fn _, _ -> {:ok, [], []} end
    [[_, _, path]] = Store.query(c.db, "PRAGMA database_list", [])
    opts = [host: "mac", path: path, commit: "c1", apply: none, lost: none, passed: none]
    link = start_supervised!(%{id: :link, start: {Link, :start_link, [opts]}})
    assert {:ok, %{state: :down, written: ^n, said: 0}} = Link.status(link)
    assert {:ok, [%{n: ^n, kind: "end", agent: "a"}]} = Link.open_orders(link)
    assert ask(c, "b") == {:refused, {:returning, "mac", ["a"]}}
    told_end(c, "a", n, "done", nil)
    assert cleared?(c, id)
  end

  test "the work of an agent comes in after the return, and the list tells its end", c do
    {id, n} = runs(c, "a")
    remove(c)
    :ok = Removals.close(c.db, "mac")
    clears = back(c, ["a"])
    fact(c, "a", "head", %{"run" => "5f:#{n}:1", "commit" => @told})
    assert [%{returned: at, noted: [row]}] = Removals.list(c.db)
    assert is_integer(at)
    assert %{id: ^id, agent: "a", cleared: nil, told: @told, fetched: nil} = row
    assert {:fetch, _, _} = HostSeats.due(c.db, id)
    {:ok, _} = Starts.fetched(c.db, id, @told, Starts.get(c.db, id))
    assert {:release, _} = HostSeats.due(c.db, id)
    {:ok, _} = Starts.release(c.db, id)
    # The agent may still run in its worktree.
    assert HostSeats.due(c.db, id) == nil
    told_end(c, "a", clears, "done", nil)
    assert {:remove, _} = HostSeats.due(c.db, id)
    assert [%{noted: [%{cleared: at, fetched: @told}]}] = Removals.list(c.db)
    assert is_integer(at)
  end

  test "after an unknown end the agent is cleared by the word that it is gone", c do
    {id, run} = runs(c, "a")
    remove(c)
    n = back(c, ["a"])
    assert_received {:link, {:cue, %{topic: "host_agents:mac", ids: ["a"]}}}
    told_end(c, "a", n, "unknown", "deadline")
    assert %{tried: "unknown", cleared: nil} = HostSeats.get(c.db, id)
    # Its branch is not there. That is for a person once it no longer runs.
    none = %{"run" => "5f:#{run}:1", "reason" => "no_branch", "final" => true}
    fact(c, "a", "head", none)
    assert signs(c) == []
    assert HostSeats.word(c.db, id) == {:refused, :not_unsure}
    fact(c, "a", "gone", %{"exited" => []})
    assert cleared?(c, id)
    assert signs(c) == [{id, "host_no_head", "no_head"}]
  end

  test "one that the host could not end waits for a person's word", c do
    {id, _} = runs(c, "a")
    remove(c)
    n = back(c, ["a"])
    told_end(c, "a", n, "unknown", "deadline")
    fact(c, "a", "left", %{"tries" => 3, "reason" => "not_dead"})
    assert signs(c) == [{id, "host_unsure", ["left", 3, "not_dead"]}]
    assert {:ok, %{cleared: at}} = HostSeats.word(c.db, id)
    assert is_integer(at)
    # Its end comes from the next fetch.
    assert %{ended: nil, awaits: true} = Starts.get(c.db, id)
  end

  test "a new end that the host refuses is told with its reason, and a person's word clears", c do
    {id, _} = runs(c, "a")
    remove(c)
    n = back(c, ["a"])
    why = ~s(["not_delegate","main"])
    told_end(c, "a", n, "refused", why)
    refute cleared?(c, id)
    assert signs(c) == [{id, "host_unsure", ["refused", why]}]
    assert ask(c, "b") == {:refused, {:returning, "mac", ["a"]}}
    assert {:ok, _} = HostSeats.word(c.db, id)
    assert cleared?(c, id)
    assert {:ok, _} = ask(c, "b")
  end

  test "one whose setup alone ran has no head to wait for once it is gone", c do
    {id, _} = ordered(c, "a")
    remove(c)
    n = back(c, ["a"])
    told_end(c, "a", n, "unknown", "deadline")
    fact(c, "a", "gone", %{"ran" => false, "exited" => []})
    assert cleared?(c, id)
    assert signs(c) == [{id, "host_no_head", "no_head"}]
  end

  test "an answer that was passed over proves nothing, and a person's word clears", c do
    {id, _} = runs(c, "a")
    remove(c)
    n = back(c, ["a"])
    fact = %{n: 9, agent: "a", kind: "done", fence: 2, body: %{}, order: order("a", n)}
    pass = fn -> HostSeats.passed(c.db, "mac", fact) end
    {:ok, _, _, _} = Store.transaction(c.db, pass)
    assert %{cleared: nil} = HostSeats.get(c.db, id)
    assert signs(c) == [{id, "host_unsure", ["passed", "end"]}]
    assert {:ok, %{noted: true}} = HostSeats.word(c.db, id)
    assert cleared?(c, id)
  end

  test "a host that knows no run of it clears it, and its end is asked for", c do
    {id, _} = ordered(c, "a")
    remove(c)
    n = back(c, ["a"])
    told_end(c, "a", n, "refused", "no_session")
    assert %{headless: true} = HostSeats.get(c.db, id)
    assert cleared?(c, id)
    assert signs(c) == [{id, "host_no_head", "no_head"}]
  end

  test "an agent that was lost gets no end at the return, and only a person's word clears it",
       c do
    {id, _} = ordered(c, "a")
    {:ok, _, _} = Store.transaction(c.db, fn -> HostSeats.lost(c.db, "mac", []) end)
    remove(c)
    n = back(c, [], ["a"])
    assert {:ok, %{written: written}} = Link.status(c.link)
    assert written == n - 1
    told_end(c, "a", n, "refused", "no_session")
    refute cleared?(c, id)
    assert ask(c, "b") == {:refused, {:returning, "mac", ["a"]}}
    assert {:ok, %{lost: true}} = HostSeats.word(c.db, id)
    assert cleared?(c, id)
    assert {:ok, _} = ask(c, "b")
  end

  test "a host that is back with a new store clears no agent by its answer", c do
    {id, _} = runs(c, "a")
    remove(c)
    n = back(c, ["a"])
    {:ok, _, _} = Store.transaction(c.db, fn -> HostSeats.lost(c.db, "mac", []) end)
    told_end(c, "a", n, "refused", "no_session")
    assert %{lost: true, clears: nil, cleared: nil} = HostSeats.get(c.db, id)
    assert signs(c) == [{id, "host_unsure", "store_lost"}]
  end

  test "after a second removal and return only the newest end clears", c do
    {id, _} = runs(c, "a")
    remove(c)
    first = back(c, ["a"])
    assert %{orders: [%{n: ^first}]} = remove(c)
    assert ask(c, "b") == {:refused, {:removed, "mac"}}
    assert [%{returned: nil, noted: [%{agent: "a"}]}] = Removals.list(c.db)
    second = back(c, ["a"])
    assert second == first + 1
    told_end(c, "a", first, "done", nil)
    refute cleared?(c, id)
    told_end(c, "a", second, "done", nil)
    assert cleared?(c, id)

    # One that is cleared gets no end at the next return.
    remove(c)
    back(c, [])
    assert {:ok, _} = ask(c, "b")
  end

  test "a person closes the list, and the agents stay noted", c do
    {id, _} = runs(c, "a")
    assert Removals.close(c.db, "mac") == {:refused, :not_shown}
    remove(c)
    assert Removals.close(c.db, "mac") == :ok
    assert Removals.list(c.db) == []
    assert %{noted: true} = HostSeats.get(c.db, id)
    assert Removals.close(c.db, "mac") == {:refused, :not_shown}
    assert ask(c, "b") == {:refused, {:removed, "mac"}}
  end
end
