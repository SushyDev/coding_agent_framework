defmodule CodingAgentFramework.OnceEndsTest do
  @moduledoc """
  How a call that took a one-time allow on a node ended (F-891, `Refusals.OnceEnds`), read by a
  real `Transcripts` from files the test writes as Claude Code writes them. Each settle is waited
  for by the facts its transaction answers.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Intake, Sessions, Store, Transcripts}
  alias CodingAgentFramework.Intake.Once
  alias CodingAgentFramework.Refusals.OnceEnds

  doctest OnceEnds

  @cwd "/work/app"
  @call "toolu_1"

  setup do
    dir = test_dir()
    path = Path.join(dir, "node.db")
    {:ok, db} = Intake.Table.open(path)
    {:ok, sdb} = Sessions.Table.open(path)
    {:ok, agents} = Sessions.Agents.open(path, "h")
    row = Sessions.Table.declare(sdb, "h", "builder", "app")
    now = System.os_time(:millisecond)
    fields = [account: "work", session_id: "s1", status: "running", cwd: @cwd]
    Sessions.Table.update(sdb, row, fields ++ [started_at: now - 1_000])
    opts = [programs: programs(host()), accounts: ["work"], db: Path.join(dir, "t.db")]
    transcripts = start_supervised!({Transcripts, opts})
    {:ok, file} = Transcripts.path(dir, @cwd, "s1")
    File.mkdir_p!(Path.dirname(file))
    c = %{dir: dir, path: path, db: db, sdb: sdb, agents: agents, row: row, now: now, log: file}
    {:ok, Map.put(c, :transcripts, transcripts)}
  end

  defp call(subagent),
    do: %{account: "work", session: "s1", subagent: subagent, tool: "Bash", input: %{"a" => 1}}

  defp take(c, subagent \\ nil) do
    id = Once.give(c.db, call(subagent), c.now + 600_000, c.now)
    {:ok, ^id} = Once.take(c.db, call(subagent), @call, c.now, c.now)
    id
  end

  defp ends(c, opts \\ []) do
    me = self()
    {:ok, db} = Intake.Table.open(c.path)

    write = fn fun ->
      facts = Store.transaction(db, fn -> fun.(db) end)
      send(me, {:facts, facts})
      {:ok, []}
    end

    own = [
      db: c.path,
      agents: c.agents,
      config_dir: fn "work" -> {:ok, c.dir} end,
      transcripts: c.transcripts,
      write: write,
      settled: fn -> send(me, :settled) end,
      # A tick would hide a cue that is not read.
      every: 60_000
    ]

    start_supervised!({OnceEnds, Keyword.merge(own, opts)})
  end

  defp read(ends) do
    OnceEnds.cue(ends, %{})
    :sys.get_state(ends, scaled(10_000))
  end

  defp line(kind, at, id \\ @call) do
    block = %{type: "tool_result", tool_use_id: id, content: "a text", is_error: kind != nil}
    time = at |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()
    line = %{type: "user", timestamp: time, message: %{role: "user", content: [block]}}
    JSON.encode!(if kind, do: Map.put(line, :toolDenialKind, kind), else: line) <> "\n"
  end

  defp state(c, id),
    do: hd(hd(Store.query(c.db, "SELECT state FROM intake_once WHERE id = ?1", [id])))

  defp facts do
    assert_receive {:facts, facts}, scaled(10_000)
    assert_receive :settled, scaled(10_000)
    facts
  end

  test "the call's own line settles the grant, and only a refusal gives it back", c do
    ends = ends(c)

    for {kind, state} <- [
          {"permission-rule", "free"},
          {"automode-blocked", "free"},
          {"automode-unavailable", "free"},
          {"automode-parsing-error", "free"},
          {nil, "used"},
          {"user-rejected", "unknown"},
          {"a-new-kind", "unknown"}
        ] do
      # Each case has the row and the file to itself.
      Store.query(c.db, "DELETE FROM intake_once", [])
      File.write!(c.log, "")
      id = take(c)
      read(ends)
      assert state(c, id) == "held"

      File.write!(c.log, line(nil, c.now + 5, "toolu_other") <> line(kind, c.now + 5))
      read(ends)
      facts = facts()
      assert {kind, state(c, id)} == {kind, state}
      assert length(facts) == if(state == "unknown", do: 1, else: 0)
    end
  end

  test "a line that comes in two parts is read once it is whole", c do
    {first, last} = String.split_at(line("permission-rule", c.now + 5), 40)
    File.write!(c.log, line(nil, c.now, "toolu_other") <> first)
    id = take(c)
    ends = ends(c)
    read(ends)
    assert state(c, id) == "held"
    File.write!(c.log, last, [:append])
    read(ends)
    assert facts() == []
    assert state(c, id) == "free"
  end

  test "a subagent's call is read in its own file", c do
    File.write!(c.log, line(nil, c.now + 5))
    id = take(c, "a1")
    ends = ends(c)
    read(ends)
    assert state(c, id) == "held"

    own = Path.join([Path.rootname(c.log, ".jsonl"), "subagents", "agent-a1.jsonl"])
    File.mkdir_p!(Path.dirname(own))
    File.write!(own, line("permission-rule", c.now + 5))
    read(ends)
    assert facts() == []
    assert state(c, id) == "free"
  end

  test "a process that is gone with no line leaves it unknown, and the fact has no input", c do
    id = take(c)
    ends = ends(c)
    read(ends)
    assert state(c, id) == "held"
    Sessions.Table.update(c.sdb, c.row, status: "stopped")
    read(ends)

    assert [%{agent: "builder", kind: "allow_unknown", fence: 0, body: body}] = facts()

    assert body == %{
             "grant" => id,
             "account" => "work",
             "session" => "s1",
             "call" => @call,
             "tool" => "Bash"
           }

    assert state(c, id) == "unknown"
  end

  test "a line the process wrote before it was gone still counts", c do
    File.write!(c.log, line("permission-rule", c.now + 5))
    id = take(c)
    Sessions.Table.update(c.sdb, c.row, status: "stopped")
    ends(c)
    assert facts() == []
    assert state(c, id) == "free"
  end

  test "a line that a later process wrote for the call is no evidence", c do
    id = take(c)
    Sessions.Table.update(c.sdb, c.row, started_at: c.now + 1_000)
    File.write!(c.log, line(nil, c.now + 1_500))
    ends(c)
    assert [%{kind: "allow_unknown"}] = facts()
    assert state(c, id) == "unknown"
  end

  test "a write that is not taken is tried again on the tick, and a restart reads anew", c do
    File.write!(c.log, line(nil, c.now + 5))
    id = take(c)
    me = self()

    refused = fn _fun ->
      send(me, :tried)
      {:unknown, :timeout}
    end

    log =
      CodingAgentFramework.TestLog.capture_log(fn ->
        ends(c, write: refused, every: 20)
        for _ <- 1..3, do: assert_receive(:tried, scaled(10_000))
        # Its stop ends the last try, so every line it writes is captured.
        stop_supervised!(OnceEnds)
      end)

    refute_received :settled
    assert state(c, id) == "held"
    # Logged once, by the grant's own id, since other tests log at the same time.
    assert length(String.split(log, "the one-time allow #{id} is not settled yet")) == 2

    ends(c)
    assert facts() == []
    assert state(c, id) == "used"
  end
end
