defmodule CodingAgentFramework.Transcripts.TurnCostsTest do
  # A turn's cost rows as a real `Transcripts` writes them with its fold (F-487).
  use ExUnit.Case, async: true

  alias CodingAgentFramework.{InjectedTurns, Store, TestHost, Transcripts, TurnCosts}
  alias CodingAgentFramework.Transcripts.{Fold, Table}
  alias CodingAgentFramework.TurnCosts.Fold, as: TurnFold

  defp line(map), do: JSON.encode!(map) <> "\n"

  defp prompt(uuid, text),
    do: line(%{type: "user", uuid: uuid, message: %{role: "user", content: text}})

  # One API message's line: its usage so far, and its content block.
  defp assistant(msg, block, output, at \\ "2026-12-01T10:00:00.000Z"),
    do:
      line(%{
        type: "assistant",
        timestamp: at,
        message: %{
          id: msg,
          model: "claude-opus-5-5",
          content: [block],
          usage: %{
            input_tokens: 10,
            output_tokens: output,
            cache_read_input_tokens: 100,
            cache_creation_input_tokens: 5
          }
        }
      })

  defp text(t), do: %{type: "text", text: t}
  defp call(id, name), do: %{type: "tool_use", id: id, name: name, input: %{}}

  defp result(id, content),
    do:
      line(%{
        type: "user",
        message: %{content: [%{type: "tool_result", tool_use_id: id, content: content}]}
      })

  defp meta(tool_use), do: JSON.encode!(%{agentType: "Explore", toolUseId: tool_use})

  setup do
    dir = TestHost.test_dir()
    me = self()
    db = Path.join(dir, "caf.db")

    opts = [
      programs: TestHost.programs(),
      accounts: ["a"],
      db: db,
      notify: &send(me, {:cue, &1})
    ]

    {:ok, t} = Transcripts.start_link(opts)
    %{dir: dir, db: db, path: Path.join(dir, "s1.jsonl"), opts: opts, t: t}
  end

  defp read(ctx), do: {:ok, %{failed: []}} = Transcripts.read(ctx.t, [{"a", "s1", ctx.path}])

  defp rows(ctx, query \\ []) do
    {:ok, %{rows: rows}} = TurnCosts.read(ctx.db, query)
    Enum.sort_by(rows, & &1.id)
  end

  test "a message cut across two reads is one row with its last line's usage", ctx do
    File.write!(
      ctx.path,
      prompt("u1", "go") <>
        assistant("m1", text("Reading."), 3) <> assistant("m1", call("t1", "Read"), 4)
    )

    read(ctx)
    assert [%{message_id: "m1", output: 4, tools: ["Read"]}] = rows(ctx)
    assert_receive {:cue, %{topic: "turn_costs:test", ids: [id]}}

    File.write!(ctx.path, assistant("m1", call("t2", "Bash"), 9), [:append])
    read(ctx)

    assert [%{id: ^id, output: 9, input: 10, cache_read: 100, cache_write: 5} = row] = rows(ctx)
    assert row.tools == ["Read", "Bash"]
    assert {row.model, row.at} == {"claude-opus-5-5", 1_796_119_200_000}
    assert_receive {:cue, %{topic: "turn_costs:test", ids: [^id]}}
  end

  test "a session moved to another account keeps one row per turn, under the account it ran on",
       ctx do
    File.write!(
      ctx.path,
      prompt("u1", "go") <>
        assistant("m1", call("t1", "Read"), 4) <>
        result("t1", "abc") <> assistant("m2", call("t2", "Read"), 2)
    )

    read(ctx)
    before = rows(ctx)
    assert [%{message_id: "m1", account: "a"}, %{message_id: "m2", account: "a"}] = before

    # The old process wrote m2's last line after the last read there, and then the move copied
    # the file; the new process goes on in the copy.
    [from, to] = for a <- ["a", "b"], do: Path.join(ctx.dir, a)
    {:ok, source} = Transcripts.path(from, "/srv/app", "s1")
    {:ok, copy} = Transcripts.path(to, "/srv/app", "s1")
    File.mkdir_p!(Path.dirname(source))
    File.write!(ctx.path, assistant("m2", call("t3", "Bash"), 9), [:append])
    File.cp!(ctx.path, source)
    :ok = Transcripts.Copy.copy(from, to, "/srv/app", "s1")
    File.write!(copy, result("t3", "abcd") <> assistant("m3", text("Done."), 5), [:append])
    {:ok, %{failed: []}} = Transcripts.read(ctx.t, [{"b", "s1", copy}])

    assert [m1, m2, m3] = rows(ctx)
    assert m1 == hd(before)
    assert {m2.account, m2.output, m2.tools, m2.result_bytes} == {"a", 9, ["Read", "Bash"], 6}
    assert {m3.account, m3.message_id} == {"b", "m3"}

    # The file left behind is read later: nothing goes back.
    read(ctx)

    assert Enum.map(rows(ctx), &Map.delete(&1, :written_at)) ==
             Enum.map([m1, m2, m3], &Map.delete(&1, :written_at))

    {:ok, %{groups: groups}} = TurnCosts.read(ctx.db, group_by: [:account])

    assert Map.new(groups, &{&1.key.account, {&1.turns, &1.output}}) == %{
             "a" => {2, 13},
             "b" => {1, 5}
           }
  end

  @keyed_by_account Path.join(
                      __DIR__,
                      "../../caf_turn_costs/test/fixtures/keyed_by_account.sql"
                    )

  test "a file keyed by account is copied while the part works, and a failed step ends nothing",
       ctx do
    path = Path.join(ctx.dir, "old.db")
    {:ok, db} = Store.open(path, File.read!(@keyed_by_account))

    for {account, message} <- [{"a", "m0"}, {"a", "m1"}, {"b", "m0"}, {"b", "m1"}] do
      Store.insert(db, "turn_costs",
        host: "test",
        account: account,
        session_id: "s1",
        message_id: message,
        at: 1,
        input: 1,
        output: 2,
        cache_read: 0,
        cache_write: 0,
        cause_kind: "operator",
        tools: "[]",
        partial: 0,
        written_at: 1
      )
    end

    # Every step fails while this stands: m0 is in the first one.
    {:ok, db} = Table.open_writer(path)

    Store.query(
      db,
      "CREATE TRIGGER held BEFORE INSERT ON turn_costs WHEN new.message_id = 'm0' " <>
        "BEGIN SELECT RAISE(ABORT, 'held'); END",
      []
    )

    log =
      CodingAgentFramework.TestLog.capture_log(fn ->
        {:ok, t} = Transcripts.start_link(Keyword.put(ctx.opts, :db, path))
        File.write!(ctx.path, prompt("u1", "go") <> assistant("m1", text("Done."), 9))
        {:ok, %{failed: []}} = Transcripts.read(t, [{"b", "s1", ctx.path}])

        # The part answered with the copy not begun, and the turn it wrote kept its account.
        assert {:ok, %{rows: [row], partial: true}} = TurnCosts.read(path, [])
        assert {row.message_id, row.account, row.output} == {"m1", "a", 9}
        send(self(), {:part, t})
      end)

    assert_received {:part, t}
    assert log =~ "cannot copy the older turn costs"

    Store.query(db, "DROP TRIGGER held", [])
    send(t, :copy_turns)
    assert_receive {:cue, cue} when cue == %{topic: "turn_costs:test"}

    assert {:ok, %{rows: rows, partial: false}} = TurnCosts.read(path, [])

    assert Enum.sort(for r <- rows, do: {r.message_id, r.account, r.output}) ==
             [{"m0", "a", 2}, {"m1", "a", 9}]
  end

  test "a restart reads on from the stored fold with no doubles", ctx do
    File.write!(ctx.path, prompt("u1", "go") <> assistant("m1", call("t1", "Read"), 2))
    read(ctx)
    GenServer.stop(ctx.t)

    {:ok, t} = Transcripts.start_link(ctx.opts)
    File.write!(ctx.path, result("t1", "abc") <> assistant("m2", text("Done."), 5), [:append])
    {:ok, %{failed: []}} = Transcripts.read(t, [{"a", "s1", ctx.path}])
    {:ok, %{failed: []}} = Transcripts.read(t)

    assert [%{message_id: "m1", result_bytes: 5}, %{message_id: "m2"}] = rows(ctx)
  end

  test "the rows and the fold are saved in one transaction: a failed row write saves neither",
       ctx do
    File.write!(ctx.path, prompt("u1", "go") <> assistant("m1", text("Hi."), 2))
    read(ctx)
    {:ok, db} = Table.open(ctx.db)
    [before] = Store.select(db, "transcripts_sessions", [:fold], "1 = 1", [])

    # The write of the turn rows fails inside the transaction: the fold's put is rolled back.
    Store.query(db, "DROP TABLE turn_tools", [])
    fold = Table.load_fold(before.fold)
    taken = %{rows: [], results: [{"t9", 3}]}

    puts = [
      {"a", [{"s1", %{path: ctx.path, fold: %{fold | offset: 999}, rewrites: 0, problem: nil}}]}
    ]

    assert_raise MatchError, fn -> Table.write(db, "test", puts, 1, [{"a", "s1", taken}]) end
    assert [^before] = Store.select(db, "transcripts_sessions", [:fold], "1 = 1", [])
  end

  test "each cause, from the chain's prompt; a chain of tool results keeps its cause", ctx do
    File.write!(
      ctx.path,
      prompt("u1", "Start here. [delivery d-0]") <>
        assistant("m1", text("ok"), 1) <>
        prompt("u2", "Review it.\n\n[delivery d-1]") <>
        assistant("m2", call("t1", "Read"), 1) <>
        result("t1", "file text") <>
        assistant("m3", call("t2", "Bash"), 1) <>
        result("t2", "out") <>
        assistant("m4", text("Done."), 1) <>
        prompt("u3", "[framework] a message is waiting for you. [wake w-1]") <>
        assistant("m5", text("ok"), 1) <>
        prompt("u4", "what now?") <>
        assistant("m6", text("ok"), 1) <>
        line(%{type: "user", message: %{content: [text("[Request interrupted by user]")]}}) <>
        assistant("m7", text("stopped"), 1)
    )

    read(ctx)

    assert Enum.map(rows(ctx), &{&1.message_id, &1.cause_kind, &1.cause_id, &1.chain}) == [
             {"m1", "start", "d-0", "u1"},
             {"m2", "message", "d-1", "u2"},
             {"m3", "message", "d-1", "u2"},
             {"m4", "message", "d-1", "u2"},
             {"m5", "wake", "w-1", "u3"},
             {"m6", "operator", nil, "u4"},
             {"m7", "operator", nil, "u4"}
           ]
  end

  # What `woken/0`'s turns are: `{message, cause_kind, cause_id, chain}`.
  @woken [
    {"m1", "start", "d-0", "u1"},
    {"m2", "message", "d-1", "u2"},
    {"m3", "message", "d-1", "u2"},
    {"m4", "task", "b7q2x9", "u3"},
    {"m5", "hook", "Stop", "u4"},
    {"m6", "compact", nil, "u5"},
    {"m7", "operator_pasted", nil, "u6"},
    {"m8", "operator", nil, "u7"},
    {"m9", "unknown", nil, "u8"},
    {"m10", "peer", nil, "u9"}
  ]

  # Every line that begins a turn, in Claude Code 2.1.322's shapes (`priv/injected/SOURCES.md`;
  # the paste as a main session measured it, F-736), each followed by one API message.
  defp woken do
    block = &InjectedTurns.read/1
    notice = &line(%{type: "user", uuid: &1, message: %{role: "user", content: &2}})
    report = "From app-unit (report): Done. [delivery d-1]"
    waiter = String.replace(block.("stop_hook_feedback"), "Add the test before you stop.", report)

    queued =
      line(%{
        type: "attachment",
        attachment: %{type: "queued_command", prompt: block.("task_notification")}
      })

    compact =
      line(%{
        type: "user",
        uuid: "u5",
        isCompactSummary: true,
        message: %{role: "user", content: "Summary: I was told [delivery d-1] earlier."}
      })

    [
      prompt("u1", "Start here. [delivery d-0]"),
      notice.("u2", waiter),
      queued,
      notice.("u3", block.("task_notification")),
      notice.("u4", block.("stop_hook_feedback")),
      compact,
      prompt("u6", ~s(<pasted_content id="p1">a log</pasted_content id="p1">)),
      prompt("u7", ~s(Look: <pasted_content id="p2">a log</pasted_content id="p2">)),
      prompt("u8", "<system-reminder>\nA note.\n</system-reminder>"),
      prompt("u9", block.("cross_session_message"))
    ]
    |> Enum.with_index(1)
    |> Enum.map_join(fn {l, i} -> l <> assistant("m#{i}", text("ok"), 1) end)
  end

  test "each line that begins a turn begins a chain with the cause its shape gives", ctx do
    File.write!(ctx.path, woken())
    {:ok, db} = Table.open(ctx.db)
    Store.query(db, "CREATE TABLE messages (id INTEGER PRIMARY KEY, uuid TEXT, kind TEXT)", [])
    Store.insert(db, "messages", uuid: "d-0", kind: "brief")
    Store.insert(db, "messages", uuid: "d-1", kind: "reply")
    read(ctx)

    assert Enum.map(rows(ctx), &{&1.message_id, &1.cause_kind, &1.cause_id, &1.chain})
           |> Enum.sort() == Enum.sort(@woken)

    {:ok, %{groups: groups}} = TurnCosts.read(ctx.db, group_by: [:cause_kind, :message_kind])
    by = Map.new(groups, &{{&1.key.cause_kind, &1.key.message_kind}, &1.turns})
    assert by[{"start", "brief"}] == 1 and by[{"message", "reply"}] == 2
    assert by[{"task", nil}] == 1 and map_size(by) == 9

    assert {:ok, %{rows: [%{message_id: "m5"}]}} = TurnCosts.read(ctx.db, cause_kind: "hook")
  end

  test "a fold read again from the file's start relabels the rows an older fold wrote", ctx do
    {:ok, db} = Table.open(ctx.db)

    old =
      for i <- 1..10 do
        %{message_id: "m#{i}", at: i, model: "x", subagent: nil, chain: "u1"}
        |> Map.merge(%{cause_kind: "operator", cause_id: nil, tools: [], calls: []})
        |> Map.merge(%{input: 1, output: 1, cache_read: 0, cache_write: 0, partial: false})
      end

    Store.transaction(db, fn ->
      TurnCosts.write(db, "test", "a", "s1", %{rows: old, results: []})
    end)

    # The refold command of F-736's build note, as a test runs it.
    {:ok, fold} = Fold.take_from(0, woken())
    {taken, _} = TurnFold.take(fold.costs)
    Store.transaction(db, fn -> TurnCosts.write(db, "test", "a", "s1", taken) end)

    assert Enum.map(rows(ctx), &{&1.message_id, &1.cause_kind, &1.cause_id, &1.chain})
           |> Enum.sort() == Enum.sort(@woken)
  end

  test "a result's bytes are filled once it lands, in a later read", ctx do
    File.write!(ctx.path, prompt("u1", "go") <> assistant("m1", call("t1", "Read"), 2))
    read(ctx)
    assert [%{result_bytes: nil}] = rows(ctx)

    File.write!(ctx.path, result("t1", [%{type: "text", text: "twelve bytes"}]), [:append])
    read(ctx)
    bytes = byte_size(JSON.encode!([%{type: "text", text: "twelve bytes"}]))
    assert [%{result_bytes: ^bytes}] = rows(ctx)
  end

  test "a subagent's turns are rows of their own, caused by the parent's call", ctx do
    dir = Path.join([ctx.dir, "s1", "subagents"])
    File.mkdir_p!(dir)

    File.write!(
      ctx.path,
      prompt("u1", "go") <>
        assistant("m1", %{type: "tool_use", id: "t1", name: "Agent", input: %{}}, 1)
    )

    File.write!(Path.join(dir, "agent-g1.meta.json"), meta("t1"))

    File.write!(
      Path.join(dir, "agent-g1.jsonl"),
      prompt("su1", "look around") <>
        assistant("sm1", call("c1", "Grep"), 7) <> result("c1", "hit")
    )

    read(ctx)

    assert [main, sub] = rows(ctx)
    assert {main.subagent, main.cause_kind} == {nil, "start"}

    assert {sub.message_id, sub.subagent, sub.cause_kind, sub.cause_id, sub.chain} ==
             {"sm1", "g1", "subagent", "t1", "su1"}

    assert sub.result_bytes == byte_size(~s("hit"))
    assert [%{message_id: "sm1"}] = rows(ctx, subagent: true)
  end

  test "a rewritten file keeps the rows it gave; its new lines bring their own", ctx do
    File.write!(ctx.path, prompt("u1", "go") <> assistant("m1", text("one"), 2))
    read(ctx)
    File.write!(ctx.path, prompt("u9", "new") <> assistant("n1", text("two"), 3))
    read(ctx)

    assert {:ok, %{problem: "rewritten"}} = Transcripts.session(ctx.t, "a", "s1")
    assert Enum.map(rows(ctx), & &1.message_id) == ["m1", "n1"]
  end

  test "a bounded first read marks its rows partial and says so", ctx do
    GenServer.stop(ctx.t)
    {:ok, t} = Transcripts.start_link(Keyword.put(ctx.opts, :first_read, 300))
    old = prompt("u0", "long ago") <> assistant("m0", text(String.duplicate("x", 400)), 1)
    File.write!(ctx.path, old <> assistant("m1", text("recent"), 2))
    {:ok, %{failed: []}} = Transcripts.read(t, [{"a", "s1", ctx.path}])

    File.write!(ctx.path, prompt("u1", "next") <> assistant("m2", text("ok"), 1), [:append])
    {:ok, %{failed: []}} = Transcripts.read(t)

    assert Enum.map(rows(ctx), &{&1.message_id, &1.partial, &1.cause_kind}) == [
             {"m1", true, "unknown"},
             {"m2", false, "operator"}
           ]

    assert {:ok, %{partial: true}} = TurnCosts.read(ctx.db, [])

    assert {:ok, %{partial: false}} =
             TurnCosts.read(ctx.db, from: 1_796_119_200_000, cause_kind: "operator")
  end

  test "a row names the session's agent as the agents row has it when first written", ctx do
    {:ok, db} = Table.open(ctx.db)

    Store.query(
      db,
      "CREATE TABLE agents (id INTEGER PRIMARY KEY, host TEXT, name TEXT, parent TEXT, " <>
        "project TEXT, account TEXT, session_id TEXT, branch TEXT, worktree TEXT)",
      []
    )

    Store.insert(db, "agents",
      host: "test",
      name: "app-unit",
      parent: "app-main",
      project: "app",
      account: "a",
      session_id: "s1",
      branch: "framework/f-1",
      worktree: "/w/f-1"
    )

    File.write!(ctx.path, prompt("u1", "go") <> assistant("m1", text("ok"), 1))
    read(ctx)

    assert [%{agent: "app-unit", parent: "app-main", project: "app", branch: "framework/f-1"}] =
             rows(ctx)
  end
end
