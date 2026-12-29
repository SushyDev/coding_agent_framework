defmodule CodingAgentFramework.RefusalsTest do
  @moduledoc """
  The refusals (F-381) over their real sources: a transcript the stand-in writes as Claude Code
  2.1.322 writes a refused call (`ScreenStandIn.refuse/3`), read by a real `Transcripts` on the
  test host, and an `Intake` whose `PreToolUse` callback denies, posted to as Claude Code posts
  a hook. Each test waits on the cues the parts send.
  """
  use ExUnit.Case, async: true

  doctest CodingAgentFramework.Refusals.Table

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Intake, Refusals, ScreenStandIn, Transcripts}
  alias CodingAgentFramework.Store.Skip
  alias CodingAgentFramework.Sessions

  @subject_input_bound 1_000

  @secret "s3cr3t"

  setup do
    dir = test_dir()
    db = Path.join(dir, "caf.db")
    me = self()
    host = host()

    # The agent whose session the refusals are in.
    {:ok, sdb} = Sessions.Table.open(db)
    id = Sessions.Table.declare(sdb, host.name, "app-unit", "app")
    Sessions.Table.update(sdb, id, account: "work", session_id: "s1", status: "running")

    deny = fn _event -> {:deny, "Run it through the heavy-run path."} end
    intake = start_supervised!({Intake, db: db, host: host.name, pre_tool_use: deny})

    transcripts =
      start_supervised!(
        {Transcripts, programs: programs(host), accounts: ["work"], db: db, notify: &send(me, &1)}
      )

    start = fn opts ->
      opts = [host: host.name, db: db, transcripts_db: db, intake_db: db, sessions_db: db] ++ opts
      # A test's own `notify:` comes first, so it is the one read.
      start_supervised!({Refusals, opts ++ [notify: &send(me, {:refusals, &1})]})
    end

    file = Path.join(dir, "s1.jsonl")
    File.write!(file, "")

    {:ok,
     transcript: file, intake: intake, transcripts: transcripts, start: start, host: host.name}
  end

  # Reads the transcript and hands the cue to `refusals`, as `Cues` would; answers the ids the
  # refusals cue names, or [] when it adds none.
  defp read(c, refusals) do
    {:ok, %{ids: [_]}} = Transcripts.read(c.transcripts, [{"work", "s1", c.transcript}])
    assert_receive %{topic: "transcripts:" <> _} = cue
    Refusals.cue(refusals, cue)
    # A read after the cue is answered after it, so the cue it sends, if any, is here by now.
    {:ok, _} = Refusals.read(refusals)

    receive do
      {:refusals, %{ids: ids}} -> ids
    after
      0 -> []
    end
  end

  test "a deny rule's refusal and the classifier's are each one row with its fields", c do
    refusals = c.start.([])

    rule =
      ScreenStandIn.refuse(c.transcript, :rule, session: "s1", input: %{"command" => "rm -rf x"})

    assert read(c, refusals) == ["refusal:work:s1:#{rule}"]

    reason = "Deleting files outside the task."

    blocked =
      ScreenStandIn.refuse(c.transcript, :classifier,
        session: "s1",
        tool: "Write",
        input: %{"file_path" => "/etc/hosts", "content" => "x"},
        reason: reason,
        at: "2026-11-30T09:00:05.000Z"
      )

    assert read(c, refusals) == ["refusal:work:s1:#{blocked}"]

    assert {:ok, [second, first]} = Refusals.read(refusals, agent: "app-unit")

    assert first == %{
             refusal_id: "refusal:work:s1:#{rule}",
             agent: "app-unit",
             subagent: nil,
             account: "work",
             session_id: "s1",
             tool_use_id: rule,
             tool_name: "Bash",
             tool_input: ~s({"command":"rm -rf x"}),
             tool_input_cut: false,
             reason: "Permission to use Bash with command rm -rf x has been denied.",
             kind: "permission-rule",
             at: 1_796_029_200_000,
             rule: {:refused, :denied_by_rule},
             allow_reaches: "agent"
           }

    assert %{tool_name: "Write", kind: "automode-blocked", tool_input_cut: false} = second
    assert second.rule == {:ok, "Edit(//etc/hosts)"}

    assert second.reason ==
             "Permission for this action was denied by the Claude Code auto mode classifier. " <>
               "Reason: " <> reason

    assert JSON.decode!(second.tool_input) == %{"file_path" => "/etc/hosts", "content" => "x"}

    # Read again from a restart: the same rows, and no cue, since none was added.
    stop_supervised!(Refusals)
    refusals = c.start.([])
    assert {:ok, [^second, ^first]} = Refusals.read(refusals)
    refute_received {:refusals, _}
  end

  test "the framework's own PreToolUse deny reads no row, nor does a person's no", c do
    refusals = c.start.([])
    id = "toolu_own"

    body =
      JSON.encode!(%{
        "hook_event_name" => "PreToolUse",
        "session_id" => "s1",
        "tool_use_id" => id,
        "tool_name" => "Bash",
        "tool_input" => %{"command" => "mix test"}
      })

    conn =
      Plug.Test.conn(:post, "/hooks/work", body)
      |> Plug.Conn.put_req_header("x-caf-secret", @secret)
      |> Map.put(:remote_ip, {127, 0, 0, 1})
      |> Intake.Plug.call(Intake.Plug.init(intake: c.intake, secret: @secret))

    assert %{"permissionDecision" => "deny"} = JSON.decode!(conn.resp_body)["hookSpecificOutput"]

    # Claude Code writes the hook's deny as it writes a rule's: `permission-rule`.
    ScreenStandIn.refuse(c.transcript, :hook,
      id: id,
      session: "s1",
      input: %{"command" => "mix test"},
      reason: "Run it through the heavy-run path."
    )

    ScreenStandIn.refuse(c.transcript, :person, session: "s1")
    assert read(c, refusals) == []
    assert {:ok, []} = Refusals.read(refusals)

    # A rule's refusal after them is read: the others were taken, not missed.
    rule = ScreenStandIn.refuse(c.transcript, :rule, session: "s1")
    assert read(c, refusals) == ["refusal:work:s1:#{rule}"]
  end

  test "a large input is cut at the bound, with the flag", c do
    refusals = c.start.(tool_input_bound: @subject_input_bound)
    command = String.duplicate("é", 2_000)
    id = ScreenStandIn.refuse(c.transcript, :rule, session: "s1", input: %{"command" => command})
    assert read(c, refusals) == ["refusal:work:s1:#{id}"]

    assert {:ok, [%{tool_input: input, tool_input_cut: true}]} = Refusals.read(refusals)
    assert byte_size(input) <= 1_000 and byte_size(input) > 990
    assert String.valid?(input)
    assert String.starts_with?(~s({"command":"#{command}"}), input)
  end

  test "a subagent's refusal names it, and a filter out of shape is refused", c do
    refusals = c.start.([])
    id = ScreenStandIn.refuse(c.transcript, :mode, session: "s1", tool: "Edit", agent: "a1")
    assert read(c, refusals) == ["refusal:work:s1:#{id}"]

    assert {:ok, [%{subagent: "a1", agent: "app-unit", tool_name: "Edit"} = row]} =
             Refusals.read(refusals)

    # F-995: its call is over, so an allow goes through the main agent.
    assert row.allow_reaches == "through_main"

    assert {:refused, {:bad, :limit}} = Refusals.read(refusals, limit: 0)
    assert {:refused, {:bad, :kind}} = Refusals.read(refusals, kind: "x")
    assert {:ok, []} = Refusals.read(refusals, agent: "app-other")
  end

  describe "only new refusals take the write lock (F-826)" do
    alias CodingAgentFramework.Store

    test "a second cue for written refusals takes no write lock, and is not skipped", c do
      refusals = c.start.([])

      for n <- 1..3,
          do: ScreenStandIn.refuse(c.transcript, :rule, session: "s1", input: %{"n" => n})

      {:ok, %{ids: [_]}} = Transcripts.read(c.transcripts, [{"work", "s1", c.transcript}])
      assert_receive %{topic: "transcripts:" <> _} = cue
      Refusals.cue(refusals, cue)
      assert_receive {:refusals, %{ids: [_, _, _]}}

      # The same cue again, with the write lock held: it ends at once, since it read the three
      # as written and wrote nothing.
      {:ok, held} = await(fn -> Store.hold(Path.join(Path.dirname(c.transcript), "caf.db")) end)

      try do
        Refusals.cue(refusals, cue)
        state = state_of(refusals)
        assert Skip.count(state) == %{skipped: 0, streak: 0}
        assert Skip.owed(state) == []
        refute_received {:refusals, _}
      after
        Store.let_go(held)
      end
    end

    test "one new refusal among written ones writes one row and one cue", c do
      refusals = c.start.([])

      for n <- 1..3,
          do: ScreenStandIn.refuse(c.transcript, :rule, session: "s1", input: %{"n" => n})

      assert length(read(c, refusals)) == 3

      new = ScreenStandIn.refuse(c.transcript, :rule, session: "s1", input: %{"n" => 4})
      assert read(c, refusals) == ["refusal:work:s1:#{new}"]
      refute_received {:refusals, _}
      assert {:ok, rows} = Refusals.read(refusals)
      assert length(rows) == 4
    end

    test "a busy store between two batches keeps the first, and the rest is written later", c do
      me = self()

      # Each cue waits for the test's go, so the test takes the lock between two batches.
      notify = fn cue ->
        send(me, {:refusals, cue, self()})

        receive do
          :go -> :ok
        after
          scaled(30_000) -> :ok
        end
      end

      refusals = c.start.(write_batch: 1, notify: notify)

      ids =
        for n <- 1..3,
            do: ScreenStandIn.refuse(c.transcript, :rule, session: "s1", input: %{"n" => n})

      # The fold gives its refusals in no set order, so the first batch's is read from its cue.
      all = MapSet.new(ids, &"refusal:work:s1:#{&1}")
      {:ok, %{ids: [_]}} = Transcripts.read(c.transcripts, [{"work", "s1", c.transcript}])
      assert_receive %{topic: "transcripts:" <> _} = cue
      Refusals.cue(refusals, cue)

      assert_receive {:refusals, %{ids: [one]}, pid}
      assert one in all
      {:ok, held} = await(fn -> Store.hold(Path.join(Path.dirname(c.transcript), "caf.db")) end)

      CodingAgentFramework.TestLog.capture_log(fn ->
        send(pid, :go)
        state = :sys.get_state(refusals, scaled(10_000))
        assert %{skipped: 1} = Skip.count(state)
        assert [{:take, _}] = Skip.owed(state)
      end)

      assert {:ok, [%{refusal_id: ^one}]} = Refusals.read(refusals)
      :ok = Store.let_go(held)

      # No later transcripts cue: any cue that meets no busy store repays the owed one.
      Refusals.cue(refusals, %{topic: "sessions:#{c.host}", ids: []})
      assert_receive {:refusals, %{ids: [two]}, pid}
      send(pid, :go)
      assert_receive {:refusals, %{ids: [three]}, pid}
      send(pid, :go)
      # The other two, one per cue, in any order.
      assert MapSet.new([one, two, three]) == all

      assert {:ok, rows} = Refusals.read(refusals)
      assert MapSet.new(rows, & &1.refusal_id) == all
      assert length(rows) == 3
      assert Skip.owed(state_of(refusals)) == []
      refute_received {:refusals, _, _}
    end

    test "the read of the written ones searches the key, and scans no table", c do
      {:ok, db} = Refusals.Table.open(Path.join(Path.dirname(c.transcript), "caf.db"))
      sql = "EXPLAIN QUERY PLAN " <> Refusals.Table.written_statement()
      plan = Enum.map(Store.query(db, sql, ["h", JSON.encode!(["a", "b"])]), &List.last/1)

      key = ~r/^SEARCH refusals USING COVERING INDEX \S+ \(host=\? AND refusal_id=\?\)/
      assert Enum.any?(plan, &(&1 =~ key)), inspect(plan)

      refute Enum.any?(plan, &(&1 =~ ~r/^SCAN refusals/)), inspect(plan)
    end
  end

  describe "a busy store (F-469)" do
    # Another connection holds the file's write lock past `Store.busy_bound/0`: the transcripts
    # cue is skipped and counted, the part lives on, and the next cue writes the refusal.
    test "a transcripts cue is skipped, and the next cue writes the refusal", c do
      alias CodingAgentFramework.Store
      refusals = c.start.([])
      rule = ScreenStandIn.refuse(c.transcript, :rule, session: "s1", input: %{"command" => "x"})
      {:ok, %{ids: [_]}} = Transcripts.read(c.transcripts, [{"work", "s1", c.transcript}])
      assert_receive %{topic: "transcripts:" <> _} = cue

      {:ok, held} = await(fn -> Store.hold(Path.join(Path.dirname(c.transcript), "caf.db")) end)

      skips =
        skips_of(refusals, "Refusals", fn ->
          Refusals.cue(refusals, cue)
          Refusals.cue(refusals, cue)
          assert %{busy: %{skipped: 2, streak: 2}} = :sys.get_state(refusals, scaled(10_000))
        end)

      assert skips == 1
      assert {:ok, []} = Refusals.read(refusals)
      refute_received {:refusals, _}

      :ok = Store.let_go(held)
      Refusals.cue(refusals, cue)
      assert_receive {:refusals, %{ids: [id]}}, scaled(10_000)
      assert id == "refusal:work:s1:#{rule}"
      assert %{busy: %{skipped: 2, streak: 0}} = state_of(refusals)
    end
  end
end
