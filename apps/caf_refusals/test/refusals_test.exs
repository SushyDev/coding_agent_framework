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
  alias CodingAgentFramework.Sessions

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
      start_supervised!({Refusals, [notify: &send(me, {:refusals, &1})] ++ opts})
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
             rule: {:refused, :denied_by_rule}
           }

    assert %{tool_name: "Write", kind: "automode-blocked", tool_input_cut: false} = second
    assert second.rule == {:ok, "Write(//etc/hosts)"}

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
    refusals = c.start.(tool_input_bound: 1_000)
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

    assert {:ok, [%{subagent: "a1", agent: "app-unit", tool_name: "Edit"}]} =
             Refusals.read(refusals)

    assert {:refused, {:bad, :limit}} = Refusals.read(refusals, limit: 0)
    assert {:refused, {:bad, :kind}} = Refusals.read(refusals, kind: "x")
    assert {:ok, []} = Refusals.read(refusals, agent: "app-other")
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

      {:ok, held} = Store.hold(Path.join(Path.dirname(c.transcript), "caf.db"))

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          Refusals.cue(refusals, cue)
          Refusals.cue(refusals, cue)
          assert %{busy: %{skipped: 2, streak: 2}} = :sys.get_state(refusals, 10_000)
        end)

      assert length(String.split(log, "Refusals skipped a tick")) == 2
      assert {:ok, []} = Refusals.read(refusals)
      refute_received {:refusals, _}

      :ok = Store.let_go(held)
      Refusals.cue(refusals, cue)
      assert_receive {:refusals, %{ids: [id]}}, 10_000
      assert id == "refusal:work:s1:#{rule}"
      assert %{busy: %{skipped: 2, streak: 0}} = :sys.get_state(refusals)
    end
  end
end
