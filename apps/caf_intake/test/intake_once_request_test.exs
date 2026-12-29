defmodule CodingAgentFramework.IntakeOnceRequestTest do
  @moduledoc """
  A `PermissionRequest` with no `tool_use_id`, as Claude Code posts it, against an allow once's
  grant (F-994, `model/tla/AllowOnce.tla`'s `Request`). A real `Intake` holds each post; the test
  plays Claude Code. An `Agent` tool's subagent posts under its main agent's session, with an
  `agent_id`.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.IntakeSetup
  import CodingAgentFramework.TestHost, only: [await: 2, scaled: 1, state_of: 1]
  import CodingAgentFramework.TestLog

  alias CodingAgentFramework.{Intake, Store}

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
    {:ok, intake: start.([pre_tool_use: pre, wraps: wraps, repay: 100] ++ deadline)}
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
    hold = allow_once(intake)
    {task, callback, id} = by_hand!(intake, "t2")
    :ok = :sys.suspend(intake)
    send(intake, {:expire, id})
    answer!(callback, {:deny, "Not here."})
    :ok = :sys.resume(intake)
    assert %{"permissionDecision" => "deny"} = output(Task.await(task, scaled(10_000)))
    # The plug had the `ask`, and wrote the deny in its place (F-1006).
    assert %{call: nil, spent: false} = state_of(intake).grants[hold]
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

  # F-1006, `AllowOnce.tla`'s DeadlineDrops, and FreeKeepsWrap for the wrapped call.
  for {name, answer} <- [
        {"a call", :pass},
        {"a call in the framework's wrapper", :wrapped}
      ] do
    @tag answer: :by_hand, tool_deadline: 4_000
    test "the ask of #{name} that a busy store drops at its deadline frees the grant",
         %{db: db, intake: intake} do
      hold = allow_once(intake)
      %{deadline: deadline} = state_of(intake).grants[hold]
      {task, callback, _id} = by_hand!(intake, "t2")
      locked = lock(db)

      log =
        capture_log(fn ->
          answer!(callback, unquote(answer), "t2")
          assert output(Task.await(task, scaled(10_000))) == ""
          assert %{call: nil, spent: false, deadline: ^deadline} = state_of(intake).grants[hold]
        end)

      assert log =~ "the ask for the call allowed once by refusal:work:s1:t1 was not sent"
      :ok = Store.let_go(locked)
      runs_again(intake, hold, unquote(answer))
    end
  end

  # ClosedFirst, for an `ask` that waits for the store.
  @tag answer: :by_hand, capture_log: true
  test "an owed ask whose request ends frees the grant", %{db: db, intake: intake} do
    hold = allow_once(intake)
    {task, callback, id} = by_hand!(intake, "t2")
    locked = lock(db)
    answer!(callback, :pass)
    owed = fn -> if {:owed_decision, id} in state_of(intake).owed, do: {:ok, :owed} end
    assert {:ok, :owed} = await(owed, scaled(10_000))
    assert %{call: "t2"} = state_of(intake).grants[hold]
    kill!(task)
    assert %{call: nil, spent: false} = state_of(intake).grants[hold]
    :ok = Store.let_go(locked)
    runs_again(intake, hold, :pass)
  end

  # ClosedFirst, for a request that ended before `Intake` came to the answer.
  @tag answer: :by_hand, capture_log: true
  test "an ask sent to a request that had ended frees the grant", %{intake: intake} do
    hold = allow_once(intake)
    {task, callback, _id} = by_hand!(intake, "t2")
    :ok = :sys.suspend(intake)
    answer!(callback, :pass)
    kill!(task)
    :ok = :sys.resume(intake)
    assert %{call: nil, spent: false} = state_of(intake).grants[hold]
    runs_again(intake, hold, :pass)
  end

  # ClosedFirst by the plug's own word. A web server's process lives on after a request, so nothing
  # else tells `Intake`. The store holds `Intake` past the plug's bound, and is free before its own.
  @tag answer: :by_hand, tool_deadline: 1_000, capture_log: true
  test "an ask that comes after the plug's own bound frees the grant", %{db: db, intake: intake} do
    hold = allow_once(intake)
    me = self()
    event = call("PreToolUse", %{"tool_use_id" => "t2"})

    server =
      start_supervised!(
        {Task,
         fn ->
           send(me, {:out, output(post(intake, event))})
           receive do: (:stop -> :ok)
         end}
      )

    assert_receive {:asked, _callback}, scaled(5_000)
    locked = lock(db)
    assert_receive {:out, ""}, scaled(10_000)
    :ok = Store.let_go(locked)
    assert %{call: nil, spent: false} = state_of(intake).grants[hold]
    assert Process.alive?(server)

    # The request's process ends later, when the next repeat has the grant: it keeps it.
    assert repeat(intake, "t3", :pass) == "ask"
    :ok = stop_supervised(Task)
    assert %{call: "t3", spent: false} = state_of(intake).grants[hold]
    assert allowed?(out(intake, "PermissionRequest"))
    assert spent?(intake, hold)
  end

  # AskUnsure: the plug had the `ask`, and ended before it said that it wrote it.
  @tag answer: :by_hand
  test "an ask that may have been read keeps the grant", %{db: db, intake: intake} do
    hold = allow_once(intake)
    {task, callback, id} = by_hand!(intake, "t2")
    true = :erlang.suspend_process(task.pid)
    answer!(callback, :pass)
    assert %{deciding: true} = state_of(intake).holds[id]
    kill!(task)
    assert %{call: "t2", spent: false} = state_of(intake).grants[hold]
    assert ["unknown"] = for(%{id: ^id, hold: hold} <- rows(intake, db), do: hold)
    assert repeat(intake, "t3", :pass) == nil
    # Its menu may be up, and its request runs it.
    assert allowed?(out(intake, "PermissionRequest"))
    assert spent?(intake, hold)
  end

  # FreeSpent: another call of the same input has its menu up, and its request comes between.
  @tag answer: :by_hand
  test "an ask not sent frees no grant that another call spent meanwhile", %{intake: intake} do
    hold = allow_once(intake)
    {task, callback, _id} = by_hand!(intake, "t2")
    :ok = :sys.suspend(intake)
    answer!(callback, :pass)
    queued = queue(intake)
    request = Task.async(fn -> out(intake, "PermissionRequest") end)
    more = fn -> if queue(intake) > queued, do: {:ok, :more} end
    assert {:ok, :more} = await(more, scaled(5_000))
    kill!(task)
    :ok = :sys.resume(intake)
    assert allowed?(Task.await(request, scaled(10_000)))
    assert %{call: "t2", spent: true} = state_of(intake).grants[hold]
    assert repeat(intake, "t3", :pass) == nil
    assert out(intake, "PermissionRequest") == ""
  end

  # F-1020, `AllowOnce.tla`'s Look.
  test "a held denial takes no answer of a voided act, or of an older one, and one of the next",
       %{intake: intake} do
    denied = call("PermissionDenied", %{"tool_use_id" => "t1", "reason" => "No."})
    task = Task.async(fn -> post(intake, denied) end)
    hold = held(intake, :denied)
    once = {:retry_once, 600_000}

    assert {:ok, :held} = Intake.void(intake, hold, 7)
    for act <- [6, 7], do: assert({:refused, {:void, ^act}} = answer(intake, hold, once, act))
    assert {:refused, :no_grant} = Intake.grant(intake, hold, :read)

    assert {:ok, :sent} = answer(intake, hold, once, 8)
    assert output(Task.await(task, scaled(5_000)))["retry"] == true
    assert {:ok, :given} = Intake.void(intake, hold, 8)
    assert {:ok, %{spent: false}} = Intake.grant(intake, hold, :read)
  end

  defp answer(intake, hold, decision, act),
    do: Intake.answer(intake, hold, decision, by: "op", act: act)

  # F-1020, `AllowOnce.tla`'s End: only what the plug marked as written is sure.
  describe "a grant's end" do
    test "is expired_unused with no repeat, the same word again, and no later repeat runs on it",
         %{intake: intake} do
      hold = allow_once(intake)
      assert {:ok, :expired_unused} = Intake.grant(intake, hold, :end)
      assert {:ok, :expired_unused} = Intake.grant(intake, hold, :end)

      for step <- [:read, :arm],
          do: assert({:refused, :no_grant} = Intake.grant(intake, hold, step))

      assert ask(intake, "t2") == nil
      assert out(intake, "PermissionRequest") == ""

      # The grant's own backstop drops the word.
      %{ref: ref} = state_of(intake).ended_grants[hold]
      send(intake, {:grant_expire, hold, make_ref()})
      assert {:ok, :expired_unused} = Intake.grant(intake, hold, :end)
      send(intake, {:grant_expire, hold, ref})
      assert {:refused, :no_grant} = Intake.grant(intake, hold, :end)
    end

    test "is expired_unused after an ask that was written and no request", %{intake: intake} do
      hold = allow_once(intake)
      assert ask(intake, "t2") == "ask"
      written!(intake, hold)
      assert {:ok, :expired_unused} = Intake.grant(intake, hold, :end)
    end

    test "is unknown after an ask that may not have been read, and ran once its request came",
         %{intake: intake} do
      for {id, word} <- [{"t1", :unknown}, {"u1", :ran}] do
        hold = allow_once(intake, %{"tool_use_id" => id})
        kill!(unread!(intake, "PreToolUse", %{"tool_use_id" => id <> "again"}))
        assert %{answer: :unsure} = state_of(intake).grants[hold]

        if word == :ran do
          assert allowed?(out(intake, "PermissionRequest"))
          written!(intake, hold)
        end

        assert {:ok, ^word} = Intake.grant(intake, hold, :end)
      end
    end

    test "waits for the allow until its deadline, and is ran once it is written",
         %{intake: intake} do
      hold = allow_once(intake)
      assert ask(intake, "t2") == "ask"
      task = unread!(intake, "PermissionRequest")
      assert {:ok, %{deadline: deadline}} = Intake.grant(intake, hold, :read)
      assert {:refused, {:answering, ^deadline}} = Intake.grant(intake, hold, :end)
      true = :erlang.resume_process(task.pid)
      assert allowed?(output(Task.await(task, scaled(10_000))))
      written!(intake, hold)
      assert {:ok, :ran} = Intake.grant(intake, hold, :end)
    end

    test "is not ran by a late mark of the ask, with the allow on its way", %{intake: intake} do
      hold = allow_once(intake)
      asked = unread!(intake, "PreToolUse", %{"tool_use_id" => "t2"})
      request = unread!(intake, "PermissionRequest")
      true = :erlang.resume_process(asked.pid)
      assert %{"permissionDecision" => "ask"} = output(Task.await(asked, scaled(10_000)))
      marked = fn -> if map_size(state_of(intake).holds) == 1, do: {:ok, :marked} end
      assert {:ok, :marked} = await(marked, scaled(10_000))
      assert {:refused, {:answering, _}} = Intake.grant(intake, hold, :end)
      kill!(request)
      assert {:ok, :unknown} = Intake.grant(intake, hold, :end)
    end

    test "is unknown with the allow on its way at the deadline", %{intake: intake} do
      hold = allow_once(intake)
      assert ask(intake, "t2") == "ask"
      task = unread!(intake, "PermissionRequest")
      :sys.replace_state(intake, &put_in(&1.grants[hold].deadline, 0), scaled(5_000))
      assert {:ok, :unknown} = Intake.grant(intake, hold, :end)
      # The answer comes later, and the word stays.
      true = :erlang.resume_process(task.pid)
      assert allowed?(output(Task.await(task, scaled(10_000))))
      assert {:ok, :unknown} = Intake.grant(intake, hold, :end)
    end

    test "is unknown when the request ended before its allow was marked", %{intake: intake} do
      hold = allow_once(intake)
      assert ask(intake, "t2") == "ask"
      kill!(unread!(intake, "PermissionRequest"))
      assert {:ok, :unknown} = Intake.grant(intake, hold, :end)
    end

    # The web server's process lives on after a request, so the plug's own word is the end.
    test "is unknown at the plug's word that no allow was sent, which cues", %{intake: intake} do
      hold = allow_once(intake)
      assert ask(intake, "t2") == "ask"
      task = unread!(intake, "PermissionRequest")

      [{id, %{ref: ref}}] =
        Enum.filter(state_of(intake).holds, &match?({_, %{spends: ^hold}}, &1))

      cues()
      Intake.unsent(intake, id, ref)
      assert {:ok, :unknown} = Intake.grant(intake, hold, :end)
      assert_received %{topic: "intake:h:work", ids: [^id]}
      kill!(task)
      assert {:ok, :unknown} = Intake.grant(intake, hold, :end)
    end
  end

  # The post of a call the grant answers, its process stopped with the answer unread.
  defp unread!(intake, event, more \\ %{}) do
    :ok = :sys.suspend(intake)
    task = Task.async(fn -> post(intake, call(event, more)) end)
    pid = task.pid

    asked = fn ->
      {:messages, messages} = Process.info(intake, :messages)
      if Enum.any?(messages, &match?({:"$gen_call", {^pid, _}, _}, &1)), do: {:ok, :asked}
    end

    assert {:ok, :asked} = await(asked, scaled(10_000))
    true = :erlang.suspend_process(pid)
    :ok = :sys.resume(intake)

    out? = fn ->
      if Enum.any?(state_of(intake).holds, &match?({_, %{pid: ^pid, deciding: true}}, &1)),
        do: {:ok, :out}
    end

    assert {:ok, :out} = await(out?, scaled(10_000))
    task
  end

  # The plug's mark comes after the response that the test read.
  defp written!(intake, hold) do
    written = fn -> if state_of(intake).grants[hold].answer == :written, do: {:ok, :written} end
    assert {:ok, :written} = await(written, scaled(10_000))
  end

  defp cues do
    receive do
      %{topic: _} -> cues()
    after
      0 -> :ok
    end
  end

  # The next repeat is asked, and its request runs it: the person is not asked again.
  defp runs_again(intake, hold, answer) do
    free = fn -> if state_of(intake).owed == [], do: {:ok, :free} end
    assert {:ok, :free} = await(free, scaled(10_000))
    assert repeat(intake, "t3", answer) == "ask"
    input = if answer == :wrapped, do: wrapped("t3", @input), else: @input
    assert allowed?(out(intake, "PermissionRequest", %{"tool_input" => input}))
    assert spent?(intake, hold)
  end

  defp repeat(intake, id, answer) do
    {task, callback, _id} = by_hand!(intake, id)
    answer!(callback, answer, id)

    case output(Task.await(task, scaled(10_000))) do
      "" -> nil
      output -> output["permissionDecision"]
    end
  end

  # One try is a race with Intake's own writes, which take the lock for a moment too.
  defp lock(db) do
    {:ok, locked} = await(fn -> Store.hold(db) end, scaled(10_000))
    locked
  end

  # Ends the process of a request, as a web server's ends with its connection.
  defp kill!(task) do
    Process.unlink(task.pid)
    mon = Process.monitor(task.pid)
    Process.exit(task.pid, :kill)
    assert_receive {:DOWN, ^mon, :process, _, :killed}, scaled(5_000)
  end

  defp queue(intake), do: elem(Process.info(intake, :message_queue_len), 1)

  # Posts the call, whose rules wait for the test: its request, their process and its hold.
  defp by_hand!(intake, id) do
    task = Task.async(fn -> post(intake, call("PreToolUse", %{"tool_use_id" => id})) end)
    assert_receive {:asked, callback}, scaled(5_000)
    {task, callback, held(intake, :tool)}
  end

  defp answer!(callback, answer, id \\ nil)

  defp answer!(callback, :wrapped, id),
    do: answer!(callback, wrap(%{tool_use_id: id, tool_input: @input}))

  defp answer!(callback, answer, _id) do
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
