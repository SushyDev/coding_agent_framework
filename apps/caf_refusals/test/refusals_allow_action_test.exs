defmodule CodingAgentFramework.RefusalsAllowActionTest do
  @moduledoc """
  The operator's allow (F-385, `Allow.tla`) over its real sources: a real `Intake` over HTTP,
  real `Acts`, the agent rows `Sessions` keeps, each test's own git checkout, and the headless
  stand-in, which watches its local settings as Claude Code 2.1.322 does and posts
  `ConfigChange` (F-384). The `Mailbox` is a stand-in with its `notify/4`, so the test sees each
  notice. Each step waits on an announced event: the stand-in's lines, the answer of the act,
  and a read after a cue handed in.
  """
  use ExUnit.Case, async: true

  doctest CodingAgentFramework.Refusals.Settings

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Acts, HeadlessStandIn, Intake, Refusals}
  alias CodingAgentFramework.Refusals.{Settings, Table}
  alias CodingAgentFramework.Sessions

  @subject_read_back 1_000

  @secret "s3cr3t"

  defmodule Box do
    @moduledoc false
    # A `Mailbox` whose `notify/4` stores every notice and tells the test.
    def notify(test, to, text, opts) do
      :now = Keyword.fetch!(opts, :mode)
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
    {:ok, rdb} = Table.open(db)

    acts =
      start_supervised!(
        {Acts, db: Path.join(dir, "acts.db"), start_id: "s1", host: "h", instance: "o"}
      )

    refusals =
      start_supervised!(
        {Refusals,
         host: "h",
         db: db,
         transcripts_db: db,
         intake_db: db,
         sessions_db: db,
         acts: acts,
         mailbox: {Box, me}}
      )

    # The intake's cues reach the refusals as `Cues` would hand them on, and the test.
    notify = fn cue ->
      send(me, cue)
      Refusals.cue(refusals, cue)
    end

    intake = start_supervised!({Intake, db: db, host: "h", notify: notify})
    plug = {Intake.Plug, intake: intake, secret: @secret}

    server =
      start_supervised!({Bandit, plug: plug, ip: {127, 0, 0, 1}, port: 0, startup_log: false})

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    settings = Path.join(dir, "settings.json")
    File.write!(settings, JSON.encode!(%{"hooks" => Intake.hooks(port, "work", @secret)}))

    %{dir: dir, sdb: sdb, rdb: rdb, acts: acts, refusals: refusals, settings: settings}
  end

  # A git checkout of the test's own, its directory created.
  defp checkout(c, name) do
    path = Path.join(c.dir, name)
    File.mkdir_p!(path)
    {_, 0} = System.cmd("git", ["init", "-q", path])
    path
  end

  # An agent row running session `session` in `cwd`; answers its row id.
  defp agent(c, name, cwd, session, status \\ "running") do
    id = Sessions.Table.declare(c.sdb, "h", name, "app")

    Sessions.Table.update(c.sdb, id,
      account: "work",
      session_id: session,
      status: status,
      cwd: cwd
    )

    id
  end

  # A refusal row of `agent`'s session, as `Refusals` writes one; answers its id.
  defp refusal(c, agent, session, fields) do
    id = "refusal:work:#{session}:toolu_#{System.unique_integer([:positive])}"
    command = Keyword.get(fields, :command, "mix test")

    row = %{
      refusal_id: id,
      account: "work",
      session_id: session,
      tool_use_id: List.last(String.split(id, ":")),
      agent: agent,
      subagent: Keyword.get(fields, :subagent),
      tool_name: Keyword.get(fields, :tool, "Bash"),
      tool_input: Keyword.get(fields, :input, JSON.encode!(%{"command" => command})),
      tool_input_cut: Keyword.get(fields, :cut, false),
      reason:
        Keyword.get(
          fields,
          :reason,
          "Permission to use Bash has been denied because Claude Code is running in don't ask mode."
        ),
      kind: Keyword.get(fields, :kind, "permission-rule"),
      at: Keyword.get_lazy(fields, :at, fn -> System.os_time(:millisecond) end),
      own: false
    }

    Table.add(c.rdb, "h", [row], row.at)
    id
  end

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

  # The time of the post that read rule `id` back.
  defp read_at(c, id), do: Table.allowed(c.rdb, "h", id).read_at

  # The checkout's exclude, "" when git's template made none.
  defp exclude(dir) do
    case File.read(Path.join([dir, ".git", "info", "exclude"])) do
      {:ok, text} -> text
      {:error, :enoent} -> ""
    end
  end

  defp allow_file(path), do: get_in(JSON.decode!(File.read!(path)), ["permissions", "allow"])

  # The stand-in's watcher posts `ConfigChange`, the post the allow reads back, and only then
  # records `config_change` and applies the file. Both may come just after the allow answers, so
  # a test reads them, or retries the call, once the stand-in has applied the file `n` times.
  defp applied(c, n) do
    taken = HeadlessStandIn.taken(c.dir)
    if Enum.count(taken, &(&1 == "applied")) >= n, do: {:ok, taken}
  end

  test "an allowed Bash call reads back, is noticed once and runs; a second in the turn too", c do
    work = checkout(c, "work")
    row = agent(c, "app-unit", work, "s1")
    local = Settings.path(work)
    # The file holds other keys and rules already; the writer keeps each as it was.
    File.mkdir_p!(Path.dirname(local))

    File.write!(
      local,
      JSON.encode!(%{"model" => "opus", "permissions" => %{"deny" => ["Bash(rm x)"]}})
    )

    path = HeadlessStandIn.write!(c.dir, :on_message, stand_in_idle(), local_settings: true)

    claude =
      Port.open({:spawn_executable, path}, [
        :binary,
        {:line, 65_536},
        args: ["-p", "--session-id", "s1", "--settings", c.settings],
        cd: work
      ])

    say(claude, "u1", "bash mix test --only unit")
    until(claude, ~s("uuid":"r-u1"))
    say(claude, "u2", "bash mix format")
    until(claude, ~s("uuid":"r-u2"))
    assert "refused mix format" in HeadlessStandIn.taken(c.dir)

    first = refusal(c, "app-unit", "s1", command: "mix test --only unit")
    second = refusal(c, "app-unit", "s1", command: "mix format", subagent: "a1")
    wait = [wait: scaled(15_000)]

    assert {:ok, %{rule_id: one, rule: "Bash(mix test --only unit)"}} =
             Refusals.allow_action(c.refusals, "op", "app-unit", first, wait)

    assert_received {:notice, "app-unit", text, key}
    assert key == "allow:#{one}"
    assert text =~ ~s(Bash {"command":"mix test --only unit"})
    assert {:ok, taken} = await(fn -> applied(c, 1) end)
    assert "config_change" in taken

    # The path is kept out of git, in the checkout's own exclude.
    assert exclude(work) =~
             ~r{^/\.claude/settings\.local\.json$}m

    # A second allow in the same turn: the session posts the same body again, and the intake
    # keeps it as a change of its own (F-384's new-1), so this one reads back too.
    assert {:ok, %{rule_id: two, rule: "Bash(mix format)"}} =
             Refusals.allow_action(c.refusals, "op", "app-unit", second, wait)

    # F-995: a subagent made this one, so the main agent is asked to pass the word on.
    assert_received {:notice, "app-unit", text, key}
    assert key == "allow:#{two}"
    assert text =~ "call of your subagent a1 with the rule Bash(mix format)"
    assert text =~ "SendMessage to a1: "
    refute_received {:notice, _, _, _}
    assert {:ok, taken} = await(fn -> applied(c, 2) end)
    assert Enum.count(taken, &(&1 == "config_change")) == 2

    assert allow_file(local) == ["Bash(mix test --only unit)", "Bash(mix format)"]

    assert %{"model" => "opus", "permissions" => %{"deny" => ["Bash(rm x)"]}} =
             JSON.decode!(File.read!(local))

    # The agent retries the call it was told of, and it runs.
    say(claude, "u3", "bash mix test --only unit")
    until(claude, ~s("uuid":"r-u3"))
    assert List.last(HeadlessStandIn.taken(c.dir)) == "ran mix test --only unit"

    # The list names each rule, who and when; each act in `Acts` is the operator's, verified.
    assert {:ok, [listed_two, listed_one]} = Refusals.allowed(c.refusals, agent: "app-unit")

    assert %{
             rule_id: ^one,
             agent: "app-unit",
             session_id: "s1",
             rule: "Bash(mix test --only unit)",
             refusal_id: ^first,
             by: "op",
             state: "ok",
             removed: nil
           } = listed_one

    assert is_integer(listed_one.at) and listed_two.rule_id == two
    {:ok, rows} = Acts.rows(c.acts, act: "allow_action")

    assert Enum.map(rows, &{&1.actor, &1.target, &1.outcome}) ==
             List.duplicate({"op", "app-unit", "verified"}, 2)

    # The same refusal again, while its rule is in force, was decided already (F-389, F-588).
    assert {:refused, {:already_claimed, "op"}} =
             Refusals.allow_action(c.refusals, "op", "app-unit", first, wait)

    # A removal takes the rule out, keeps every other key, and is read back.
    assert {:ok, %{rule_id: ^one}} = Refusals.remove_allowed(c.refusals, "op", one, wait)
    assert allow_file(local) == ["Bash(mix format)"]
    assert JSON.decode!(File.read!(local))["model"] == "opus"
    assert {:ok, [_, %{removed: %{by: "op", state: "ok", at: at}}]} = Refusals.allowed(c.refusals)
    assert is_integer(at)
    assert {:refused, :removed} = Refusals.remove_allowed(c.refusals, "op", one, wait)

    # Once removed, the same refusal is still allowed only once.
    assert {:refused, {:already_claimed, _}} =
             Refusals.allow_action(c.refusals, "op", "app-unit", first, wait)

    assert {:refused, :not_found} = Refusals.remove_allowed(c.refusals, "op", 999, wait)
    refute_received {:notice, _, _, _}

    # Once the session applied the removal, the call is refused again.
    assert {:ok, _} =
             await(
               fn ->
                 if Enum.count(HeadlessStandIn.taken(c.dir), &(&1 == "applied")) >= 3,
                   do: {:ok, 1}
               end,
               scaled(5_000)
             )

    say(claude, "u4", "bash mix test --only unit")
    until(claude, ~s("uuid":"r-u4"))
    assert List.last(HeadlessStandIn.taken(c.dir)) == "refused mix test --only unit"
    Port.close(claude)

    # The agent ends: its rules are removed, each by the framework, with no wait.
    Sessions.Table.update(c.sdb, row, status: "ended")
    Refusals.cue(c.refusals, %{topic: "sessions:h", ids: [row]})

    assert {:ok, [%{rule_id: ^two, removed: %{by: "framework", state: "ok"}}, _]} =
             Refusals.allowed(c.refusals)

    assert allow_file(local) == []
    assert JSON.decode!(File.read!(local))["permissions"]["deny"] == ["Bash(rm x)"]
    {:ok, rows} = Acts.rows(c.acts, act: "remove_allowed")

    assert Enum.sort(Enum.map(rows, &{&1.actor, &1.outcome})) == [
             {"framework", "verified"},
             {"op", "verified"}
           ]
  end

  # F-385's new-5: one command refused twice is two refusals and one text in the file. F-588: a
  # press on the second, once the rule was read back, is decided with nothing written; a
  # refusal after the read-back came under the rule, so the classifier holds it.
  test "a refusal of a rule read back: before it, decided already; after it, classifier_holds",
       c do
    work = checkout(c, "twice")
    agent(c, "app-twice", work, "s3")
    local = Settings.path(work)
    path = HeadlessStandIn.write!(c.dir, :on_message, stand_in_idle(), local_settings: true)

    claude =
      Port.open({:spawn_executable, path}, [
        :binary,
        {:line, 65_536},
        args: ["-p", "--session-id", "s3", "--settings", c.settings],
        cd: work
      ])

    say(claude, "u1", "bash mix test")
    until(claude, ~s("uuid":"r-u1"))
    first = refusal(c, "app-twice", "s3", command: "mix test")
    second = refusal(c, "app-twice", "s3", command: "mix test")
    wait = [wait: scaled(15_000)]

    assert {:ok, %{rule_id: one, rule: "Bash(mix test)"}} =
             Refusals.allow_action(c.refusals, "op", "app-twice", first, wait)

    assert_received {:notice, "app-twice", _, _}
    held = File.read!(local)
    exclude = exclude(work)

    # The second was refused before the read-back: decided by the rule in force, its act
    # claimed and its notice stored, with nothing written: the file, the exclude, the rows.
    assert {:ok, %{rule_id: ^one, rule: "Bash(mix test)", already: true}} =
             Refusals.allow_action(c.refusals, "op", "app-twice", second, wait)

    assert_received {:notice, "app-twice", text, key}
    assert key == "allow:#{second}" and text =~ "Retry that call once"
    assert File.read!(local) == held
    assert exclude(work) == exclude
    assert {:ok, [%{rule_id: ^one}]} = Refusals.allowed(c.refusals, agent: "app-twice")
    {:ok, acts} = Acts.rows(c.acts, act: "allow_action")
    assert Enum.map(acts, & &1.outcome) == ["verified", "verified"]

    # A third, refused after the read-back, came while the session applied the rule: the
    # classifier holds it. Nothing is written or claimed, and no notice goes.
    third = refusal(c, "app-twice", "s3", command: "mix test", at: read_at(c, one) + 1)

    assert {:refused, :classifier_holds} =
             Refusals.allow_action(c.refusals, "op", "app-twice", third, wait)

    assert File.read!(local) == held
    assert {:ok, [_, _]} = Acts.rows(c.acts, act: "allow_action")
    refute_received {:notice, _, _, _}

    # Once the first is removed, the same text is allowed again, and reads back.
    assert {:ok, %{rule_id: ^one}} = Refusals.remove_allowed(c.refusals, "op", one, wait)
    assert allow_file(local) == []

    assert {:ok, %{rule_id: two, rule: "Bash(mix test)"}} =
             Refusals.allow_action(c.refusals, "op", "app-twice", third, wait)

    assert two != one
    assert_received {:notice, "app-twice", _, key}
    assert key == "allow:#{two}"
    assert allow_file(local) == ["Bash(mix test)"]
    assert {:ok, [%{rule_id: ^two, state: "ok"}, _]} = Refusals.allowed(c.refusals)
    Port.close(claude)
  end

  # F-588: 2.1.322 matches a Write against `Edit` rules only, so the allow of a Write that auto
  # mode's classifier refused writes `Edit(//<path>)`, and the retry runs. The stand-in plays
  # that check: a `Write(//<path>)` rule, as written before, leaves the call refused.
  test "a classifier's refused Write is allowed by an Edit rule, and its retry runs", c do
    work = checkout(c, "write")
    agent(c, "app-write", work, "s5")
    local = Settings.path(work)
    target = Path.join([c.dir, "outside", "note.txt"])
    File.mkdir_p!(Path.dirname(local))
    File.write!(local, JSON.encode!(%{"permissions" => %{"allow" => ["Write(/#{target})"]}}))
    path = HeadlessStandIn.write!(c.dir, :on_message, stand_in_idle(), local_settings: true)

    claude =
      Port.open({:spawn_executable, path}, [
        :binary,
        {:line, 65_536},
        args: ["-p", "--session-id", "s5", "--settings", c.settings],
        cd: work
      ])

    # The session applies the Write rule from its start, and the call is refused all the same.
    say(claude, "u1", "write #{target}")
    lines = until(claude, ~s("uuid":"r-u1"))
    assert Enum.any?(lines, &(&1 =~ ~s("decision_reason_type":"classifier")))
    assert List.last(HeadlessStandIn.taken(c.dir)) == "refused write #{target}"

    refused =
      refusal(c, "app-write", "s5",
        tool: "Write",
        input: JSON.encode!(%{"file_path" => target, "content" => "note\n"}),
        kind: "automode-blocked",
        reason: "Permission for this action was denied by the Claude Code auto mode classifier."
      )

    wait = [wait: scaled(15_000)]
    rule = "Edit(/#{target})"

    assert {:ok, %{rule_id: _, rule: ^rule}} =
             Refusals.allow_action(c.refusals, "op", "app-write", refused, wait)

    assert_received {:notice, "app-write", text, _key}
    assert text =~ "Retry that call once"
    assert allow_file(local) == ["Write(/#{target})", rule]

    # The retry runs under the Edit rule the session read back and applied.
    assert {:ok, _} = await(fn -> applied(c, 1) end)
    say(claude, "u2", "write #{target}")
    until(claude, ~s("uuid":"r-u2"))
    assert List.last(HeadlessStandIn.taken(c.dir)) == "wrote #{target}"
    Port.close(claude)
  end

  # F-389's new-2: Claude Code may fold a removal's write and a new allow's into one change.
  test "an allow while the same text's removal waits is refused by its id; after, it writes", c do
    work = checkout(c, "again")
    agent(c, "app-again", work, "s4")
    local = Settings.path(work)
    path = HeadlessStandIn.write!(c.dir, :on_message, stand_in_idle(), local_settings: true)

    claude =
      Port.open({:spawn_executable, path}, [
        :binary,
        {:line, 65_536},
        args: ["-p", "--session-id", "s4", "--settings", c.settings],
        cd: work
      ])

    say(claude, "u1", "bash mix test")
    until(claude, ~s("uuid":"r-u1"))
    first = refusal(c, "app-again", "s4", command: "mix test")
    second = refusal(c, "app-again", "s4", command: "mix test")
    wait = [wait: scaled(15_000)]

    assert {:ok, %{rule_id: one}} =
             Refusals.allow_action(c.refusals, "op", "app-again", first, wait)

    assert_received {:notice, "app-again", _, _}
    applied = fn n -> Enum.count(HeadlessStandIn.taken(c.dir), &(&1 == "applied")) >= n end
    assert {:ok, _} = await(fn -> if applied.(1), do: {:ok, 1} end, scaled(5_000))

    # The session is stopped, as a loaded host stops it, so the removal's read-back waits.
    pids = File.ls!(Path.join(c.dir, "pids"))
    for pid <- pids, do: assert({:ok, %{status: 0}} = kill(pid, "-STOP"))
    me = self()

    spawn_link(fn ->
      send(me, {:removed, Refusals.remove_allowed(c.refusals, "op", one, wait)})
    end)

    assert {:ok, _} =
             await(
               fn ->
                 case Refusals.allowed(c.refusals, agent: "app-again") do
                   {:ok, [%{removed: %{state: "waiting"}}]} -> {:ok, 1}
                   _ -> nil
                 end
               end,
               scaled(5_000)
             )

    held = File.read!(local)
    assert allow_file(local) == []

    assert {:refused, {:removing, ^one}} =
             Refusals.allow_action(c.refusals, "op", "app-again", second, wait)

    assert File.read!(local) == held
    assert {:ok, [%{rule_id: ^one}]} = Refusals.allowed(c.refusals, agent: "app-again")
    assert {:ok, [_]} = Acts.rows(c.acts, act: "allow_action")

    # The session goes on, reads the removal back, and the text is allowed again.
    for pid <- pids, do: assert({:ok, %{status: 0}} = kill(pid, "-CONT"))
    assert_receive {:removed, {:ok, %{rule_id: ^one}}}, scaled(15_000)

    assert {:ok, %{rule_id: two, rule: "Bash(mix test)"}} =
             Refusals.allow_action(c.refusals, "op", "app-again", second, wait)

    assert_received {:notice, "app-again", _, key}
    assert key == "allow:#{two}"
    assert allow_file(local) == ["Bash(mix test)"]
    refute_received {:notice, _, _, _}
    Port.close(claude)
  end

  test "with no read-back by the deadline the act is unknown, with no notice", c do
    work = checkout(c, "quiet")
    agent(c, "app-quiet", work, "s2")
    id = refusal(c, "app-quiet", "s2", command: "mix compile")

    assert {:unknown, :no_read_back} =
             Refusals.allow_action(c.refusals, "op", "app-quiet", id, wait: @subject_read_back)

    refute_received {:notice, _, _, _}
    # The rule stays written and listed.
    assert allow_file(Settings.path(work)) == ["Bash(mix compile)"]

    assert {:ok, [%{state: "unknown", removed: nil}]} =
             Refusals.allowed(c.refusals, agent: "app-quiet")

    assert {:ok, [%{outcome: "unknown", reason: reason}]} = Acts.rows(c.acts, act: "allow_action")
    assert reason =~ "no_read_back"
  end

  test "each refusal of an allow writes nothing", c do
    work = checkout(c, "work")
    agent(c, "app-unit", work, "s1")
    agent(c, "app-old", checkout(c, "old"), "s9", "ended")
    shared = checkout(c, "shared")
    agent(c, "app-a", shared, "sa")
    agent(c, "app-b", shared, "sb")
    tracked = checkout(c, "tracked")
    agent(c, "app-tracked", tracked, "st")
    File.mkdir_p!(Path.join(tracked, ".claude"))
    File.write!(Settings.path(tracked), "{}")
    # Forced: a person's global ignore may name the file already.
    {_, 0} = System.cmd("git", ["-C", tracked, "add", "-f", ".claude/settings.local.json"])
    plain = Path.join(c.dir, "plain")
    File.mkdir_p!(plain)
    agent(c, "app-plain", plain, "sp")
    # Two running sessions with no directory: neither is in the other's (F-860d).
    agent(c, "app-nowhere", nil, "sn")
    agent(c, "app-nowhere-too", nil, "sn2")

    unit = &refusal(c, "app-unit", "s1", &1)

    cases = [
      {:not_found, "app-unit", "refusal:work:s1:none"},
      # Another agent's refusal is not this one's.
      {:not_found, "app-unit", refusal(c, "app-a", "sa", [])},
      {:ended, "app-old", refusal(c, "app-old", "s9", [])},
      # A refusal of an earlier session of the same agent.
      {:ended, "app-unit", refusal(c, "app-unit", "s0", [])},
      {:denied_by_rule, "app-unit",
       unit.(reason: "Permission to use Bash with command mix test has been denied.")},
      {:classifier_only, "app-unit",
       unit.(tool: "SubagentHandback", input: ~s({"message":"done"}), kind: "automode-blocked")},
      {:classifier_only, "app-unit", unit.(command: "python3", kind: "automode-blocked")},
      {:input_cut, "app-unit", unit.(input: ~s({"command":"mix te), cut: true)},
      {{:no_narrow_rule, :star}, "app-unit", unit.(command: "rm *.log")},
      {{:no_narrow_rule, :tool}, "app-unit",
       unit.(tool: "WebFetch", input: ~s({"url":"https://x"}))},
      {:shared_directory, "app-a", refusal(c, "app-a", "sa", [])},
      {:tracked, "app-tracked", refusal(c, "app-tracked", "st", [])},
      {:not_git, "app-plain", refusal(c, "app-plain", "sp", [])},
      {:no_worktree, "app-nowhere", refusal(c, "app-nowhere", "sn", [])}
    ]

    for {reason, agent, id} <- cases, reason != :not_git do
      assert {reason, {:refused, reason}} ==
               {reason, Refusals.allow_action(c.refusals, "op", agent, id, wait: scaled(1_000))}
    end

    # F-598: the refusal names the folder and keeps git's message.
    {:not_git, _, plain_id} = List.keyfind(cases, :not_git, 0)

    assert {:refused, {:not_git, ^plain, why}} =
             Refusals.allow_action(c.refusals, "op", "app-plain", plain_id, wait: scaled(1_000))

    assert why =~ "not a git repository"

    # The row the app reads carries the verdict before the press (F-514): a refusal the row
    # alone decides is the allow's own; one the agent's state decides leaves the rule.
    {:ok, rows} = Refusals.read(c.refusals, limit: 200)
    verdicts = Map.new(rows, &{&1.refusal_id, &1.rule})

    for {reason, _agent, id} <- cases, id in Map.keys(verdicts) do
      expected =
        if reason in [:not_found, :ended, :shared_directory, :tracked, :not_git, :no_worktree],
          do: {:ok, "Bash(mix test)"},
          else: {:refused, reason}

      assert {id, verdicts[id]} == {id, expected}
    end

    for dir <- [work, shared, plain], do: refute(File.exists?(Path.join(dir, ".claude")))
    assert File.read!(Settings.path(tracked)) == "{}"

    for dir <- [work, shared, tracked],
        do: refute(exclude(dir) =~ "settings.local")

    assert {:ok, []} = Refusals.allowed(c.refusals)
    assert {:ok, []} = Acts.rows(c.acts, act: "allow_action")
    refute_received {:notice, _, _, _}
  end

  # F-457: the agent's row records its worktree through a symlink, made in the test's own
  # directory. The session runs in the physical directory, as a process's working directory
  # is, so its ConfigChange names the physical path; the allow still reads back.
  test "an allow reads back when the ConfigChange names the physical path of a symlinked file",
       c do
    work = checkout(c, "work")
    link = Path.join(c.dir, "link")
    File.ln_s!(work, link)
    agent(c, "app-link", link, "s1")

    path = HeadlessStandIn.write!(c.dir, :on_message, stand_in_idle(), local_settings: true)

    claude =
      Port.open({:spawn_executable, path}, [
        :binary,
        {:line, 65_536},
        args: ["-p", "--session-id", "s1", "--settings", c.settings],
        cd: work
      ])

    say(claude, "u1", "bash mix test")
    until(claude, ~s("uuid":"r-u1"))
    first = refusal(c, "app-link", "s1", command: "mix test")

    assert {:ok, %{rule_id: one, rule: "Bash(mix test)"}} =
             Refusals.allow_action(c.refusals, "op", "app-link", first, wait: scaled(15_000))

    assert_received {:notice, "app-link", _, key}
    assert key == "allow:#{one}"
    assert {:ok, [%{state: "ok"}]} = Refusals.allowed(c.refusals, agent: "app-link")
    assert allow_file(Settings.path(work)) == ["Bash(mix test)"]

    # The session names the physical file, which is not the path the row records.
    {:ok, reader} = Intake.Table.open(Path.join(c.dir, "caf.db"))

    assert {:ok, [%{file_path: posted}]} =
             Intake.Table.config_changes(reader, "h", "work", "s1", 0)

    assert posted == Settings.path(work) and posted != Settings.path(link)
    Port.close(claude)
  end
end
