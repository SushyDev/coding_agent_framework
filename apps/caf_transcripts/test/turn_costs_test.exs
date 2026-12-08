defmodule CodingAgentFramework.Transcripts.TurnCostsTest do
  # A turn's cost rows as a real `Transcripts` writes them with its fold (F-487).
  use ExUnit.Case, async: true

  alias CodingAgentFramework.{Store, TestHost, Transcripts, TurnCosts}
  alias CodingAgentFramework.Transcripts.Table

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
