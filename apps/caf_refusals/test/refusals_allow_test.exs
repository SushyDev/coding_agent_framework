defmodule CodingAgentFramework.RefusalsAllowTest do
  @moduledoc """
  An allow rule's way into a running session (F-384, `Allow.tla`'s read-back): the headless
  stand-in, watching its local settings as Claude Code 2.1.322 does, is refused a `Bash` call;
  the rule `Rule.text/1` makes for that call goes into `<cwd>/.claude/settings.local.json`; the
  stand-in posts `ConfigChange` to a real `Intake` over HTTP, which `Table.config_changes/6`
  reads since the write, and only after that post runs the same call. Each step waits on what
  the stand-in or the `Intake` announces: its output lines and the intake's cue.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{HeadlessStandIn, Intake}
  alias CodingAgentFramework.Intake.Table
  alias CodingAgentFramework.Refusals.Rule

  @secret "s3cr3t"

  setup do
    dir = test_dir()
    on_exit(fn -> end_recorded(dir) end)
    me = self()
    db = Path.join(dir, "caf.db")
    intake = start_supervised!({Intake, db: db, host: "h", notify: &send(me, &1)})
    plug = {Intake.Plug, intake: intake, secret: @secret}

    server =
      start_supervised!({Bandit, plug: plug, ip: {127, 0, 0, 1}, port: 0, startup_log: false})

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    # The account's settings as `Accounts` writes them: every hook `Intake.hooks/4` names.
    settings = Path.join(dir, "settings.json")
    File.write!(settings, JSON.encode!(%{"hooks" => Intake.hooks(port, "work", @secret)}))
    work = Path.join(dir, "work")
    File.mkdir_p!(work)
    %{dir: dir, db: db, settings: settings, work: work}
  end

  # The stand-in's stdout lines up to the first that holds `fragment`, with the bound scaled to
  # the machine's load.
  defp until(claude, fragment, seen \\ []) do
    receive do
      {^claude, {:data, {:eol, line}}} ->
        seen = [line | seen]
        if line =~ fragment, do: Enum.reverse(seen), else: until(claude, fragment, seen)
    after
      scaled(10_000) -> flunk("no line with #{fragment}, after #{inspect(Enum.reverse(seen))}")
    end
  end

  defp say(claude, uuid, text) do
    line = JSON.encode!(%{"type" => "user", "uuid" => uuid, "message" => %{"content" => text}})
    Port.command(claude, line <> "\n")
  end

  test "a refused Bash call runs once its rule is in the local settings, after ConfigChange", c do
    path = HeadlessStandIn.write!(c.dir, :on_message, stand_in_idle(), local_settings: true)

    claude =
      Port.open({:spawn_executable, path}, [
        :binary,
        {:line, 65_536},
        args: ["-p", "--session-id", "s1", "--settings", c.settings],
        cd: c.work
      ])

    say(claude, "u1", "bash mix test --only unit")
    lines = until(claude, ~s("uuid":"r-u1"))
    assert Enum.any?(lines, &(&1 =~ ~s("subtype":"permission_denied")))
    assert HeadlessStandIn.taken(c.dir) == ["message u1", "refused mix test --only unit"]

    # The refusal row, as `Refusals` keeps it, gives the rule; written whole and renamed, as the
    # rules' writer will (F-385).
    row = %{tool_name: "Bash", tool_input: JSON.encode!(%{"command" => "mix test --only unit"})}
    assert {:ok, "Bash(mix test --only unit)" = rule} = Rule.text(row)
    local = Path.join([c.work, ".claude", "settings.local.json"])
    File.mkdir_p!(Path.dirname(local))
    since = System.os_time(:millisecond)
    File.write!(local <> ".tmp", JSON.encode!(%{"permissions" => %{"allow" => [rule]}}))
    File.rename!(local <> ".tmp", local)

    # The read-back: the session's post, a row the intake cues, read since the write.
    assert_receive %{topic: "intake:h:work", ids: [_]}, scaled(10_000)
    {:ok, reader} = Table.open(c.db)

    assert {:ok, [%{session_id: "s1", source: "local_settings", file_path: ^local} = change]} =
             Table.config_changes(reader, "h", "work", "s1", since)

    # Seen once the file was still for 1 s, as 2.1.322's watcher waits.
    assert change.at - since >= 1_000

    # The stand-in applies the file in the post's answer, and says so.
    assert {:ok, _} =
             await(
               fn -> if "applied" in HeadlessStandIn.taken(c.dir), do: {:ok, 1} end,
               scaled(5_000)
             )

    say(claude, "u2", "bash mix test --only unit")
    until(claude, ~s("uuid":"r-u2"))

    assert HeadlessStandIn.taken(c.dir) ==
             ["message u1", "refused mix test --only unit", "config_change", "applied"] ++
               ["message u2", "ran mix test --only unit"]

    # Another command is still refused: the rule names exactly the one call.
    say(claude, "u3", "bash mix test")
    until(claude, ~s("uuid":"r-u3"))
    assert List.last(HeadlessStandIn.taken(c.dir)) == "refused mix test"
    Port.close(claude)
  end
end
