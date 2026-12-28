defmodule CodingAgentFramework.IntakeOnceRequestTest do
  @moduledoc """
  A `PermissionRequest` with no `tool_use_id`, as Claude Code posts it, against an allow once's
  grant (F-994, `model/tla/AllowOnce.tla`'s `Request`). A real `Intake` holds each post; the test
  plays Claude Code. An `Agent` tool's subagent posts under its main agent's session, with an
  `agent_id`.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.IntakeSetup
  import CodingAgentFramework.TestHost, only: [scaled: 1, state_of: 1]
  import ExUnit.CaptureLog

  alias CodingAgentFramework.Intake

  @input %{"command" => "rm -rf build/*", "description" => "Clean"}

  setup {CodingAgentFramework.IntakeSetup, :intake}

  # Tag `answer:` is what the app's callback answers each call. `:wrap` plays the framework's own
  # wrapper around a heavy command, and `wraps:` knows that line alone.
  setup %{start: start} = context do
    answer = context[:answer] || :pass
    test = self()

    pre = fn event ->
      case answer do
        :wrap -> wrap(event)
        :raise -> raise "boom"
        :by_hand -> by_hand(test)
        answer -> answer
      end
    end

    wraps = fn event, input -> {:allow, updated_input: input} == wrap(event) end
    deadline = List.wrap(context[:tool_deadline] && {:tool_deadline, context.tool_deadline})
    {:ok, intake: start.([pre_tool_use: pre, wraps: wraps] ++ deadline)}
  end

  # Rules that answer when the test says so, or never.
  defp by_hand(test) do
    mon = Process.monitor(test)
    send(test, {:asked, self()})

    receive do
      {:answer, answer} -> answer
      {:DOWN, ^mon, :process, _, _} -> :pass
    end
  end

  defp wrap(%{tool_use_id: id, tool_input: input}),
    do: {:allow, updated_input: wrapped(id, input)}

  defp wrapped(id, input), do: Map.update!(input, "command", &"caf-run heavy '#{id}' -- '#{&1}'")

  # The hook's output that Claude Code reads for one post, or "" for an empty body.
  defp out(intake, event, more \\ %{}) do
    output(post(intake, call(event, more)))
  end

  defp output(%{resp_body: ""}), do: ""
  defp output(%{resp_body: body}), do: JSON.decode!(body)["hookSpecificOutput"]

  defp call(event, more),
    do: body(event, Map.merge(%{"tool_name" => "Bash", "tool_input" => @input}, more))

  # Claude Code's denial of the call, which a person allows once: the grant's id.
  defp allow_once(intake, more \\ %{}) do
    denied =
      call("PermissionDenied", Map.merge(%{"tool_use_id" => "t1", "reason" => "No."}, more))

    task = Task.async(fn -> post(intake, denied) end)
    hold = held(intake, :denied)
    assert {:ok, :sent} = Intake.answer(intake, hold, {:retry_once, 600_000}, by: "op")
    Task.await(task, scaled(5_000))
    hold
  end

  # The decision for the call's `PreToolUse`, or nil for an empty body.
  defp ask(intake, id, more \\ %{}) do
    case out(intake, "PreToolUse", Map.put(more, "tool_use_id", id)) do
      "" -> nil
      output -> output["permissionDecision"]
    end
  end

  defp allowed?(output), do: match?(%{"decision" => %{"behavior" => "allow"}}, output)

  defp spent?(intake, hold) do
    {:ok, %{spent: spent}} = Intake.grant(intake, hold, :read)
    spent
  end

  # What a request with no grant leaves: a problem row that nobody holds, so no card shows.
  defp unheld(db) do
    for %{hold: nil, event: nil} = row <- rows(db), row.problem =~ "tool_use_id", do: row.id
  end

  test "the asked call's request runs it with no second question, and once",
       %{db: db, intake: intake} do
    hold = allow_once(intake)
    assert ask(intake, "t2") == "ask"
    assert allowed?(out(intake, "PermissionRequest"))
    assert spent?(intake, hold)

    assert [%{hold: "answered", actor: "once", problem: nil}] =
             Enum.filter(rows(intake, db), &(&1.event == "PermissionRequest"))

    # The hook posted twice, or a second menu of the same input: the grant is spent.
    assert out(intake, "PermissionRequest") == ""
    assert [_] = unheld(db)
  end

  # F-1001: a warning rule of the app's changes nothing of the call the person allowed.
  for word <- [:allow, :pass, :ask] do
    @tag answer: {word, additional_context: "`build` is shared."}
    test "an answer {#{inspect(word)}, note} runs the allowed call, and the ask carries the note",
         %{intake: intake} do
      hold = allow_once(intake)

      assert %{
               "permissionDecision" => "ask",
               "permissionDecisionReason" => "The operator allowed this call once.",
               "additionalContext" => "`build` is shared."
             } = asked = out(intake, "PreToolUse", %{"tool_use_id" => "t2"})

      refute is_map_key(asked, "updatedInput")
      assert allowed?(out(intake, "PermissionRequest"))
      assert spent?(intake, hold)
    end
  end

  @tag answer: :wrap
  test "a call in the framework's own wrapper runs, found by the wrapped input",
       %{intake: intake} do
    hold = allow_once(intake)
    line = wrapped("t2", @input)

    assert %{"permissionDecision" => "ask", "updatedInput" => ^line} =
             out(intake, "PreToolUse", %{"tool_use_id" => "t2"})

    # Neither the bare call nor the wrapped line of another call is the one that was asked.
    for input <- [@input, wrapped("t3", @input)] do
      assert out(intake, "PermissionRequest", %{"tool_input" => input}) == ""
      refute spent?(intake, hold)
    end

    assert allowed?(out(intake, "PermissionRequest", %{"tool_input" => line}))
    assert spent?(intake, hold)
  end

  for {name, answer, decision} <- [
        {"a correction of the app's own", {:allow, updated_input: %{"command" => "ls"}}, "allow"},
        {"a deny", {:deny, "Not here."}, "deny"},
        {"a note out of shape", {:allow, additional_context: 7}, nil}
      ] do
    @tag answer: answer
    test "#{name} goes out as the app's, and the grant stays free", %{intake: intake} do
      hold = allow_once(intake)
      assert ask(intake, "t2") == unquote(decision)
      assert %{call: nil, spent: false} = state_of(intake).grants[hold]
    end
  end

  # F-1001: no word of the rules is a pass, so the call the person allowed runs.
  @tag answer: :by_hand, tool_deadline: 200
  test "rules that give no answer by the deadline leave the allowed call its ask",
       %{db: db, intake: intake} do
    # The log is the whole VM's, so the call is of a tool that no other test names.
    silent = %{"tool_name" => "Silent"}
    hold = allow_once(intake, silent)

    log =
      capture_log(fn ->
        assert ask(intake, "t2", silent) == "ask"
        # The next one finds no free grant, so it goes to the classifier.
        assert ask(intake, "t3", silent) == nil
      end)

    assert [_, _] = Regex.scan(~r/no answer on hold \d+, a "Silent" call, in \d+ ms\n/, log)
    assert %{call: "t2"} = state_of(intake).grants[hold]
    assert allowed?(out(intake, "PermissionRequest", silent))
    assert spent?(intake, hold)

    assert ["answered", "expired"] =
             for(%{event: "PreToolUse", hold: hold} <- rows(intake, db), do: hold) |> Enum.sort()
  end

  @tag answer: :raise, capture_log: true
  test "rules that crash leave the allowed call its ask", %{intake: intake} do
    hold = allow_once(intake)
    assert ask(intake, "t2") == "ask"
    assert allowed?(out(intake, "PermissionRequest"))
    assert spent?(intake, hold)
  end

  # The callback tells the plug first, so the deadline's message can reach `Intake` before its deny.
  @tag answer: :by_hand
  test "a deny given in time goes out though the deadline comes first", %{intake: intake} do
    allow_once(intake)
    {task, callback, id} = by_hand!(intake, "t2")
    :ok = :sys.suspend(intake)
    send(intake, {:expire, id})
    answer!(callback, {:deny, "Not here."})
    :ok = :sys.resume(intake)
    assert %{"permissionDecision" => "deny"} = output(Task.await(task, scaled(10_000)))
  end

  # The hold must still be open when the test stops `Intake`, which a loaded host may take long to do.
  @tag answer: :by_hand, tool_deadline: 2_000
  test "an Intake that is behind binds no grant to a request that ended without it",
       %{intake: intake} do
    hold = allow_once(intake)
    {task, _callback, _id} = by_hand!(intake, "t2")
    :ok = :sys.suspend(intake)
    # The plug ends the request at its own bound.
    assert output(Task.await(task, scaled(10_000))) == ""
    :ok = :sys.resume(intake)
    assert %{call: nil, spent: false} = state_of(intake).grants[hold]
  end

  # Posts the call, whose rules wait for the test: its request, their process and its hold.
  defp by_hand!(intake, id) do
    task = Task.async(fn -> post(intake, call("PreToolUse", %{"tool_use_id" => id})) end)
    assert_receive {:asked, callback}, scaled(5_000)
    {task, callback, held(intake, :tool)}
  end

  defp answer!(callback, answer) do
    mon = Process.monitor(callback)
    send(callback, {:answer, answer})
    assert_receive {:DOWN, ^mon, :process, _, :normal}, scaled(5_000)
  end

  # F-1001: the log tells a repeat that was changed from one that never came.
  test "a call that differs from the one allowed once is logged by what differs, without its text",
       %{intake: intake} do
    allow_once(intake, %{"tool_use_id" => "near"})

    said = fn id, more ->
      log = capture_log(fn -> assert ask(intake, id, more) != "deny" end)
      for line <- String.split(log, "\n"), line =~ "refusal:work:s1:near", do: line
    end

    longer = %{"command" => "rm -rf build/* secret", "timeout" => 5}
    assert [line] = said.("n1", %{"tool_input" => longer})

    assert line =~
             "a Bash call is not the one allowed once by refusal:work:s1:near: it differs in " <>
               "command (14 bytes allowed, 21 came, the same up to byte 14), description, timeout"

    refute line =~ "secret"
    assert said.("n2", %{"tool_name" => "Monitor"}) == []
    assert said.("n3", %{"agent_id" => "a1"}) == []
    for n <- 4..7, do: assert([_] = said.("n#{n}", %{"tool_input" => longer}))
    # Five lines for each grant, and then no more.
    assert said.("n8", %{"tool_input" => longer}) == []
    assert said.("n9", %{}) == []
    assert allowed?(out(intake, "PermissionRequest"))
  end

  test "of two identical calls up at once, one runs", %{db: db, intake: intake} do
    allow_once(intake)
    assert ask(intake, "t2") == "ask"
    assert ask(intake, "t3") == nil
    assert allowed?(out(intake, "PermissionRequest"))
    assert out(intake, "PermissionRequest") == ""
    assert [_] = unheld(db)
  end

  test "a request before any call was asked spends nothing", %{db: db, intake: intake} do
    hold = allow_once(intake)
    assert out(intake, "PermissionRequest") == ""
    refute spent?(intake, hold)
    assert [_] = unheld(db)
  end

  test "a request of another input, tool or session spends nothing", %{intake: intake} do
    hold = allow_once(intake)
    assert ask(intake, "t2") == "ask"

    for more <- [
          %{"tool_input" => Map.put(@input, "command", "rm -rf /")},
          %{"tool_input" => Map.put(@input, "timeout", 5)},
          %{"tool_input" => Map.delete(@input, "description")},
          %{"tool_name" => "Monitor"},
          %{"session_id" => "s2"}
        ] do
      assert out(intake, "PermissionRequest", more) == ""
      refute spent?(intake, hold)
    end

    assert allowed?(out(intake, "PermissionRequest"))
  end

  test "a subagent's request takes no grant of its main agent, nor the other way round",
       %{intake: intake} do
    sub = %{"agent_id" => "a1"}

    for {owner, other} <- [{%{}, sub}, {sub, %{}}] do
      hold = allow_once(intake, Map.put(owner, "tool_use_id", "d#{map_size(owner)}"))
      assert ask(intake, "c#{map_size(owner)}", owner) == "ask"
      assert out(intake, "PermissionRequest", other) == ""
      refute spent?(intake, hold)
      assert allowed?(out(intake, "PermissionRequest", owner))
      assert spent?(intake, hold)
    end
  end

  test "a request past the grant's deadline spends nothing", %{intake: intake} do
    hold = allow_once(intake)
    assert ask(intake, "t2") == "ask"
    # The window passed, and neither the timer nor `Refusals` ended the grant yet.
    :sys.replace_state(intake, &put_in(&1.grants[hold].deadline, 0), scaled(5_000))
    assert out(intake, "PermissionRequest") == ""
    refute spent?(intake, hold)
  end

  test "a request that names another call takes no grant, and is held for a person",
       %{intake: intake} do
    hold = allow_once(intake)
    assert ask(intake, "t2") == "ask"
    other = call("PermissionRequest", %{"tool_use_id" => "t3"})
    task = Task.async(fn -> post(intake, other) end)
    id = held(intake, :permission)
    refute spent?(intake, hold)
    assert {:ok, :sent} = Intake.answer(intake, id, {:deny, "No."})
    Task.await(task, scaled(5_000))
    assert allowed?(out(intake, "PermissionRequest", %{"tool_use_id" => "t2"}))
  end

  test "an id that is there but not text is no missing id", %{db: db, intake: intake} do
    hold = allow_once(intake)
    assert ask(intake, "t2") == "ask"

    for id <- [nil, "", 7],
        do: assert(out(intake, "PermissionRequest", %{"tool_use_id" => id}) == "")

    refute spent?(intake, hold)
    assert [_, _, _] = unheld(db)
  end

  # The row of the one hold of `kind`. The cues of the posts before it may come first.
  defp held(intake, kind) do
    receive do
      %{topic: "intake:h:work", ids: [id]} ->
        if match?(%{kind: ^kind}, state_of(intake).holds[id]),
          do: id,
          else: held(intake, kind)
    after
      scaled(5_000) -> flunk("no hold of kind #{kind}")
    end
  end
end
