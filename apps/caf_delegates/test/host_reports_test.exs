defmodule CodingAgentFramework.Delegates.HostReportsTest do
  @moduledoc """
  What the parent of a delegate on another host is told (F-891, unit 7f). Each test is named for the rule or the
  step of `HostReport.tla` that it checks. The test plays the link: it stores the orders and the facts.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost, only: [scaled: 1]
  import CodingAgentFramework.TestLog

  alias CodingAgentFramework.{
    Acts,
    Grants,
    HostSeats,
    Link,
    Mailbox,
    SessionsSetup,
    Store,
    Stream
  }

  alias CodingAgentFramework.Delegates.{HostEnds, HostIdle, HostReports, OnHost}
  alias CodingAgentFramework.Delegates.HostReports.Rules
  alias CodingAgentFramework.HostGit.Starts
  alias CodingAgentFramework.HostSeats.Removals
  alias CodingAgentFramework.Mailbox.Table

  doctest HostEnds
  doctest Rules

  @brief "Fix the login page.\nThen report."

  setup {SessionsSetup, :sessions}

  setup ctx do
    path = Path.join(ctx.dir, "caf.db")
    {:ok, db} = HostReports.open(path)
    {:ok, table} = Table.open(path)
    test = self()

    tree = [
      %{name: "main", project: "app", parent: nil},
      %{name: "a", project: "app", parent: "main"}
    ]

    opts = [
      db: path,
      sessions_db: path,
      grants: Grants.new(fn -> tree end),
      stream: ctx.stream,
      host: "test",
      notify: &send(test, {:cue, &1})
    ]

    mailbox = start_supervised!({Mailbox, opts})
    # Nothing is open but what a test says.
    none = [runs: open([]), run_ends: fn _, _ -> {:ok, []} end, calls: fn _, _, _, _ -> [] end]
    given = %{path: path, mailbox: mailbox, timeout: scaled(5_000), open_bound: 14_400_000}
    acts = start_supervised!({Acts, db: path, start_id: "s1", host: "ws", instance: "a"})
    given = Map.put(given, :acts, acts)
    # No host has a link but where a test starts one.
    given = Map.merge(given, %{end_bound: 600_000, stay_bound: 3_600_000, link: fn _ -> nil end})
    given = Map.merge(given, Map.new(none))
    {:ok, db: db, table: table, given: given}
  end

  defp ask(ctx, agent \\ "a", branch \\ nil) do
    work = %{
      "account" => "work",
      "model" => "opus",
      "permission_mode" => "auto",
      "viewer" => [200, 50]
    }

    work = Map.put(work, "first", %{"uuid" => branch || "brief", "text" => @brief})

    ask = %{
      project: "app",
      agent: agent,
      branch: branch || "fix/" <> agent,
      host: "mac",
      parent: "main",
      work: work
    }

    none = [cap: 9, taken: fn _, _ -> false end, holding: fn _, _ -> [] end]
    {:ok, %{id: id}} = HostSeats.ask(ctx.db, Map.put(ask, :base, String.duplicate("a", 40)), none)
    id
  end

  # As `Link.write/2` runs its function.
  defp write(ctx, fun), do: Store.transaction(ctx.db, fn -> fun.(ctx.db) end)

  defp order(ctx, id) do
    at = %{cap: 1, node: "c1", commit: "c1", first: Rules.word(id)}
    [order] = write(ctx, &HostSeats.order(&1, id, at))
    order
  end

  defp fact(ctx, kind, body, order \\ nil, fence \\ 1) do
    order = order && Map.put(order, :n, 1)
    fact = %{n: 1, agent: "a", kind: kind, fence: fence, body: body, order: order}
    {:ok, _, _} = write(ctx, &HostSeats.apply_fact(&1, "ws", "mac", fact))
  end

  defp runs(ctx) do
    id = ask(ctx)
    start = order(ctx, id)
    fact(ctx, "agent", %{"status" => "running", "run" => "5f:1:1", "session" => "s1"})
    fact(ctx, "done", %{}, start)
    id
  end

  defp turn(ctx, n, messages, more \\ %{}) do
    body = %{"id" => "t#{n}", "messages" => messages, "turn" => n, "report" => "Report #{n}."}
    body = Map.merge(body, %{"subtype" => "success", "is_error" => false, "cut" => false})
    fact(ctx, "turn", Map.merge(body, more))
  end

  defp gone(ctx), do: fact(ctx, "gone", %{"exited" => []})

  # The one resume of a start whose run is gone, and the end of that run too.
  # `meanwhile` runs while the resumed run lives.
  defp gone_again(ctx, id, meanwhile \\ fn -> :ok end) do
    {:ok, %{use: use}} = Starts.again(ctx.db, id)
    {:ok, _} = Starts.marked(ctx.db, id, {use, :marked})
    fact(ctx, "done", %{}, order(ctx, id))
    meanwhile.()
    gone(ctx)
  end

  defp pass(ctx), do: :passed = HostReports.pass(ctx.given)

  # What the parent has, the oldest first.
  defp whole(ctx) do
    sql = "SELECT id FROM messages WHERE to_agent = 'main' ORDER BY id"
    for [id] <- Store.query(ctx.table, sql, []), do: Table.get(ctx.table, id)
  end

  # Without the line on where the commit is, which has tests of its own.
  defp told(ctx),
    do:
      for(
        m <- whole(ctx),
        do: %{m | text: String.replace(m.text, ~r/\n\nIts commit [^\n]*\z/, "")}
      )

  # The same, once there are `count` of them.
  defp told(ctx, count) do
    with rows when length(rows) < count <- told(ctx) do
      assert_receive {:cue, %{topic: "mailbox"}}, scaled(5_000)
      told(ctx, count)
    end
  end

  @still "Its commit is still on host mac"
  @once "`look` names it once it is fetched."

  # As `HostSeats.Moves` does after the host answered a fetch.
  defp fetched(ctx, id, commit) do
    Store.query(ctx.db, "UPDATE host_seats SET prepared = 1 WHERE id = ?1", [id])
    {:fetch, start, asked} = HostSeats.due(ctx.db, id)
    {:ok, _} = Starts.fetched(ctx.db, id, commit, start)
    {:ok, _} = HostSeats.fetched(ctx.db, id, asked, nil)
  end

  defp where(ctx), do: HostEnds.told(ctx.db, "mac", "a")[:commit]

  test "the report and `look` say where the commit is, and name it once it was fetched", ctx do
    id = ask(ctx)
    assert where(ctx) == nil

    start = order(ctx, id)
    fact(ctx, "agent", %{"status" => "running", "run" => "5f:1:1", "session" => "s1"})
    fact(ctx, "done", %{}, start)
    turn(ctx, 1, ["brief"])
    pass(ctx)
    assert [%{kind: "reply", text: "Report 1.\n\n" <> said}] = whole(ctx)
    assert said == "#{@still}. #{@once}"
    assert where(ctx) == said

    {:ok, _} = HostSeats.stuck(ctx.db, id, {:fetch, :unknown, "/home/x: a program's words"})
    assert where(ctx) == "#{@still}: the last try to get it failed (fetch, unknown). #{@once}"

    ref = "refs/caf/hosts/mac/#{id}/fix/a"
    fetched(ctx, id, String.duplicate("b", 40))
    assert where(ctx) == "Its commit bbbbbbbbbbbb is on this host, at #{ref}."

    # What a later turn committed is not here by that.
    turn(ctx, 2, ["m2"])
    assert where(ctx) == "#{@still}. #{@once}"

    fetched(ctx, id, :lost)
    assert "Host mac does not have its commit. An earlier one, bbbbbbbbbbbb," <> _ = where(ctx)
  end

  test "the notice of an end with no report says where the commit is", ctx do
    id = runs(ctx)
    gone(ctx)
    gone_again(ctx, id)
    pass(ctx)
    assert [%{kind: "notice", text: text}] = whole(ctx)
    assert text =~ "has not reported"
    assert text =~ "\n\n#{@still}. #{@once}"
  end

  test "a report told after the fetch names the commit", ctx do
    id = runs(ctx)
    turn(ctx, 1, ["brief"])
    fetched(ctx, id, String.duplicate("b", 40))
    pass(ctx)
    assert [%{text: text}] = whole(ctx)
    assert text =~ "Report 1.\n\nIts commit bbbbbbbbbbbb is on this host, at refs/caf/hosts/mac/"
  end

  test "a start whose host was not looked at yet has no word on why it waits", ctx do
    id = ask(ctx)
    said = %{brief: @brief, word: nil}
    assert HostEnds.told(ctx.db, "mac", "a") == said

    {:ok, _} = HostSeats.waits(ctx.db, id, {:held, "power off"})
    assert HostEnds.told(ctx.db, "mac", "a") == Map.put(said, :waits, ["held", "power off"])
  end

  test "rule 2: the first turn of a first message is the report, a later one is a reply of its own",
       ctx do
    id = runs(ctx)
    turn(ctx, 1, ["brief"])
    turn(ctx, 2, ["other"])
    turn(ctx, 3, [Rules.word(id)["uuid"]])
    pass(ctx)
    word = Rules.word(id)["uuid"]

    assert [
             %{kind: "reply", from_agent: "a", reply_to: "brief", text: "Report 1."},
             %{kind: "reply", reply_to: ^word, text: "Report 3."}
           ] = told(ctx)

    assert %{report: report, told: nil} = HostReports.kept(ctx.db, id)
    assert report != nil

    # The run ends, and there is nothing more to say.
    gone(ctx)
    gone(ctx)
    pass(ctx)
    assert length(told(ctx)) == 2
  end

  test "a restart between the reply and its row stores nothing twice", ctx do
    id = runs(ctx)
    turn(ctx, 1, ["brief"])
    pass(ctx)
    Store.query(ctx.db, "DELETE FROM host_reports WHERE id = ?1", [id])
    pass(ctx)
    assert [%{text: "Report 1."}] = told(ctx)
  end

  test "rule 9: a turn that stopped is told with its reason, and the next one is the report",
       ctx do
    runs(ctx)
    limit = %{"stopped" => "limit", "is_error" => true, "report" => "Limit reached, resets 3pm."}
    turn(ctx, 1, ["brief"], limit)
    pass(ctx)
    assert [%{kind: "notice", from_agent: "framework", text: text}] = told(ctx)
    assert text =~ "Delegate a on host mac has not reported: its turn stopped at a usage limit."

    assert text =~
             "It said: Limit reached, resets 3pm. Send it a message to go on, once the limit is over."

    turn(ctx, 2, ["another"])
    turn(ctx, 3, ["one more"], %{"stopped" => "logged_out"})
    pass(ctx)
    assert [_, %{kind: "reply", reply_to: "brief", text: "Report 2."}] = told(ctx)
  end

  test "the parent gets the turn of its own later message once, as the report or as the answer",
       ctx do
    id = runs(ctx)
    now = System.os_time(:millisecond)
    turn(ctx, 1, ["brief"], %{"stopped" => "limit"})
    turn(ctx, 2, ["go-on"])
    [_, %{id: at}] = CodingAgentFramework.Sessions.Hosts.turns(ctx.db, "mac", "a", 0, 9)
    # `Mailbox` read the turn first, for the message.
    row = %{
      from: "a",
      to: "main",
      text: "Report 2.",
      uuid: "r2",
      kind: "reply",
      reply_to: "go-on"
    }

    answer = Table.store(ctx.table, Map.put(row, :host_turn, at))
    pass(ctx)
    assert %{status: "carried", replaced_by: ^answer} = Table.answer(ctx.table, "brief")
    assert HostReports.kept(ctx.db, id).report == at
    assert HostSeats.get(ctx.db, id).began <= now
  end

  test "rule 4: a run that ended with no turn is told as certain, and a late turn is the report",
       ctx do
    id = runs(ctx)
    pass(ctx)
    assert told(ctx) == []
    # It waits for its one resume.
    gone(ctx)
    pass(ctx)
    assert told(ctx) == []
    gone_again(ctx, id)
    pass(ctx)
    assert [%{kind: "notice", text: text}] = told(ctx)

    assert text =~
             "its run ended and no report was told. A report that still comes is given to you."

    assert %{told: "certain"} = HostReports.kept(ctx.db, id)

    turn(ctx, 1, ["brief"])
    pass(ctx)
    pass(ctx)
    assert [_, %{kind: "reply", reply_to: "brief"}] = told(ctx)
  end

  test "a start that the host refused names the brief that no agent got", ctx do
    id = ask(ctx)
    fact(ctx, "refused", %{"reason" => ~s(["unknown_project","app"])}, order(ctx, id))
    pass(ctx)
    assert [%{kind: "notice", text: text}] = told(ctx)
    assert text =~ ~s(that host refused its start: ["unknown_project","app"].)
    assert text =~ "No agent got its brief, which begins: Fix the login page. Then report."
  end

  test "a start that was stopped or given up before its order names its brief too", ctx do
    id = ask(ctx)
    [] = write(ctx, &HostSeats.stop(&1, id, :now))
    pass(ctx)
    second = ask(ctx)
    [] = write(ctx, &HostSeats.give_up(&1, second))
    pass(ctx)
    assert [%{text: stopped}, %{text: given_up}] = told(ctx)

    assert stopped =~
             "it was stopped before that host was asked to run it. No agent got its brief"

    assert given_up =~ "a person gave it up there. No agent got its brief"
  end

  test "rule 7: a give-up, a person's word and a removal are told as unsure", ctx do
    id = runs(ctx)
    write(ctx, &HostSeats.give_up(&1, id))
    pass(ctx)
    assert %{told: "unsure"} = HostReports.kept(ctx.db, id)
    assert [%{text: text}] = told(ctx)
    assert text =~ "a person gave it up there. A report that still comes is given to you."

    # It says so in the reply's first line.
    turn(ctx, 1, ["brief"])
    pass(ctx)
    assert [_, %{reply_to: "brief", text: "[From a run of a that was given up" <> _}] = told(ctx)
  end

  test "a removal of a start that waited names its brief", ctx do
    ask(ctx)
    remove(ctx)
    pass(ctx)
    assert [%{text: text}] = told(ctx)
    assert text =~ "a person removed that host. No agent got its brief"
  end

  test "a removal is told, with an order that has no answer yet", ctx do
    order(ctx, ask(ctx))
    remove(ctx)
    pass(ctx)
    assert [%{text: text}] = told(ctx)
    assert text =~ "a person removed that host. It is not known whether an agent got its brief."
  end

  defp remove(ctx) do
    none = fn _, _ -> {:ok, [], []} end
    calls = [apply: none, lost: none, passed: none, notify: fn _ -> :ok end]
    opts = [host: "mac", path: ctx.given.path, commit: "c1"] ++ calls
    link = start_supervised!(%{id: :link, start: {Link, :start_link, [opts]}})
    {:ok, closes} = Removals.shown(ctx.db, link, "mac")
    counts = Map.new(closes, fn {kind, items} -> {kind, length(items)} end)
    {:ok, _} = Removals.remove(link, "mac", counts: counts, who: "sam", calls: fn _, _ -> [] end)
  end

  test "rule 8: a turn that was passed over is told, though the agent runs on", ctx do
    id = runs(ctx)
    passed = %{n: 1, agent: "a", kind: "turn", fence: 1, body: %{}, order: nil}
    write(ctx, &HostSeats.passed(&1, "mac", passed))
    # What the node says of the agent next clears the doubt, and not this.
    fact(ctx, "agent", %{"status" => "running", "run" => "5f:1:1"})
    pass(ctx)
    pass(ctx)
    assert [%{text: text}] = told(ctx)
    assert text =~ "a person passed over a turn of it that could not be read"
    assert %{told: "unsure"} = HostReports.kept(ctx.db, id)
  end

  test "rule 8: a run that ends after a turn was passed over is told as unsure", ctx do
    id = runs(ctx)

    write(
      ctx,
      &HostSeats.passed(&1, "mac", %{
        n: 1,
        agent: "a",
        kind: "turn",
        fence: 1,
        body: %{},
        order: nil
      })
    )

    [ends] = write(ctx, &HostSeats.stop(&1, id, :now))
    fact(ctx, "done", %{}, ends)
    pass(ctx)
    assert %{told: "unsure"} = HostReports.kept(ctx.db, id)
    assert [_] = told(ctx)
  end

  test "a turn of an earlier start of the name says nothing of the one that runs now", ctx do
    first = runs(ctx)
    [ends] = write(ctx, &HostSeats.give_up(&1, first))
    fact(ctx, "done", %{}, ends, ends.fence)
    # On another branch, since the first still holds its own.
    second = ask(ctx, "a", "fix/two")
    order(ctx, second)
    pass(ctx)
    assert [%{text: text}] = told(ctx)
    assert text =~ "its run was ended"
    turn(ctx, 1, ["old"], %{"stopped" => "limit"})
    pass(ctx)
    assert [_, %{reply_to: "key:host-stopped:" <> of}] = told(ctx)
    refute of =~ "#{second}:"
    assert %{stopped: false, report: nil} = HostReports.kept(ctx.db, second)
  end

  test "a message of an earlier agent of the name carries no report, and one since the start does",
       ctx do
    row = %{from: "a", to: "main", text: "Report 1.", kind: "msg"}
    old = Table.store(ctx.table, Map.put(row, :uuid, "old"))

    Store.query(
      ctx.table,
      "UPDATE messages SET created_at = 1, status = 'delivered' WHERE id = ?1",
      [old]
    )

    word = Rules.word(runs(ctx))["uuid"]
    turn(ctx, 1, ["brief"])
    pass(ctx)
    assert %{status: "queued"} = Table.answer(ctx.table, "brief")

    # The agent told its parent the same by itself.
    said = Table.store(ctx.table, Map.merge(row, %{uuid: "said", text: "Report 2."}))
    turn(ctx, 2, [word])
    pass(ctx)
    assert %{status: "carried", replaced_by: ^said} = Table.answer(ctx.table, word)
  end

  test "a turn with commands left open, or no text, says so", ctx do
    runs(ctx)
    turn(ctx, 1, ["brief"], %{"report" => "", "open" => ["mix test"]})
    pass(ctx)
    assert [%{reply_to: "brief", text: text}] = told(ctx)
    assert text == "It ended its turn with no text.\n\nStill open when this was told: mix test."
  end

  test "the process tells what is there at its start, and at each look", ctx do
    runs(ctx)
    turn(ctx, 1, ["brief"], %{"stopped" => "limit"})
    opts = [every: 3_600_000] ++ Map.to_list(ctx.given)
    reports = start_supervised!({HostReports, opts})
    assert [%{kind: "notice"}] = told(ctx, 1)

    turn(ctx, 2, ["brief"])
    :ok = HostReports.look(reports)
    assert [_, %{kind: "reply"}] = told(ctx, 2)
  end

  test "a look while a pass runs is a pass of its own after it", ctx do
    first = ask(ctx)
    [] = write(ctx, &HostSeats.stop(&1, first, :now))
    # The test plays `Mailbox`, and holds the pass up with its answer.
    opts = [every: 3_600_000] ++ Map.to_list(%{ctx.given | mailbox: self()})
    reports = start_supervised!({HostReports, opts})
    assert_receive {:"$gen_call", from, _notice}, scaled(5_000)
    # The pass has read which starts there are.
    second = ask(ctx, "b")
    [] = write(ctx, &HostSeats.stop(&1, second, :now))
    :ok = HostReports.look(reports)
    :sys.get_status(reports, scaled(5_000))
    GenServer.reply(from, {:ok, {:queued, 1}})
    assert_receive {:"$gen_call", from, _notice}, scaled(5_000)
    GenServer.reply(from, {:ok, {:queued, 2}})
  end

  test "a start that raises holds up none behind it, and its text is in no log", ctx do
    first = runs(ctx)
    turn(ctx, 1, ["brief"])
    # A row that no reader has a clause for, with the agent's words in it.
    Store.query(ctx.db, "UPDATE host_turns SET open = ?1", [~s("the agent's words")])
    second = ask(ctx, "b")
    [] = write(ctx, &HostSeats.stop(&1, second, :now))

    log =
      capture_log(fn ->
        start_supervised!({HostReports, [every: 3_600_000] ++ Map.to_list(ctx.given)})
        assert [%{text: "Delegate b on host mac" <> _}] = told(ctx, 1)
      end)

    assert log =~ "start #{first} raised Protocol.UndefinedError"
    assert log =~ "Sessions.Hosts.said/1"
    refute log =~ "the agent's words"
    # It is tried again.
    assert %{held: 1, report: nil} = HostReports.kept(ctx.db, first)
  end

  # `HostChain.tla`: what the instance holds a report for. The names are its rules and breaks.

  # The end of a piece of work, stored for the agent and given to it.
  defp ended(ctx, key, status \\ "delivered") do
    {:ok, {:queued, id}} =
      Mailbox.notify(ctx.given.mailbox, "a", "It ended.", key: key, wake: false, mode: :next_turn)

    Table.update(ctx.table, id, status: status)
    Table.get(ctx.table, id).uuid
  end

  defp pass(ctx, open), do: :passed = HostReports.pass(Map.merge(ctx.given, Map.new(open)))
  defp open(ids, ended \\ nil), do: fn "a", _ms -> {:ok, %{open: ids, ended: ended}} end

  test "a report is held while a run is open, and the turn that took its end is the report",
       ctx do
    id = runs(ctx)
    turn(ctx, 1, ["brief"])
    pass(ctx, runs: open(["run-7"]))
    assert told(ctx) == []
    assert %{held: held, report: nil} = HostReports.kept(ctx.db, id)
    assert held != nil

    # The end is stored and in no turn yet. Then it is in one.
    uuid = ended(ctx, "run:run-7:ended", "queued")
    pass(ctx)
    assert told(ctx) == []
    [%{id: row}] = for m <- Table.open_rows(ctx.table), m.uuid == uuid, do: m
    Table.update(ctx.table, row, status: "delivered")
    pass(ctx)
    assert told(ctx) == []
    turn(ctx, 2, [uuid])
    pass(ctx)
    assert [%{kind: "reply", reply_to: "brief", text: "Report 2."}] = told(ctx)
    assert %{held: nil, since: nil} = HostReports.kept(ctx.db, id)
    pass(ctx)
    assert length(told(ctx)) == 1
  end

  test "the turn of an end that was stored before the brief's own is found by its message", ctx do
    runs(ctx)
    uuid = ended(ctx, "wait:box:12")
    turn(ctx, 2, [uuid])
    turn(ctx, 1, ["brief"])
    pass(ctx)
    assert [%{reply_to: "brief", text: "Report 2."}] = told(ctx)
  end

  test "OwedUncounted: a call, a wait and an end that is still to be stored hold it too", ctx do
    id = runs(ctx)
    turn(ctx, 1, ["brief"])
    test = self()

    calls = fn _db, host, agent, fence ->
      send(test, {:asked, host, agent, fence})
      ["c1"]
    end

    pass(ctx, calls: calls)
    assert_received {:asked, "mac", "a", 1}
    pass(ctx, runs: open(["wait:12"]))
    pass(ctx, run_ends: fn "a", _ms -> {:ok, ["run-7"]} end)
    ended(ctx, "mcp-call:c2")
    pass(ctx)
    assert told(ctx) == []
    assert %{report: nil} = HostReports.kept(ctx.db, id)
  end

  test "EndsFirst: the calls are asked for first, the runs next and the ends last", ctx do
    runs(ctx)
    turn(ctx, 1, ["brief"])

    # Each piece of work is over by the time that the next read is made, and left what that one reads.
    {:ok, over} = Agent.start_link(fn -> :call end)

    calls = fn _, _, _, _ ->
      Agent.get_and_update(over, &{[], if(&1 == :call, do: :run, else: &1)})
    end

    runs = fn "a", _ms ->
      if Agent.get(over, & &1) == :run, do: ended(ctx, "run:run-7:ended")
      {:ok, %{open: [], ended: nil}}
    end

    pass(ctx, calls: calls, runs: runs)
    assert told(ctx) == []
  end

  test "a read that does not answer holds the report, and tells nothing", ctx do
    runs(ctx)
    turn(ctx, 1, ["brief"])

    log =
      capture_log(fn -> pass(ctx, runs: fn _, _ -> {:unknown, :no_answer} end) end)

    assert log =~ "the open work of a on mac: not now"
    assert told(ctx) == []
    pass(ctx)
    assert [%{text: "Report 1."}] = told(ctx)
  end

  test "GoneWaits: once the run is over the report is told, with the names of what is open",
       ctx do
    id = runs(ctx)
    turn(ctx, 1, ["brief"])
    ended(ctx, "run:run-7:ended")
    calls = fn _, _, _, _ -> ["c1"] end
    pass(ctx, calls: calls)
    assert told(ctx) == []
    # The start waits for its one resume, whose run may still take the end.
    gone(ctx)
    pass(ctx, calls: calls)
    assert told(ctx) == []
    gone_again(ctx, id)
    pass(ctx, calls: calls)

    assert [%{reply_to: "brief", text: text}] = told(ctx)
    assert text == "Report 1.\n\nStill open when this was told: call c1, run run-7."
  end

  test "once the run is over, an end in a turn is taken though its delivery was not told", ctx do
    id = runs(ctx)
    turn(ctx, 1, ["brief"])
    uuid = ended(ctx, "run:run-7:ended", "sending")
    turn(ctx, 2, [uuid])
    pass(ctx)
    assert told(ctx) == []
    gone(ctx)
    gone_again(ctx, id)
    pass(ctx)
    assert [%{text: "Report 2."}] = told(ctx)
  end

  test "PassedWaits: the end of a turn that was passed over holds nothing, and is named", ctx do
    runs(ctx)
    turn(ctx, 1, ["brief"])
    ended(ctx, "run:run-7:ended")
    pass(ctx)
    assert told(ctx) == []
    passed = %{n: 1, agent: "a", kind: "turn", fence: 1, body: %{}, order: nil}
    write(ctx, &HostSeats.passed(&1, "mac", passed))
    pass(ctx)
    assert [%{text: "Report 1.\n\nStill open when this was told: run run-7."}] = told(ctx)
  end

  test "rule 8: the bound tells it with the names, and does not count an open run", ctx do
    id = runs(ctx)
    turn(ctx, 1, ["brief"])
    now = System.os_time(:millisecond)
    old = fn -> Store.query(ctx.db, "UPDATE host_reports SET since = 1 WHERE id = ?1", [id]) end
    pass(ctx, runs: open(["run-7"]))
    old.()
    pass(ctx, runs: open(["run-7"]))
    assert HostReports.kept(ctx.db, id).since >= now
    # A run that ended just now begins the bound again.
    old.()
    pass(ctx, runs: open(["wait:12"], now))
    assert HostReports.kept(ctx.db, id).since == now
    assert told(ctx) == []
    old.()
    pass(ctx, runs: open(["wait:12"]))
    assert [%{text: "Report 1.\n\nStill open when this was told: wait 12."}] = told(ctx)
  end

  test "a turn that the node told with a command open is told at once, with every name", ctx do
    runs(ctx)
    turn(ctx, 1, ["brief"])
    uuid = ended(ctx, "run:run-7:ended")
    turn(ctx, 2, [uuid], %{"open" => ["mix test"]})
    pass(ctx, runs: open(["wait:12"]))
    assert [%{text: "Report 2.\n\nStill open when this was told: mix test, wait 12."}] = told(ctx)
  end

  test "rule 9: an end's turn that stopped is told, and the next turn is the report", ctx do
    runs(ctx)
    turn(ctx, 1, ["brief"])
    uuid = ended(ctx, "run:run-7:ended")
    pass(ctx)
    # One of another message moves nothing here.
    turn(ctx, 2, ["other"], %{"stopped" => "limit"})
    pass(ctx)
    assert told(ctx) == []
    turn(ctx, 3, [uuid], %{"stopped" => "limit"})
    pass(ctx)
    assert [%{kind: "notice", text: "Delegate a on host mac has not reported" <> _}] = told(ctx)
    turn(ctx, 4, ["go on"])
    pass(ctx)
    assert [_, %{kind: "reply", reply_to: "brief", text: "Report 4."}] = told(ctx)
  end

  test "a turn of the resume's word takes the place of one that is held", ctx do
    id = runs(ctx)
    turn(ctx, 1, ["brief"])
    pass(ctx, runs: open(["wait:12"]))
    word = Rules.word(id)["uuid"]
    turn(ctx, 2, [word])
    turn(ctx, 3, [word], %{"report" => " "})
    pass(ctx, runs: open(["wait:12"]))
    assert told(ctx) == []
    pass(ctx)
    assert [%{reply_to: "brief", text: "Report 2."}] = told(ctx)
  end

  test "what is read at once is told once: a later turn of the chain is waited for", ctx do
    id = runs(ctx)
    turn(ctx, 1, ["brief"])
    uuid = ended(ctx, "run:run-7:ended")
    gone(ctx)
    turn(ctx, 2, [Rules.word(id)["uuid"]])
    turn(ctx, 3, [uuid])
    gone_again(ctx, id)
    pass(ctx)
    assert [%{reply_to: "brief", text: "Report 3."}] = told(ctx)
  end

  test "a report that comes after an unsure notice is held too, and looked at in each pass",
       ctx do
    runs(ctx)
    passed = %{n: 1, agent: "a", kind: "turn", fence: 1, body: %{}, order: nil}
    write(ctx, &HostSeats.passed(&1, "mac", passed))
    pass(ctx)
    turn(ctx, 1, ["brief"])
    pass(ctx, runs: open(["run-7"]))
    assert [%{kind: "notice"}] = told(ctx)
    pass(ctx)
    assert [_, %{kind: "reply", text: "Report 1."}] = told(ctx)
  end

  test "a report that names open work is told beside the answer of the same turn", ctx do
    id = runs(ctx)
    turn(ctx, 1, ["brief"], %{"stopped" => "limit"})
    turn(ctx, 2, ["go-on"], %{"open" => ["mix test"]})
    [_, %{id: at}] = CodingAgentFramework.Sessions.Hosts.turns(ctx.db, "mac", "a", 0, 9)

    row = %{
      from: "a",
      to: "main",
      text: "Report 2.",
      uuid: "r2",
      kind: "reply",
      reply_to: "go-on"
    }

    Table.store(ctx.table, Map.put(row, :host_turn, at))
    pass(ctx)
    assert %{status: "queued", text: text} = Table.answer(ctx.table, "brief")
    assert text =~ "Still open when this was told: mix test."
    assert HostReports.kept(ctx.db, id).report == at
  end

  # The link's order for a message, and the node's word that it went in.
  defp went_in(ctx, uuid) do
    body = %{"uuid" => uuid, "text" => "It ended."}
    order = %{agent: "a", kind: "message", fence: 1, body: body}
    [order] = write(ctx, &CodingAgentFramework.Sessions.Hosts.orders(&1, "mac", [order]))
    fact(ctx, "done", %{}, order)
  end

  test "an end that a run took and died with holds nothing once the resume's word has its turn",
       ctx do
    id = runs(ctx)
    turn(ctx, 1, ["brief"])
    uuid = ended(ctx, "run:run-7:ended")
    went_in(ctx, uuid)
    fact(ctx, "gone", %{"exited" => [uuid]})
    pass(ctx)
    assert told(ctx) == []

    gone_again(ctx, id, fn ->
      # Until the word has its turn, the resumed run may say what became of it.
      pass(ctx)
      assert told(ctx) == []
      turn(ctx, 2, [Rules.word(id)["uuid"]])
      pass(ctx)
      assert [%{reply_to: "brief", text: "Report 2."}] = told(ctx)
    end)
  end

  test "an end stored before the resume, that the resumed run took, still holds", ctx do
    id = runs(ctx)
    turn(ctx, 1, ["brief"])
    uuid = ended(ctx, "run:run-7:ended", "queued")
    gone(ctx)

    gone_again(ctx, id, fn ->
      Table.update(ctx.table, Table.by_uuid(ctx.table, uuid).id, status: "delivered")
      went_in(ctx, uuid)
      turn(ctx, 2, [Rules.word(id)["uuid"]])
      pass(ctx)
      assert told(ctx) == []
      turn(ctx, 3, [uuid])
      pass(ctx)
      assert [%{reply_to: "brief", text: "Report 3."}] = told(ctx)
    end)
  end

  test "a turn of the run before carries nothing on past the turn of the resume's word", ctx do
    id = runs(ctx)
    turn(ctx, 1, ["brief"])
    uuid = ended(ctx, "run:run-7:ended")
    went_in(ctx, uuid)
    turn(ctx, 2, [uuid])
    pass(ctx, runs: open(["wait:12"]))
    gone(ctx)

    gone_again(ctx, id, fn ->
      turn(ctx, 3, [Rules.word(id)["uuid"]])
      pass(ctx, runs: open(["wait:12"]))
      assert told(ctx) == []
      pass(ctx)
      assert [%{reply_to: "brief", text: "Report 3."}] = told(ctx)
    end)
  end

  test "with no text in the turn of the resume's word, a turn of the run before still carries it on",
       ctx do
    id = runs(ctx)
    turn(ctx, 1, ["brief"])
    uuid = ended(ctx, "run:run-7:ended")
    went_in(ctx, uuid)
    turn(ctx, 2, [uuid])
    pass(ctx, runs: open(["wait:12"]))
    gone(ctx)

    gone_again(ctx, id, fn ->
      turn(ctx, 3, [Rules.word(id)["uuid"]], %{"report" => " "})
      pass(ctx, runs: open(["wait:12"]))
      assert told(ctx) == []
      pass(ctx)
      assert [%{reply_to: "brief", text: "Report 2."}] = told(ctx)
    end)
  end

  test "an end that a run died with holds nothing either when the resume's word had no text",
       ctx do
    id = runs(ctx)
    turn(ctx, 1, ["brief"])
    uuid = ended(ctx, "run:run-7:ended")
    went_in(ctx, uuid)
    fact(ctx, "gone", %{"exited" => [uuid]})

    gone_again(ctx, id, fn ->
      turn(ctx, 2, [Rules.word(id)["uuid"]], %{"report" => " "})
      pass(ctx)
      assert [%{reply_to: "brief", text: "Report 1."}] = told(ctx)
    end)
  end

  describe "a finished agent ends by itself (HostIdle)" do
    @subject_bound 600_000

    # The instance's own link, with this process as its carrier and as the node.
    defp linked(ctx, knows \\ ["own_end"]) do
      nothing = fn _, _ -> {:ok, [], []} end
      passed = fn _, _ -> {:ok, [], [], %{}} end

      opts = [host: "mac", path: ctx.given.path, commit: "c1", notify: fn _ -> :ok end]
      opts = opts ++ [apply: nothing, lost: nothing, passed: passed]
      link = start_supervised!(%{id: :link, start: {Link, :start_link, [opts]}})
      ctx = put_in(ctx.given.link, fn "mac" -> link end)
      {Map.put(ctx, :link, link), greet(link, knows)}
    end

    defp greet(link, knows \\ ["own_end"]) do
      :ok = Link.connect(link, self())
      said = %{v: Link.Wire.version(), commit: "c1", node: "n1", era: 0, reads: [], knows: knows}
      hello = Map.merge(said, %{stored: 0, written: 0, dropped: 0})
      send(link, {:link_in, self(), JSON.encode!(%{hello: hello})})
      {:ok, %{name: name}} = Link.connection(link)
      name
    end

    defp finished(ctx) do
      id = runs(ctx)
      turn(ctx, 1, ["brief"])
      pass(ctx)
      assert [%{reply_to: "brief"}] = told(ctx)
      id
    end

    # The bound is over for what is at rest now.
    defp later(ctx, ms \\ @subject_bound),
      do: Store.query(ctx.db, "UPDATE host_idle SET since = since - ?1", [ms])

    defp since(ctx, id) do
      case Store.select(ctx.db, "host_idle", [:since], "id = ?1", [id]) do
        [%{since: since}] -> since
        [] -> nil
      end
    end

    # What the instance ordered over the link.
    defp ends(ctx) do
      {:ok, orders} = Link.open_orders(ctx.link)
      sql = "SELECT body FROM link_orders WHERE kind = 'end' ORDER BY n"
      bodies = for [body] <- Store.query(ctx.db, sql, []), do: JSON.decode!(body)
      assert length(orders) == length(bodies)
      bodies
    end

    # `held` are the commands that the node names, or its other cause, nil for a node of an older build.
    defp stale(ctx, held \\ nil) do
      order = %{agent: "a", kind: "end", fence: 1, body: %{"how" => "own"}}

      body =
        case held do
          nil -> %{}
          cause when is_atom(cause) -> %{"cause" => to_string(cause)}
          commands -> %{"cause" => "commands", "commands" => commands}
        end

      fact(ctx, "refused", Map.put(body, "reason", "stale"), order)
    end

    defp message(ctx) do
      {:ok, {:queued, id}} =
        Mailbox.notify(ctx.given.mailbox, "a", "One more.", key: "more", mode: :next_turn)

      Table.get(ctx.table, id)
    end

    test "once it was at rest for the bound, one end goes out with the connection's name", ctx do
      {ctx, name} = linked(ctx)
      id = finished(ctx)
      later(ctx, @subject_bound - 60_000)
      pass(ctx)
      assert ends(ctx) == []

      later(ctx, 60_000)
      log = capture_log(fn -> pass(ctx) end)
      assert ends(ctx) == [%{"how" => "own", "connection" => name}]
      refute log =~ name
      # The seat counts until the node tells the end.
      assert %{state: "ordered", ending: "own", seat: true} = HostSeats.get(ctx.db, id)

      later(ctx)
      pass(ctx)
      assert [_] = ends(ctx)

      fact(ctx, "done", %{}, %{agent: "a", kind: "end", fence: 1, body: %{"how" => "own"}})
      assert %{state: "over", reason: "ended", seat: false} = HostSeats.get(ctx.db, id)
    end

    test "rule 2: a message begins the bound again when it is stored, and is open until its turn",
         ctx do
      {ctx, _} = linked(ctx)
      id = finished(ctx)
      later(ctx)
      %{id: row, uuid: uuid} = message(ctx)
      pass(ctx)
      assert {ends(ctx), since(ctx, id)} == {[], nil}

      # Delivered, and no turn names it yet.
      Table.update(ctx.table, row, status: "delivered")
      went_in(ctx, uuid)
      pass(ctx)
      assert since(ctx, id) == nil

      turn(ctx, 2, [uuid])
      pass(ctx)
      assert since(ctx, id) != nil and ends(ctx) == []
      later(ctx)
      pass(ctx)
      assert [_] = ends(ctx)
    end

    test "a message that came and was answered between two passes begins it again too", ctx do
      {ctx, _} = linked(ctx)
      finished(ctx)
      later(ctx)
      uuid = Stream.uuid()
      went_in(ctx, uuid)
      turn(ctx, 2, [uuid])
      pass(ctx)
      assert ends(ctx) == []
    end

    test "rule 3, StoredUnseen: the transaction that writes the end looks once more", ctx do
      {ctx, name} = linked(ctx)
      id = finished(ctx)
      later(ctx)
      now = System.os_time(:millisecond)
      assert {:due, key} = HostIdle.look(ctx.db, id, false, @subject_bound, now)
      message(ctx)

      assert Link.write(ctx.link, &HostIdle.order(&1, id, key, name)) == {:refused, :changed}
      assert ends(ctx) == []
      assert %{ending: nil} = HostSeats.get(ctx.db, id)
    end

    test "WorkUnseen: an open run, wait or call holds the bound back, and it begins again after",
         ctx do
      {ctx, _} = linked(ctx)
      id = finished(ctx)

      for open <- [
            [runs: open(["run-7"])],
            [runs: open(["wait:12"])],
            [run_ends: fn _, _ -> {:ok, ["run-7"]} end],
            [calls: fn _, "mac", "a", 1 -> ["c1"] end]
          ] do
        later(ctx)
        pass(ctx, open)
        assert {ends(ctx), since(ctx, id)} == {[], nil}
        pass(ctx)
        assert since(ctx, id) != nil and ends(ctx) == []
      end
    end

    test "rule 3: a call that opened since the first look holds the end back", ctx do
      {ctx, _} = linked(ctx)
      finished(ctx)
      later(ctx)
      looks = :counters.new(1, [])

      calls = fn _, "mac", "a", 1 ->
        :counters.add(looks, 1, 1)
        if :counters.get(looks, 1) == 1, do: [], else: ["c1"]
      end

      pass(ctx, calls: calls)
      assert :counters.get(looks, 1) == 2
      assert ends(ctx) == []
    end

    test "a clock that was set back begins the bound again", ctx do
      {ctx, _} = linked(ctx)
      id = finished(ctx)
      later(ctx, -@subject_bound)
      ahead = since(ctx, id)
      pass(ctx)
      assert since(ctx, id) < ahead
    end

    test "HeldEnds: a held report keeps the agent", ctx do
      {ctx, _} = linked(ctx)
      id = runs(ctx)
      turn(ctx, 1, ["brief"])
      pass(ctx, runs: open(["run-7"]))
      assert %{held: held} = HostReports.kept(ctx.db, id)
      assert held != nil
      assert HostIdle.look(ctx.db, id, false, @subject_bound, 0) == :wait
      assert since(ctx, id) == nil
    end

    test "rule 6: after `stale` the bound begins again in full, and nobody is told", ctx do
      {ctx, _} = linked(ctx)
      id = finished(ctx)
      later(ctx)
      pass(ctx)
      # Not the whole rows: `Mailbox` writes its tries to deliver into them.
      before = Enum.map(told(ctx), & &1.id)
      stale(ctx)
      assert %{ending: nil, doubt: nil, state: "ordered"} = HostSeats.get(ctx.db, id)
      assert HostSeats.Symptoms.read(ctx.db) == []

      assert [[nil]] = Store.query(ctx.db, "SELECT end_outcome FROM host_agents", [])

      # However often the link comes and goes, there is one end for each bound.
      for _ <- 1..3 do
        greet(ctx.link)
        pass(ctx)
        assert [_] = ends(ctx)
      end

      assert Enum.map(told(ctx), & &1.id) == before
      later(ctx)
      name = greet(ctx.link)
      pass(ctx)
      assert [_, %{"connection" => ^name}] = ends(ctx)
    end

    test "rules 4 and 7: none goes out with no connection, nor to a node that does not know it",
         ctx do
      id = finished(ctx)
      later(ctx)
      pass(ctx)
      {ctx, _} = linked(ctx, [])
      pass(ctx)
      assert ends(ctx) == []
      assert %{ending: nil} = HostSeats.get(ctx.db, id)

      :ok = Link.connect(ctx.link, self())
      pass(ctx)
      assert ends(ctx) == []

      # The agent was idle all the time, so the bound is over.
      greet(ctx.link)
      pass(ctx)
      assert [_] = ends(ctx)
    end

    @subject_stay 3_600_000
    # The last part of it: longer than a test's own steps take on a loaded host.
    @subject_rest 600_000

    # One more own end that the node refuses, and `ms` before it the last one.
    defp again(ctx, ms, held) do
      later(ctx)
      pass(ctx)

      for [id, busy] when busy != nil <-
            Store.query(ctx.db, "SELECT id, busy FROM host_seats", []) do
        back = fn {id, c} -> {id, %{c | "since" => c["since"] - ms, "at" => c["at"] - ms}} end
        busy = Map.update!(JSON.decode!(busy), "of", &Map.new(&1, back))
        Store.update(ctx.db, "host_seats", id, busy: JSON.encode!(busy))
      end

      stale(ctx, held)
      pass(ctx)
    end

    defp notices(ctx), do: for(%{kind: "notice", text: text} <- told(ctx), do: text)

    defp busy(ctx),
      do: for(%{kind: "host_busy"} = s <- HostSeats.Symptoms.read(ctx.db), do: s.evidence.why)

    @tests ["t1", "mix test"]

    test "rule 10: the parent is told of a command once it held the end for the bound", ctx do
      {ctx, _} = linked(ctx)
      finished(ctx)
      again(ctx, 0, [@tests])
      again(ctx, @subject_stay - @subject_rest, [@tests])
      assert {notices(ctx), busy(ctx)} == {[], []}

      again(ctx, @subject_rest, [@tests])
      assert [text] = notices(ctx)
      assert text =~ "at least 60 minutes: its command `mix test` still runs there."
      assert busy(ctx) == [["mix test"]]

      again(ctx, @subject_stay, [@tests])
      assert {[^text], [["mix test"]]} = {notices(ctx), busy(ctx)}
    end

    test "rule 10: a command that is not named any more, and another one, begin the time again",
         ctx do
      {ctx, _} = linked(ctx)
      finished(ctx)
      again(ctx, 0, [@tests])
      again(ctx, 1_800_000, :login)
      again(ctx, 1_800_000, [@tests])
      again(ctx, 1_800_000, [["t2", nil]])
      again(ctx, 1_800_000, [["t2", nil], @tests])
      assert {notices(ctx), busy(ctx)} == {[], []}
      again(ctx, 1_800_000, [["t2", nil], @tests])
      assert [text] = notices(ctx)
      assert text =~ "its command `t2` still runs"
    end

    test "rule 10: new work begins the time again, and a command is told once", ctx do
      {ctx, _} = linked(ctx)
      finished(ctx)
      again(ctx, 0, [@tests])
      again(ctx, @subject_stay, [@tests])
      assert {[_], [_]} = {notices(ctx), busy(ctx)}

      turn(ctx, 2, ["later"])
      pass(ctx)
      assert busy(ctx) == []

      again(ctx, @subject_stay, [@tests])
      again(ctx, @subject_stay - @subject_rest, [@tests])
      assert busy(ctx) == []
      again(ctx, @subject_rest, [@tests])
      assert {[_], [["mix test"]]} = {notices(ctx), busy(ctx)}
    end

    test "rule 10: with a node that names no command, all its refusals count", ctx do
      {ctx, _} = linked(ctx)
      finished(ctx)
      again(ctx, 0, nil)
      again(ctx, @subject_stay - @subject_rest, nil)
      assert {notices(ctx), busy(ctx)} == {[], []}
      again(ctx, @subject_rest, nil)
      assert [text] = notices(ctx)
      assert text =~ "at least 60 minutes, for a reason the host does not say."
      assert busy(ctx) == [[nil]]
    end

    test "rule 10, PassingCounts: cuts and messages behind the end never add up", ctx do
      {ctx, _} = linked(ctx)
      finished(ctx)
      for _ <- 1..4, do: again(ctx, @subject_stay, :passing)
      assert {notices(ctx), busy(ctx)} == {[], []}

      # Nor do they put off what lasts.
      again(ctx, 0, [@tests])
      for _ <- 1..4, do: again(ctx, @subject_stay, :passing)
      assert {notices(ctx), busy(ctx)} == {[], []}
      again(ctx, 0, [@tests])
      assert {[_], [["mix test"]]} = {notices(ctx), busy(ctx)}
    end

    test "rule 10: a login lost after the report is told once it held the end for the bound",
         ctx do
      {ctx, _} = linked(ctx)
      finished(ctx)
      turn(ctx, 2, ["later"], %{"error" => "authentication_failed", "is_error" => true})
      pass(ctx)
      again(ctx, 0, :login)
      again(ctx, @subject_stay - @subject_rest, :login)
      # Only the sender of that message got its turn.
      assert {notices(ctx), busy(ctx)} == {[], []}

      again(ctx, @subject_rest, :login)
      assert [text] = notices(ctx)
      assert text =~ "at least 60 minutes: its last turn found its account's login there lost."
      assert busy(ctx) == [["login"]]

      turn(ctx, 3, ["go on"])
      pass(ctx)
      assert {[_], []} = {notices(ctx), busy(ctx)}
    end

    test "rule 10: the symptom passes once the agent is over", ctx do
      {ctx, _} = linked(ctx)
      finished(ctx)
      again(ctx, 0, [@tests])
      again(ctx, @subject_stay, [@tests])
      assert [_] = busy(ctx)
      fact(ctx, "done", %{}, %{agent: "a", kind: "end", fence: 1, body: %{"how" => "now"}})
      assert busy(ctx) == []
    end

    test "rule 8, OwnSwallows: an end that is asked for goes out beside an own one", ctx do
      {ctx, _} = linked(ctx)
      id = finished(ctx)
      later(ctx)
      pass(ctx)

      assert [%{kind: "end", body: %{"how" => "after_messages"}}] =
               write(ctx, &HostSeats.stop(&1, id, :after_messages))

      stale(ctx)
      assert %{ending: "after_messages", doubt: nil} = HostSeats.get(ctx.db, id)
    end

    test "rule 8: a give-up orders its end beside an own one", ctx do
      {ctx, _} = linked(ctx)
      id = finished(ctx)
      later(ctx)
      pass(ctx)

      assert [%{kind: "end", body: %{"how" => "now"}}] =
               write(ctx, &HostSeats.give_up(&1, id))
    end

    test "a process that is gone while the own end is on its way is not resumed", ctx do
      {ctx, _} = linked(ctx)
      id = finished(ctx)
      later(ctx)
      pass(ctx)
      gone(ctx)
      assert %{state: "over", reason: "gone"} = HostSeats.get(ctx.db, id)
    end

    test "a removal of the host closes an own end that is on its way", ctx do
      {ctx, _} = linked(ctx)
      id = finished(ctx)
      later(ctx)
      pass(ctx)
      {:ok, closes} = Removals.shown(ctx.db, ctx.link, "mac")
      assert [%{kind: "end", agent: "a"}] = closes.orders
      counts = Map.new(closes, fn {kind, items} -> {kind, length(items)} end)
      opts = [counts: counts, who: "sam", calls: fn _, _ -> [] end]
      assert {:ok, _} = Removals.remove(ctx.link, "mac", opts)
      assert {:ok, []} = Link.open_orders(ctx.link)
      assert %{state: "over", seat: false} = HostSeats.get(ctx.db, id)
      pass(ctx)
      assert since(ctx, id) == nil
    end

    test "a start with no seat row is looked at no more", ctx do
      {ctx, _} = linked(ctx)
      id = finished(ctx)
      assert since(ctx, id) != nil
      Store.query(ctx.db, "DELETE FROM host_seats WHERE id = ?1", [id])
      refute capture_log(fn -> pass(ctx) end) =~ "start #{id}"
      assert since(ctx, id) == nil
    end

    test "a finished one is listed with its host and since when, until its end is told", ctx do
      {ctx, _} = linked(ctx)
      id = runs(ctx)
      assert HostIdle.finished(ctx.db) == []
      turn(ctx, 1, ["brief"])
      assert HostIdle.finished(ctx.db) == []
      pass(ctx)
      [[at]] = Store.query(ctx.db, "SELECT max(at) FROM host_turns", [])
      one = %{start_id: id, agent: "a", host: "mac", parent: "main", since: at, ending: nil}
      assert HostIdle.finished(ctx.db) == [one]

      later(ctx)
      pass(ctx)
      assert HostIdle.finished(ctx.db) == [%{one | ending: "own"}]
      # `stale` begins the bound again, and it was idle all the same.
      stale(ctx)
      assert HostIdle.finished(ctx.db) == [one]
      write(ctx, &HostSeats.stop(&1, id, :now))
      Store.update(ctx.db, "host_seats", id, doubt: JSON.encode!(["left", 3, "not_dead"]))
      assert [%{since: ^at, ending: "now"}] = HostIdle.finished(ctx.db)
      Store.update(ctx.db, "host_seats", id, lost: 1)
      assert HostIdle.finished(ctx.db) == []
      Store.update(ctx.db, "host_seats", id, lost: 0)
      fact(ctx, "done", %{}, %{agent: "a", kind: "end", fence: 1, body: %{"how" => "now"}})
      assert HostIdle.finished(ctx.db) == []
    end

    test "one with a message on its way is not finished", ctx do
      {ctx, _} = linked(ctx)
      finished(ctx)
      message(ctx)
      assert HostIdle.finished(ctx.db) == []
    end

    # What an end of `a` by its parent, or the operator, meets.
    defp judged(ctx, fix) do
      by = HostEnds.by(ctx.db, ctx.given.link, "a", &send(self(), {:cue, &1}))
      {:ok, state} = by.state.()
      with :ok <- by.check.(fix, state), do: by.fix.(fix, state)
    end

    defp early({:refused, {:report, report, %{why: why, next: <<_, _::binary>>}}}),
      do: {report, why}

    test "an end by the parent: not in a turn, nor with a message or a held report", ctx do
      {ctx, _} = linked(ctx)
      runs(ctx)
      id = HostSeats.newest(ctx.db, "mac", "a").id
      assert early(judged(ctx, {:end, :unreported})) == {"none", "turn"}
      turn(ctx, 1, ["brief"])
      pass(ctx)
      message(ctx)
      assert early(judged(ctx, :end)) == {"taken", "message"}
      assert %{ending: nil} = HostSeats.get(ctx.db, id)
      assert {:ok, %{end: :ordered, host: "mac"}} = judged(ctx, {:end, :force})
      assert_received {:cue, %{topic: "host_agents:mac", ids: ["a"]}}
      assert judged(ctx, {:end, :force}) == {:ok, {:on_its_way, "mac"}}
    end

    test "an end by the parent waits for a report that is held, unless it is forced", ctx do
      {ctx, _} = linked(ctx)
      runs(ctx)
      turn(ctx, 1, ["brief"])
      pass(ctx, runs: open(["run-7"]))
      assert early(judged(ctx, {:end, :unreported})) == {"none", "held"}
      assert {:ok, %{end: :ordered}} = judged(ctx, {:end, :force})
    end

    test "a finished one ends at its parent's word, and again after an end that came to nothing",
         ctx do
      {ctx, _} = linked(ctx)
      id = finished(ctx)
      assert {:ok, %{end: :ordered, earlier: nil}} = judged(ctx, :end)
      assert [%{"how" => "now"}] = ends(ctx)
      assert judged(ctx, :end) == {:ok, {:on_its_way, "mac"}}

      doubt = JSON.encode!(["refused", "busy"])
      Store.update(ctx.db, "host_seats", id, doubt: doubt, doubted: 7)
      assert {:ok, %{end: :ordered, earlier: ["refused", "busy"]}} = judged(ctx, :end)
      Store.update(ctx.db, "host_seats", id, lost: 1)
      assert judged(ctx, {:end, :force}) == {:refused, {:store_lost, "mac"}}
      Store.update(ctx.db, "host_seats", id, lost: 0, state: "over")
      assert judged(ctx, :end) == {:ok, :already_stopped}
    end

    test "an end by the parent beside an own one: one order `now`, and the parent hears nothing twice",
         ctx do
      {ctx, _} = linked(ctx)
      id = finished(ctx)
      later(ctx)
      pass(ctx)
      assert %{ending: "own"} = HostSeats.get(ctx.db, id)
      # Ids alone: the Mailbox writes its own try on a row at any time.
      before = Enum.map(told(ctx), & &1.id)
      assert {:ok, %{end: :ordered}} = judged(ctx, :end)
      assert judged(ctx, :end) == {:ok, {:on_its_way, "mac"}}
      assert ["now"] = for(%{"how" => "now"} <- ends(ctx), do: "now")

      gone(ctx)
      assert %{state: "over"} = HostSeats.get(ctx.db, id)
      fact(ctx, "done", %{}, %{agent: "a", kind: "end", fence: 1, body: %{"how" => "now"}})
      pass(ctx)
      assert Enum.map(told(ctx), & &1.id) == before
      assert judged(ctx, :end) == {:ok, :already_stopped}
    end

    test "an end with no report needs the parent's word, and one with no link is refused", ctx do
      runs(ctx)
      # A turn that stopped at a limit is no report.
      turn(ctx, 1, ["brief"], %{"stopped" => "limit"})
      assert early(judged(ctx, :end)) == {"none", "none"}
      assert judged(ctx, {:end, :unreported}) == {:refused, {:no_link, "mac"}}
    end

    test "what it was told first: its brief, and the word of its resume", ctx do
      id = runs(ctx)
      assert %{brief: @brief, word: nil} = HostEnds.told(ctx.db, "mac", "a")
      assert HostEnds.told(ctx.db, "mac", "b") == nil
      gone(ctx)
      {:ok, %{use: use}} = Starts.again(ctx.db, id)
      {:ok, _} = Starts.marked(ctx.db, id, {use, :marked})
      order(ctx, id)
      word = Rules.word(id)["text"]
      assert %{brief: @brief, word: ^word} = HostEnds.told(ctx.db, "mac", "a")
    end

    test "the refusal at a parent's cap names the finished ones on a host", ctx do
      {ctx, _} = linked(ctx)
      finished(ctx)
      on_host = %{db: ctx.db}
      others = [%{name: "a", why: :finished}]

      assert OnHost.fits(on_host, ctx.db, {"b", "main"}, [{"b", :new}], 1) ==
               {:refused, {:cap, 1, others}}

      start = %{host: "mac", name: "b", project: "app", branch: "unit/b", parent: "main"}
      start = Map.merge(start, %{base: String.duplicate("a", 40), account: "work", model: "opus"})
      start = Map.merge(start, %{effort: nil, meta: nil, permission_mode: "manual"})

      start =
        Map.merge(start, %{viewer: {200, 50}, variables: %{}, brief_uuid: "u", brief: "Go."})

      assert OnHost.ask(on_host, start, [], fn _ -> false end, 1, fn -> :ok end) ==
               {:refused, {:cap, 1, others}}
    end
  end
end
