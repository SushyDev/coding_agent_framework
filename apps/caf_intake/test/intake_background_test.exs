defmodule CodingAgentFramework.IntakeBackgroundTest do
  @moduledoc """
  A background command's stdin closed (F-180, F-512): the deny around the next callback, its
  answer through `Intake`, and the command it names in a shell whose stdin never closes.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.IntakeSetup

  alias CodingAgentFramework.Intake.Background
  alias CodingAgentFramework.TestHost

  setup {CodingAgentFramework.IntakeSetup, :intake}

  doctest Background

  @send "Send exactly this command: "

  defp bash(command, background \\ true) do
    input = %{"command" => command, "description" => "d", "timeout" => 600_000}

    %{
      agent: "fix-1",
      tool_name: "Bash",
      tool_use_id: "toolu_1",
      tool_input: if(background, do: Map.put(input, "run_in_background", true), else: input)
    }
  end

  # The command a deny names, without the reason's lines after it.
  defp sent({:deny, @send <> rest}) do
    [command, _why] = String.split(rest, "\nClaude Code gives", parts: 2)
    command
  end

  test "an unclosed background command is denied with the exact command in the reason" do
    assert {:deny, reason} = Background.pre_tool_use(nil).(bash("ls -a"))
    assert [@send <> "exec </dev/null; ls -a", why] = String.split(reason, "\n", parts: 2)
    assert why =~ "stdin that never closes"

    # The command is sent back as written, its quotes and lines included.
    command = "cd 'a b' && cat <<'EOF'\nx\nEOF"
    assert sent(Background.check(bash(command), :pass)) == "exec </dev/null; " <> command

    # A deny is never a rewrite: no answer that lets the call run carries an input.
    for answer <- [:pass, :allow, :ask, {:allow, additional_context: "A."}] do
      assert {:deny, _} = Background.check(bash("ls"), answer)
    end
  end

  test "a closed command at the start, or after plain cd steps, passes unchanged" do
    for command <- [
          "exec </dev/null; ls",
          "  exec < /dev/null ; ls",
          "cd x && exec </dev/null; ls",
          "cd x; exec </dev/null; ls",
          "cd '/a b' && cd \"c\"; exec </dev/null; ls"
        ],
        answer <- [:pass, :allow, :ask, {:allow, additional_context: "A."}] do
      assert Background.check(bash(command), answer) == answer, command
    end
  end

  test "a command not closed for every program in it is denied" do
    for command <- [
          "cd x && foo && exec </dev/null; bar",
          "foo; exec </dev/null; bar",
          "cd $(pick) && exec </dev/null; bar",
          "cd -P x && exec </dev/null; bar",
          "ls; # exec </dev/null;",
          "echo 'exec </dev/null;'"
        ] do
      assert sent(Background.check(bash(command), :pass)) == "exec </dev/null; " <> command
    end
  end

  test "an ask or allow from the next callback on an unclosed command is denied first" do
    me = self()

    pre = fn answer ->
      Background.pre_tool_use(fn event ->
        send(me, {:asked, event.tool_input["command"]})
        answer
      end)
    end

    for answer <- [:ask, :allow, {:allow, updated_input: %{"command" => "x"}}] do
      assert sent(pre.(answer).(bash("make it"))) == "exec </dev/null; make it"
      # The callback answered on the call as the agent made it.
      assert_received {:asked, "make it"}
    end

    # The resent command goes through the callback again, and its answer is what goes out.
    assert pre.(:ask).(bash("exec </dev/null; make it")) == :ask
    assert_received {:asked, "exec </dev/null; make it"}

    # A callback's crash is a pass, and the check still applies.
    assert {:deny, _} = Background.pre_tool_use(fn _ -> raise "boom" end).(bash("ls"))
  end

  test "a deny from the callback, a foreground call or another tool is left as it is" do
    pre = Background.pre_tool_use(fn _ -> {:deny, "no"} end)
    assert pre.(bash("ls")) == {:deny, "no"}

    assert Background.check(bash("ls"), {:deny, "no", additional_context: "x"}) ==
             {:deny, "no", additional_context: "x"}

    assert Background.check(bash("ls", false), :ask) == :ask
    assert Background.check(bash("ls", false), :pass) == :pass
    assert Background.check(%{bash("ls") | tool_name: "Monitor"}, :pass) == :pass
    assert Background.check(bash("  "), :pass) == :pass
  end

  test "through Intake, the deny goes out with the exact command", %{db: db, start: start} do
    intake = start.(pre_tool_use: Background.pre_tool_use(fn _ -> :pass end))
    input = %{"command" => "ls", "run_in_background" => true}
    fields = %{"tool_use_id" => "t1", "tool_name" => "Bash", "tool_input" => input}
    conn = post(intake, body("PreToolUse", fields))

    assert conn.status == 200
    output = JSON.decode!(conn.resp_body)["hookSpecificOutput"]
    assert output["hookEventName"] == "PreToolUse"
    assert output["permissionDecision"] == "deny"
    assert output["permissionDecisionReason"] == Background.reason("ls")
    refute Map.has_key?(output, "updatedInput")

    # The deny is a decision as any other: its row keeps what went out. The plug marks it
    # answered by a cast after the response; a call after it waits for that (F-319's new-3).
    TestHost.state_of(intake)
    assert [row] = rows(db)
    assert {row.actor, row.hold} == {"app", "answered"}

    # The command sent again passes, with no body.
    closed = %{input | "command" => "exec </dev/null; ls"}

    conn =
      post(intake, body("PreToolUse", %{fields | "tool_use_id" => "t2", "tool_input" => closed}))

    assert {conn.status, conn.resp_body} == {200, ""}
  end

  # The command the deny names, in `sh -c`, its stdin a pipe from this VM that never closes,
  # as Claude Code's background shell has. Answers its output, once the shell has exited.
  defp run(command) do
    port =
      Port.open({:spawn_executable, TestHost.program!(:sh)}, [
        :binary,
        :exit_status,
        args: ["-c", sent(Background.check(bash(command), :pass))]
      ])

    collect(port, "")
  end

  defp collect(port, out) do
    receive do
      {^port, {:data, data}} -> collect(port, out <> data)
      {^port, {:exit_status, 0}} -> out
    end
  end

  test "in a shell whose stdin never closes, every program reads end of file, and a redirect keeps its own" do
    dir = TestHost.test_dir()
    file = Path.join(dir, "in.txt")
    File.write!(file, "from the file\n")

    # A program that reads stdin ends at once.
    assert run("cat; echo ended") == "ended\n"
    # A redirect gives its program the file, and the program after it reads end of file.
    assert run("cat < '#{file}'; cat; echo ended") == "from the file\nended\n"
    # A here-doc feeds its program alone.
    assert run("cat <<'EOF'\nfrom the here-doc\nEOF\ncat; echo ended") ==
             "from the here-doc\nended\n"

    # A pipe into a program still gives it the pipe.
    assert run("echo piped | cat; cat; echo ended") == "piped\nended\n"
  end
end
