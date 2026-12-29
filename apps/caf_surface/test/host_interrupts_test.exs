defmodule CodingAgentFramework.HostInterruptsTest do
  @moduledoc """
  An interrupt of an agent on another host, at the instance (F-891, `model/tla/InterruptAsk.tla`), over its real
  link, `Acts` and `Cues`. The test plays the node: it reads the orders and says what came of them.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost, only: [scaled: 1, test_dir: 0]

  alias CodingAgentFramework.{Acts, Cues, HostInterrupts, HostSeats, Link, MCP, Store}
  alias CodingAgentFramework.Delegates.HostReports
  alias CodingAgentFramework.HostSeats.Interrupts
  alias CodingAgentFramework.Link.Wire
  alias CodingAgentFramework.Sessions.Hosts

  doctest Interrupts

  # Long enough that no test but the one about it is late.
  @subject_long 60_000

  setup do
    path = Path.join(test_dir(), "caf.db")
    {:ok, db} = HostReports.open(path)
    test = self()

    said = &send(test, {:acts, &1})
    acts = [db: path, start_id: "s1", host: "ws", instance: "a", notify: said]
    acts = start_supervised!({Acts, acts})
    parts = [test: %{topics: ["host_agents:*"], cue: fn _, _ -> :ok end}]
    cues = start_supervised!({Cues, parts: parts})

    link = [
      host: "mac",
      path: path,
      commit: "c1",
      notify: &with({:cue, cue} <- &1, do: Cues.cue(cues, cue)),
      apply: &HostSeats.apply_fact(&1, "ws", "mac", &2),
      lost: &HostSeats.lost(&1, "mac", &2),
      passed: &HostSeats.passed(&1, "mac", &2)
    ]

    link = start_supervised!(%{id: :link, start: {Link, :start_link, [link]}})

    part = fn part ->
      if part == :link, do: {:ok, link}, else: {:refused, {:ended, nil, 5_000}}
    end

    at = %{path: path, acts: acts, cues: cues, part: part, within: @subject_long}

    ctx = %{db: db, acts: acts, link: link, at: at}
    start = %{agent: "a", kind: "start", fence: 1, body: %{"first" => %{"uuid" => "brief"}}}
    {:ok, [1]} = Link.write(link, &Hosts.orders(&1, "mac", [start]))
    {:ok, ctx}
  end

  defp greet(ctx, knows) do
    :ok = Link.connect(ctx.link, self())
    said = %{v: Wire.version(), commit: "c1", node: "n1", era: 0, reads: [], knows: knows}
    hello = Map.merge(said, %{stored: 0, written: 0, dropped: 0})
    send(ctx.link, {:link_in, self(), JSON.encode!(%{hello: hello})})
    {:ok, %{name: name}} = Link.connection(ctx.link)
    name
  end

  # The brief went in, so its turn is open.
  defp runs(ctx, knows \\ ["own_end", "interrupt"]) do
    name = greet(ctx, knows)
    fact(ctx, 1, "done", 1, %{})
    name
  end

  # Fact `n` of the node, about order `about`. The link has stored it when it answers.
  defp fact(ctx, n, kind, about, body) do
    row = %{"agent" => "a", "kind" => kind, "fence" => 1, "about" => about, "body" => body}
    send(ctx.link, {:link_in, self(), Wire.encode({:row, n, row})})
    {:ok, %{taken: ^n}} = Link.status(ctx.link)
  end

  defp stopped(what, names \\ []),
    do: %{
      "interrupted" => what,
      "subagents" => names,
      "count" => length(names),
      "reason" => nil
    }

  defp ask(ctx, caller \\ "main", within \\ @subject_long) do
    at = %{ctx.at | within: within}
    task = Task.async(fn -> HostInterrupts.ask(at, "mac", "a", caller) end)
    marked(ctx, caller)
    task
  end

  # Its row says that it goes on to its order, or it has its answer.
  defp marked(ctx, caller) do
    if match?(%{acted_at: at} when at != nil, List.last(rows(ctx, actor: caller))) do
      :ok
    else
      assert_receive {:acts, _}, scaled(5_000)
      marked(ctx, caller)
    end
  end

  defp said(task), do: Task.await(task, scaled(10_000))

  defp order(ctx) do
    link = ctx.link
    assert_receive {:link_out, ^link, line}, scaled(5_000)

    case Wire.decode(line) do
      {:ok, {:row, n, %{"kind" => "interrupt"} = order}} -> {n, order}
      _other -> order(ctx)
    end
  end

  defp orders(ctx), do: Link.orders(ctx.db, "mac", "a", "interrupt", 0)

  defp rows(ctx, filter \\ []) do
    {:ok, rows} = Acts.rows(ctx.acts, [act: "interrupt"] ++ filter)
    rows
  end

  defp settled(ctx),
    do: for(r <- rows(ctx), do: {r.actor, r.status, r.outcome && to_string(r.outcome)})

  defp pass(ctx) do
    none = [
      mailbox: nil,
      timeout: scaled(5_000),
      runs: nil,
      run_ends: nil,
      calls: nil,
      open_bound: 1
    ]

    none = none ++ [end_bound: 1, stay_bound: 1, link: fn _ -> nil end]
    :passed = HostReports.pass(Map.merge(Map.new(none), %{path: ctx.at.path, acts: ctx.acts}))
  end

  # A call that was cut between its row and its order. Its bound ends `within` ms from now.
  defp cut(ctx, within) do
    {id, asked} = claimed(ctx, within)
    {:ok, :acted} = Acts.acted(ctx.acts, id)
    asked
  end

  # One that was cut before its row said that it goes on.
  defp claimed(ctx, within) do
    {:ok, asked} = Interrupts.named(ctx.db, "mac", "a", within)
    {:ok, id} = Acts.claim(ctx.acts, "main", "a", nil, "interrupt", detail: asked)
    {id, asked}
  end

  describe "a call" do
    test "names the turn by its message and the connection, and answers what the node says",
         ctx do
      name = runs(ctx)
      task = ask(ctx)
      {n, order} = order(ctx)
      assert %{"agent" => "a", "fence" => 1, "body" => body} = order
      assert body == %{"turn" => "brief", "connection" => name}

      fact(ctx, 2, "done", n, stopped("turn", ["Explore"]))

      assert said(task) ==
               {:ok, %{interrupted: :turn, host: "mac", subagents: ["Explore"], count: 1}}

      assert settled(ctx) == [{"main", "settled", "verified"}]
    end

    test "tells a turn of the agent's own apart from the one that was named", ctx do
      runs(ctx)
      task = ask(ctx)
      {n, _} = order(ctx)
      fact(ctx, 2, "done", n, stopped("own_turn"))
      assert {:ok, %{interrupted: :own_turn}} = said(task)
    end

    test "gives the node's reason, and never tells an unknown outcome as a refusal", ctx do
      runs(ctx)
      open = %{"reason" => "commands_open", "open" => ["npm test"], "count" => 1}
      why = {:commands_open, ["npm test"], 1}

      told = [
        {"refused", %{"reason" => "turn_ended"}, {:refused, :turn_ended}},
        {"refused", open, {:refused, why}},
        {"refused", %{"reason" => ~s(["bad","turn"])}, {:refused, {:bad, "turn"}}},
        {"refused", %{"reason" => "newer"}, {:refused, {:other, "newer"}}},
        {"unknown", %{"reason" => "exited"}, {:unknown, :exited}},
        {"unknown", %{"reason" => "newer"}, {:unknown, {:other, "newer"}}},
        # What a later release may say of an interrupt that it made.
        {"done", %{"interrupted" => "newer"}, {:unknown, {:other, "no reason"}}}
      ]

      for {{kind, body, {how, why}}, i} <- Enum.with_index(told, 2) do
        task = ask(ctx, "main-#{i}")
        {n, _} = order(ctx)
        fact(ctx, i, kind, n, body)
        assert said(task) == {how, {:interrupt, "mac", why}}
      end

      outcomes = for {_, "settled", outcome} <- settled(ctx), do: outcome
      assert outcomes == ~w(failed failed failed failed unknown unknown unknown)
    end
  end

  describe "is refused before anything is stored" do
    test "when no turn of a message is open", ctx do
      runs(ctx)
      turn = %{"id" => "t1", "turn" => 1, "messages" => ["brief"], "report" => "Done."}
      fact(ctx, 2, "turn", nil, turn)

      assert HostInterrupts.ask(ctx.at, "mac", "a", "main") ==
               {:refused, {:interrupt, "mac", :no_turn}}

      assert {rows(ctx), orders(ctx)} == {[], []}
    end

    test "when the node's hello does not name interrupts", ctx do
      runs(ctx, ["own_end"])

      assert HostInterrupts.ask(ctx.at, "mac", "a", "main") ==
               {:refused, {:interrupt, "mac", :other_release}}

      assert {rows(ctx), orders(ctx)} == {[], []}
    end

    test "when the link has no connection", ctx do
      assert HostInterrupts.ask(ctx.at, "mac", "a", "main") ==
               {:refused, {:interrupt, "mac", {:host_off, 5_000}}}

      assert {rows(ctx), orders(ctx)} == {[], []}
    end
  end

  describe "one order for a turn" do
    test "OneOpen, RowTrue: a second call has the first one's order, and both get its outcome",
         ctx do
      runs(ctx)
      first = ask(ctx)
      {n, _} = order(ctx)
      second = ask(ctx, "person")
      fact(ctx, 2, "done", n, stopped("turn"))

      assert {:ok, %{interrupted: :turn}} = answer = said(first)
      assert said(second) == answer
      assert [%{n: ^n}] = orders(ctx)
      assert settled(ctx) == [{"main", "settled", "verified"}, {"person", "settled", "verified"}]
    end

    test "a call that comes after the outcome has an order of its own", ctx do
      runs(ctx)
      first = ask(ctx)
      {n, _} = order(ctx)
      fact(ctx, 2, "refused", n, %{"reason" => "message_waiting"})
      assert said(first) == {:refused, {:interrupt, "mac", :message_waiting}}

      second = ask(ctx)
      {next, _} = order(ctx)
      assert next > n
      fact(ctx, 3, "done", next, stopped("turn"))
      assert {:ok, %{interrupted: :turn}} = said(second)
    end

    test "JoinOpen, NoJoin: an outcome between a call's look and its order is that call's, for good",
         ctx do
      runs(ctx)
      first = ask(ctx)
      {n, _} = order(ctx)
      asked = cut(ctx, @subject_long)
      fact(ctx, 2, "done", n, stopped("turn"))
      assert {:ok, _} = said(first)

      assert Link.write(ctx.link, &Interrupts.order(&1, "a", asked, "c")) == {:ok, []}
      assert {:ok, %{interrupted: :turn}} = Interrupts.outcome(ctx.db, "a", asked)

      # A later order for the turn is of a later call.
      later = ask(ctx)
      {next, _} = order(ctx)
      assert {:ok, %{interrupted: :turn}} = Interrupts.outcome(ctx.db, "a", asked)
      fact(ctx, 3, "refused", next, %{"reason" => "turn_ended"})
      assert said(later) == {:refused, {:interrupt, "mac", :turn_ended}}
      assert {:ok, %{interrupted: :turn}} = Interrupts.outcome(ctx.db, "a", asked)
    end
  end

  describe "after the bound" do
    # The caller waits this out.
    @subject_short 50

    test "FirstOnly: each late call's row gets the true outcome, and `last` tells it", ctx do
      runs(ctx)
      late = {:unknown, {:interrupt, "mac", :late}}
      # The second finds the order of the first.
      tasks = for caller <- ["main", "person"], do: ask(ctx, caller, scaled(@subject_short))
      {n, _} = order(ctx)
      assert Enum.map(tasks, &said/1) == [late, late]
      assert settled(ctx) == [{"main", "acted", nil}, {"person", "acted", nil}]
      assert HostInterrupts.last(ctx.at.path, "mac", "a") == late

      pass(ctx)
      assert settled(ctx) == [{"main", "acted", nil}, {"person", "acted", nil}]

      fact(ctx, 2, "done", n, stopped("turn"))
      pass(ctx)
      assert settled(ctx) == [{"main", "settled", "verified"}, {"person", "settled", "verified"}]
      assert {:ok, %{interrupted: :turn}} = HostInterrupts.last(ctx.at.path, "mac", "a")
    end

    test "EarlyPass, LateWrite: a row with no order ends as not sent, and no order comes later",
         ctx do
      runs(ctx)
      early = cut(ctx, @subject_long)
      over = cut(ctx, -1)
      claimed(ctx, @subject_long)
      claimed(ctx, -1)
      pass(ctx)
      # Those whose bound is not over may still get their order.
      assert [%{status: "acted"}, row, %{status: "claimed"}, other] = rows(ctx)

      for row <- [row, other] do
        assert {row.status, to_string(row.outcome)} == {"settled", "failed"}
        assert row.reason =~ "not_sent"
      end

      # The link may read the call's order after its caller has gone.
      write = &Link.write(ctx.link, fn db -> Interrupts.order(db, "a", &1, "c") end)
      assert write.(over) == {:refused, {:interrupt, "mac", :not_sent}}
      assert orders(ctx) == []
      assert {:ok, [_]} = write.(early)
    end

    test "a give-up settles an open order as unknown, and frees the next one's turn", ctx do
      runs(ctx)
      task = ask(ctx)
      order(ctx)
      asked = cut(ctx, @subject_long)
      # What a give-up does to the agent's row.
      Store.query(ctx.db, "UPDATE host_agents SET fence = 2 WHERE agent = 'a'", [])
      :ok = Cues.cue(ctx.at.cues, %{topic: "host_agents:mac", ids: ["a"]})
      assert said(task) == {:unknown, {:interrupt, "mac", :given_up}}

      pass(ctx)
      assert [{"main", "settled", "unknown"}, {"main", "settled", "unknown"}] = settled(ctx)

      # With no order yet, none goes out under the older fence.
      asked = %{asked | "after" => hd(orders(ctx)).id}

      assert {:refused, {:old_fence, 2}} =
               Link.write(ctx.link, &Interrupts.order(&1, "a", asked, "c"))
    end

    test "the removal of the host settles it as unknown", ctx do
      runs(ctx)
      task = ask(ctx)
      order(ctx)

      {:ok, :gone} =
        Link.remove(ctx.link, fn db, open ->
          :ok = Hosts.removed(db, "mac", open)
          {:ok, :gone, [%{topic: "host_agents:mac", ids: ["a"]}]}
        end)

      assert said(task) == {:unknown, {:interrupt, "mac", :removed}}
    end

    test "a host that was taken back leaves it unknown, since its order went out and is another one now",
         ctx do
      runs(ctx)
      task = ask(ctx, "main", scaled(@subject_short))
      order(ctx)
      assert said(task) == {:unknown, {:interrupt, "mac", :late}}

      {:ok, :gone} =
        Link.remove(ctx.link, fn db, open ->
          :ok = Hosts.removed(db, "mac", open)
          {:ok, :gone, []}
        end)

      {:ok, _} =
        Link.take_back(ctx.link, %{kind: "end", body: %{}}, fn _, n -> {:ok, [], n, []} end)

      assert orders(ctx) == []
      pass(ctx)
      assert [%{status: "settled", outcome: outcome, reason: reason}] = rows(ctx)
      assert to_string(outcome) == "unknown"
      assert reason =~ "removed"
    end
  end

  describe "the words" do
    test "each reason has its own, and an unknown outcome never reads as not interrupted" do
      more = %{
        host_off: {:host_off, 1_798_466_520_000},
        commands_open: {:commands_open, ["npm test"], 3},
        bad: {:bad, "turn"}
      }

      texts =
        for {how, why} <- Interrupts.reasons() do
          answer = {how, {:interrupt, "mac", more[why] || why}}
          text = MCP.text(answer)
          assert text != nil and text =~ "mac", "no words for #{inspect(answer)}"
          refute text =~ "The reason was", "no words for #{inspect(answer)}"

          # A node has it as the JSON's list.
          %{^how => said} = %{how => MCP.json(elem(answer, 1))}
          assert MCP.text({how, said}) == text

          if how == :unknown do
            assert text =~ "is not known"
            refute text =~ "was not interrupted"
          end

          text
        end

      assert Enum.uniq(texts) == texts
      assert Enum.any?(texts, &(&1 =~ "npm test and 2 more"))
    end

    test "those of `late` say how the outcome is read later, and that to ask again is safe" do
      text = MCP.text(Interrupts.unknown("mac", :late))
      assert text =~ "may still come"
      assert text =~ "`look`"
      assert text =~ "To ask again is safe"
    end

    test "what was stopped is told, with the command that lives on" do
      words = fn what, names, count ->
        said = %{host: "mac", interrupted: what, subagents: names, count: count}
        text = MCP.text({:ok, said})
        assert MCP.text({:ok, MCP.json(said)}) == text
        assert text =~ "background was not stopped"
        text
      end

      assert words.(:turn, [], 0) =~ "The agent's turn on the host mac was stopped."
      assert words.(:own_turn, [], 0) =~ "The turn that you named had ended by itself."

      assert words.(:subagents, ["Explore", "Plan"], 3) =~
               "3 background subagents of it ended: Explore, Plan and 1 more."
    end
  end
end
