defmodule CodingAgentFramework.IntakeToolsTest do
  @moduledoc "PreToolUse and PostToolUse: the app's callbacks, the deadline, and the rows."
  use ExUnit.Case, async: true

  import CodingAgentFramework.IntakeSetup
  import CodingAgentFramework.TestHost, only: [scaled: 1, state_of: 1]

  alias CodingAgentFramework.Intake

  setup {CodingAgentFramework.IntakeSetup, :intake}

  defp tool(event, id, tool \\ "Bash"),
    do: body(event, %{"tool_use_id" => id, "tool_name" => tool, "tool_input" => %{"x" => 1}})

  defp decision(conn) do
    assert conn.status == 200
    JSON.decode!(conn.resp_body)["hookSpecificOutput"]
  end

  # A callback that tells the test each event it is asked, and answers by `answer`.
  defp telling(me, answer) do
    fn event ->
      send(me, {:asked, event})
      answer.(event)
    end
  end

  # A callback that tells the test it runs, then waits for the test's answer.
  defp waiting(me) do
    fn event ->
      send(me, {:asked, self(), event})

      receive do
        {:answer, answer} -> answer
      end
    end
  end

  test "each answer of the callback, its response, and its row", %{db: db, start: start} do
    answers = %{"t1" => :allow, "t2" => {:deny, "not here"}, "t3" => :ask, "t4" => :pass}
    callback = telling(self(), &answers[&1.tool_use_id])
    intake = start.(pre_tool_use: callback, agent: fn "work", "s1" -> "builder-1" end)

    assert %{"permissionDecision" => "allow"} =
             allow = decision(post(intake, tool("PreToolUse", "t1")))

    refute Map.has_key?(allow, "permissionDecisionReason")

    assert %{"permissionDecision" => "deny", "permissionDecisionReason" => "not here"} =
             decision(post(intake, tool("PreToolUse", "t2")))

    assert %{"permissionDecision" => "ask"} = decision(post(intake, tool("PreToolUse", "t3")))
    assert %{status: 200, resp_body: ""} = post(intake, tool("PreToolUse", "t4"))

    assert_received {:asked, event}

    assert event == %{
             agent: "builder-1",
             account: "work",
             session_id: "s1",
             cwd: nil,
             tool_name: "Bash",
             tool_input: %{"x" => 1},
             tool_use_id: "t1"
           }

    # Each call's row is its hold's: a decision's names the app as its actor; a pass has none.
    assert [r1, r2, r3, r4] = rows(intake, db)

    assert Enum.map([r1, r2, r3, r4], &{&1.key, &1.actor, &1.hold}) == [
             {"PreToolUse:s1:t1", "app", "answered"},
             {"PreToolUse:s1:t2", "app", "answered"},
             {"PreToolUse:s1:t3", "app", "answered"},
             {"PreToolUse:s1:t4", nil, "passed"}
           ]

    assert JSON.decode!(r2.decision)["hookSpecificOutput"]["permissionDecisionReason"] ==
             "not here"

    # A row keeps the tool's input only once a decision is taken (F-121's new-4).
    assert JSON.decode!(r1.data)["tool_input"] == %{"x" => 1}
    assert r4.data == nil
  end

  # F-1011: two menus are compared by it, and most calls that draw one are passed.
  test "a call's menu hash is there from its post, also when it is passed", ctx do
    intake = ctx.start.(pre_tool_use: &if(&1.tool_use_id == "t4", do: :ask, else: :pass))

    for {id, command} <- [{"t1", "ls"}, {"t2", "pwd"}, {"t3", "ls"}],
        do: assert(%{status: 200, resp_body: ""} = post(intake, bash(id, command)))

    assert %{"permissionDecision" => "ask"} = decision(post(intake, bash("t4", "ls")))

    # A call with no input has none, and its post is answered as any other's.
    no_input = body("PreToolUse", %{"tool_use_id" => "t5", "tool_name" => "Bash"})
    assert %{status: 200, resp_body: ""} = post(intake, no_input)
    assert %{status: 200} = post(intake, tool("PostToolUse", "t1"))

    rows = rows(intake, ctx.db)
    assert [%{hold: "passed", data: nil}, _, _, %{hold: "answered"}, _, _] = rows
    # No read of the rows returns it.
    refute Enum.any?(rows, &is_map_key(&1, :menu_hash))

    assert [one, two, one, one, nil, nil] = hashes(ctx.db)
    assert "2:" <> _ = one
    assert two != one
  end

  # F-1011: a menu draws the input the app gave. The wrapped line has its call's own id, as the
  # framework's wrapper of a heavy command does.
  test "a call the app rewrote has the menu hash and end of the input it gave", ctx do
    wrapped = "caf-run delegate 't4' 'alpha' -- 'make'"

    given = %{
      "t1" => {:pass, updated_input: %{"command" => "ls"}},
      "t2" => {:ask, updated_input: %{"command" => "ls"}},
      "t4" => {:allow, updated_input: %{"command" => wrapped}}
    }

    intake = ctx.start.(pre_tool_use: &Map.get(given, &1.tool_use_id, :pass))

    posts = [{"t1", "ls /a"}, {"t2", "ls /b"}, {"t3", "ls"}, {"t4", "make"}, {"t5", "make"}]
    posts = posts ++ [{"t6", wrapped}, {"t7", "ls /a"}]
    for {id, command} <- posts, do: assert(%{status: 200} = post(intake, bash(id, command)))
    settled(intake)

    # Two inputs made one are equal to each other and to a call posted so.
    assert [ls, ls, ls, wrap, make, wrap, posted] = hashes(ctx.db)
    # A call rewritten alone differs from its equal that was not.
    assert length(Enum.uniq([ls, wrap, make, posted])) == 4

    of = &Intake.MenuEnd.of(%{"tool_name" => "Bash", "tool_input" => %{"command" => &1}})
    drawn = ["ls", "ls", "ls", wrapped, "make", wrapped, "ls /a"]
    assert column(ctx.db, "menu_end") == Enum.map(drawn, of)
  end

  test "a rewritten call whose answer nobody knows was read has no menu hash or end", ctx do
    {:ok, db} = Intake.Table.open(ctx.db)
    rewritten = ~s({"hookSpecificOutput":{"updatedInput":{"command":"ls"}}})

    for {id, decision} <- [{"t1", rewritten}, {"t2", "{}"}, {"t3", rewritten}, {"t4", "{}"}] do
      row = Map.put(Intake.Event.parse(bash(id, "pwd")), :hold, "held")
      {:new, n} = Intake.Table.insert(db, "h", "work", row, 1)
      hash = if decision == rewritten, do: "1:given"

      assert Intake.Table.move(db, n, "held", "deciding", decision, 2,
               menu_hash: hash,
               menu_end: hash
             )
    end

    assert ["1:given", "2:" <> _ = posted, "1:given", posted] = hashes(ctx.db)

    # The plug ended before it said that the answer was written; then `Intake` starts again.
    for n <- [1, 2], do: assert(Intake.Table.move(db, n, "deciding", "unknown", nil, 3))
    assert [nil, ^posted, "1:given", ^posted] = hashes(ctx.db)
    Intake.Table.start(db, "h", 4, 4)
    assert [nil, ^posted, nil, ^posted] = hashes(ctx.db)
    assert [nil, "" <> _ = made, nil, made] = column(ctx.db, "menu_end")
  end

  defp bash(id, command) do
    fields = %{"tool_use_id" => id, "tool_name" => "Bash"}
    body("PreToolUse", Map.put(fields, "tool_input", %{"command" => command}))
  end

  defp hashes(path), do: column(path, "menu_hash")

  defp column(path, name) do
    {:ok, db} = Intake.Table.open(path)
    sql = "SELECT #{name} FROM intake_events ORDER BY id"
    db |> CodingAgentFramework.Store.query(sql, []) |> List.flatten()
  end

  test "a correction: the input and the context go out, and the row keeps both",
       %{db: db, start: start} do
    answers = %{
      "t1" => {:allow, updated_input: %{"x" => 2}, additional_context: "`land` runs the gates."},
      "t2" => {:deny, "use land", additional_context: "Landing is `land`'s."},
      "t3" => {:allow, additional_context: "The tests take a minute."}
    }

    intake = start.(pre_tool_use: &answers[&1.tool_use_id])

    assert decision(post(intake, tool("PreToolUse", "t1"))) == %{
             "hookEventName" => "PreToolUse",
             "permissionDecision" => "allow",
             "updatedInput" => %{"x" => 2},
             "additionalContext" => "`land` runs the gates."
           }

    assert decision(post(intake, tool("PreToolUse", "t2"))) == %{
             "hookEventName" => "PreToolUse",
             "permissionDecision" => "deny",
             "permissionDecisionReason" => "use land",
             "additionalContext" => "Landing is `land`'s."
           }

    t3 = decision(post(intake, tool("PreToolUse", "t3")))
    assert t3["additionalContext"] == "The tests take a minute."
    refute Map.has_key?(t3, "updatedInput")

    # The plug marks a row answered after it writes the response (Hold's Marked), by a cast from
    # this process; a call after it is answered once the cast was handled (F-320).
    state_of(intake)
    assert [r1, r2, r3] = rows(intake, db)
    assert Enum.map([r1, r2, r3], &{&1.actor, &1.hold}) == List.duplicate({"app", "answered"}, 3)
    # The row keeps what the agent asked and what the app sent in its place.
    assert JSON.decode!(r1.data)["tool_input"] == %{"x" => 1}
    assert JSON.decode!(r1.decision)["hookSpecificOutput"]["updatedInput"] == %{"x" => 2}
  end

  test "an answer out of shape is a pass, and its row names why", %{db: db, start: start} do
    long = String.duplicate("é", 10_001)

    answers = %{
      "t1" => {:allow, additional_context: long},
      "t2" => {:allow, updated_input: "x"},
      "t3" => {:deny, "no", updated_input: %{}},
      "t4" => {:allow, nope: 1},
      "t5" => {:allow, additional_context: String.duplicate("é", 10_000)}
    }

    intake = start.(pre_tool_use: &answers[&1.tool_use_id])

    for id <- ~w(t1 t2 t3 t4),
        do: assert(%{status: 200, resp_body: ""} = post(intake, tool("PreToolUse", id)))

    assert %{"additionalContext" => _} = decision(post(intake, tool("PreToolUse", "t5")))

    # t5's row is marked answered by the plug's cast after the response (F-319's new-3).
    state_of(intake)

    assert Enum.map(rows(intake, db), &{&1.hold, &1.problem}) == [
             {"passed", ~s(["context_too_long",10001])},
             {"passed", ~s(["bad_answer","updated_input"])},
             {"passed", ~s(["bad_answer","updated_input"])},
             {"passed", ~s(["bad_answer","nope"])},
             {"answered", nil}
           ]
  end

  # F-201: an app's rewrite of a command that depends on where it runs needs the directory.
  test "a PreToolUse event carries the cwd Claude Code posted, and nil without one",
       %{start: start} do
    intake = start.(pre_tool_use: telling(self(), fn _ -> :pass end))

    with_cwd =
      JSON.decode!(tool("PreToolUse", "t1")) |> Map.put("cwd", "/w/app") |> JSON.encode!()

    post(intake, with_cwd)
    post(intake, tool("PreToolUse", "t2"))
    assert_received {:asked, %{tool_use_id: "t1", cwd: "/w/app"}}
    assert_received {:asked, %{tool_use_id: "t2", cwd: nil}}
  end

  # F-197's new-2, F-201: an answer that does not encode as JSON never reaches the encoder.
  test "a PreToolUse answer that is not JSON is a pass, and its row names its key",
       %{db: db, start: start} do
    answers = %{
      "t1" => {:allow, updated_input: %{"command" => {:ls}}},
      "t2" => {:pass, updated_input: %{"x" => self()}},
      "t3" => {:allow, additional_context: <<255>>},
      "t4" => {:deny, <<0xC3>>},
      "t5" => {:deny, "no", additional_context: <<255>>}
    }

    intake = start.(pre_tool_use: &answers[&1.tool_use_id])

    for id <- ~w(t1 t2 t3 t4 t5),
        do: assert(%{status: 200, resp_body: ""} = post(intake, tool("PreToolUse", id)))

    assert Enum.map(rows(intake, db), &{&1.hold, &1.problem}) == [
             {"passed", ~s(["bad_answer","updated_input"])},
             {"passed", ~s(["bad_answer","updated_input"])},
             {"passed", ~s(["bad_answer","additional_context"])},
             {"passed", ~s(["bad_answer","reason"])},
             {"passed", ~s(["bad_answer","additional_context"])}
           ]

    assert Process.alive?(intake)
  end

  test "a second post of one call answers the row's decision, and asks no one",
       %{db: db, start: start} do
    intake = start.(pre_tool_use: telling(self(), fn _ -> {:deny, "no"} end))
    first = post(intake, tool("PreToolUse", "t1"))
    assert post(intake, tool("PreToolUse", "t1")).resp_body == first.resp_body
    assert_received {:asked, _}
    refute_received {:asked, _}
    assert [%{actor: "app"}] = rows(intake, db)
  end

  test "a second post of a call that passed is answered empty, and asks no one",
       %{db: db, start: start} do
    intake = start.(pre_tool_use: telling(self(), fn _ -> :pass end))
    assert %{status: 200, resp_body: ""} = post(intake, tool("PreToolUse", "t1"))
    assert %{status: 200, resp_body: ""} = post(intake, tool("PreToolUse", "t1"))
    assert_received {:asked, _}
    refute_received {:asked, _}
    assert [%{hold: "passed"}] = rows(intake, db)
  end

  test "the row says deciding before the decision is handed out", %{db: db, start: start} do
    # The decision's response is written by a stand-in for the plug, which reads the row first.
    intake = start.(pre_tool_use: fn _ -> :allow end)
    assert {:ok, {:held, id, ref, _}} = Intake.post(intake, "work", tool("PreToolUse", "t1"))
    assert_receive {^ref, {:decision, _}}, scaled(5_000)
    assert [%{id: ^id, hold: "deciding", actor: "app"}] = rows(intake, db)
    Intake.written(intake, id, ref)
    state_of(intake)
    assert [%{hold: "answered"}] = rows(intake, db)
  end

  # A deadline the read of the held row can beat on a loaded host: at 50 ms the hold had
  # expired before the read (F-223's gate run).
  test "at the deadline the response is empty, and a later decision is dropped",
       %{db: db, start: start} do
    intake = start.(pre_tool_use: waiting(self()), tool_deadline: 1_000)
    task = Task.async(fn -> post(intake, tool("PreToolUse", "t1")) end)
    assert_receive {:asked, worker, _}, scaled(5_000)
    assert [%{hold: "held", held_at: held, written_at: held}] = rows(intake, db)
    assert is_integer(held)
    assert %{status: 200, resp_body: ""} = Task.await(task, scaled(5_000))

    # Its settle moves `written_at`, never `held_at`, the hold's open (F-202).
    assert [%{hold: "expired", held_at: ^held, written_at: settled}] = rows(intake, db)
    assert settled - held >= 1_000

    mon = Process.monitor(worker)
    send(worker, {:answer, {:deny, "late"}})
    assert_receive {:DOWN, ^mon, :process, _, :normal}, scaled(5_000)
    # The late answer reached the Intake before this call: it changed nothing and still serves.
    state_of(intake)
    assert [%{hold: "expired", decision: nil}] = rows(intake, db)
    assert Process.alive?(intake)
  end

  @tag capture_log: true
  test "a crash or an exit of the callback answers an empty body", %{db: db, start: start} do
    callback = fn
      %{tool_use_id: "t1"} -> raise "boom"
      %{tool_use_id: "t2"} -> exit(:gone)
    end

    intake = start.(pre_tool_use: callback)
    assert %{status: 200, resp_body: ""} = post(intake, tool("PreToolUse", "t1"))
    assert %{status: 200, resp_body: ""} = post(intake, tool("PreToolUse", "t2"))
    assert [%{hold: "passed"}, %{hold: "passed"}] = rows(intake, db)
  end

  test "a slow callback blocks neither the Intake nor another call", %{start: start} do
    me = self()
    slow = waiting(me)
    callback = fn e -> if e.tool_use_id == "t1", do: slow.(e), else: :allow end
    intake = start.(pre_tool_use: callback)
    task = Task.async(fn -> post(intake, tool("PreToolUse", "t1")) end)
    assert_receive {:asked, worker, _}, scaled(5_000)
    assert %{"permissionDecision" => "allow"} = decision(post(intake, tool("PreToolUse", "t2")))
    assert {:ok, :stored} = Intake.post(intake, "work", body("Stop"))
    send(worker, {:answer, :allow})
    assert %{"permissionDecision" => "allow"} = decision(Task.await(task, scaled(5_000)))
  end

  test "a restart ends the open request with no decision, and its row is lost",
       %{db: db, start: start} do
    intake = start.(pre_tool_use: waiting(self()))
    task = Task.async(fn -> post(intake, tool("PreToolUse", "t1")) end)
    assert_receive {:asked, _, _}, scaled(5_000)
    assert [%{held_at: held}] = rows(intake, db)
    stop_supervised!(Intake)
    assert %{status: 200, resp_body: ""} = Task.await(task, scaled(5_000))
    start.([])
    assert_receive %{topic: "intake:h:work", ids: [_]}, scaled(5_000)
    assert [%{hold: "lost", held_at: ^held}] = rows(db)
  end

  test "a request that closes while held is lost, and the late decision dropped",
       %{db: db, start: start} do
    intake = start.(pre_tool_use: waiting(self()))
    # A stand-in for the plug that posts and goes, as a request cut while held does.
    spawn(fn -> Intake.post(intake, "work", tool("PreToolUse", "t1")) end)
    assert_receive {:asked, worker, _}, scaled(5_000)
    assert_receive %{topic: "intake:h:work"}, scaled(5_000)
    assert_receive %{topic: "intake:h:work"}, scaled(5_000)
    mon = Process.monitor(worker)
    send(worker, {:answer, :allow})
    assert_receive {:DOWN, ^mon, :process, _, :normal}, scaled(5_000)
    state_of(intake)
    assert [%{hold: "lost", decision: nil}] = rows(intake, db)
  end

  # A PostToolUse of `Bash`, with the tool's response as Claude Code 2.1.322 posts it.
  defp ran(id) do
    response = %{"stdout" => "ORIGINAL", "stderr" => "", "interrupted" => false}
    JSON.encode!(Map.put(JSON.decode!(tool("PostToolUse", id)), "tool_response", response))
  end

  test "a PostToolUse's replacement goes out as updatedToolOutput, and its row says so",
       %{db: db, start: start} do
    replaced = %{"stdout" => "REPLACED", "stderr" => "", "interrupted" => false}
    answers = %{"t1" => {:replace, replaced}, "t2" => :pass, "t3" => :ok}
    intake = start.(post_tool_use: telling(self(), &answers[&1.tool_use_id]))

    assert decision(post(intake, ran("t1"))) == %{
             "hookEventName" => "PostToolUse",
             "updatedToolOutput" => replaced
           }

    assert_received {:asked, %{tool_use_id: "t1", agent: nil} = event}
    assert event.tool_response["stdout"] == "ORIGINAL"

    # A pass, and a value that is not an answer, are an empty body: the output stays.
    assert %{status: 200, resp_body: ""} = post(intake, ran("t2"))
    assert %{status: 200, resp_body: ""} = post(intake, ran("t3"))

    assert [r1, r2, r3] = rows(intake, db)

    assert Enum.map([r1, r2, r3], &{&1.key, &1.actor, &1.hold}) == [
             {"PostToolUse:s1:t1", "app", "answered"},
             {"PostToolUse:s1:t2", nil, "passed"},
             {"PostToolUse:s1:t3", nil, "passed"}
           ]

    # The replacement's row keeps the tool and its id, and what was sent; never the output it
    # replaced, which `Transcripts` has.
    assert JSON.decode!(r1.data) == %{"tool_name" => "Bash", "tool_use_id" => "t1"}
    assert JSON.decode!(r1.decision)["hookSpecificOutput"]["updatedToolOutput"] == replaced
    assert JSON.decode!(r2.data) == %{"tool_name" => "Bash", "tool_use_id" => "t2"}
  end

  test "a PostToolUse's replacement out of shape is a pass, and its row names why",
       %{db: db, start: start} do
    # A string is what Claude Code 2.1.322 ignores; a tuple is not JSON.
    answers = %{"t1" => {:replace, "REPLACED"}, "t2" => {:replace, %{"stdout" => {:x}}}}
    intake = start.(post_tool_use: &answers[&1.tool_use_id])
    assert %{status: 200, resp_body: ""} = post(intake, ran("t1"))
    assert %{status: 200, resp_body: ""} = post(intake, ran("t2"))
    why = {"passed", ~s(["bad_answer","replace"])}
    assert Enum.map(rows(intake, db), &{&1.hold, &1.problem}) == [why, why]
    assert Process.alive?(intake)
  end

  test "a PostToolUse event carries the cwd Claude Code posted", %{start: start} do
    intake = start.(post_tool_use: telling(self(), fn _ -> :pass end))
    post(intake, ran("t1") |> JSON.decode!() |> Map.put("cwd", "/w/app") |> JSON.encode!())
    post(intake, ran("t2"))
    assert_received {:asked, %{tool_use_id: "t1", cwd: "/w/app"}}
    assert_received {:asked, %{tool_use_id: "t2", cwd: nil}}
  end

  # F-201: a note on the call it is about, as Claude Code 2.1.322 reads it from PostToolUse.
  test "a PostToolUse's context goes out as additionalContext, alone or with a replacement",
       %{db: db, start: start} do
    replaced = %{"stdout" => "REPLACED", "stderr" => "", "interrupted" => false}

    answers = %{
      "t1" => {:context, "`land` runs the gates."},
      "t2" => {:replace, replaced, context: "The output was cut."},
      "t3" => {:context, String.duplicate("é", 10_001)},
      "t4" => {:context, <<255>>},
      "t5" => {:replace, replaced, nope: 1},
      "t6" => {:context, :x}
    }

    intake = start.(post_tool_use: &answers[&1.tool_use_id])

    assert decision(post(intake, ran("t1"))) == %{
             "hookEventName" => "PostToolUse",
             "additionalContext" => "`land` runs the gates."
           }

    assert decision(post(intake, ran("t2"))) == %{
             "hookEventName" => "PostToolUse",
             "updatedToolOutput" => replaced,
             "additionalContext" => "The output was cut."
           }

    for id <- ~w(t3 t4 t5 t6),
        do: assert(%{status: 200, resp_body: ""} = post(intake, ran(id)))

    assert Enum.map(rows(intake, db), &{&1.actor, &1.hold, &1.problem}) == [
             {"app", "answered", nil},
             {"app", "answered", nil},
             {nil, "passed", ~s(["context_too_long",10001])},
             {nil, "passed", ~s(["bad_answer","context"])},
             {nil, "passed", ~s(["bad_answer","nope"])},
             {nil, "passed", ~s(["bad_answer","context"])}
           ]
  end

  test "at a PostToolUse's deadline the output stays, and a later replacement is dropped",
       %{db: db, start: start} do
    intake = start.(post_tool_use: waiting(self()), tool_deadline: 50)
    task = Task.async(fn -> post(intake, ran("t1")) end)
    assert_receive {:asked, worker, _}, scaled(5_000)
    assert %{status: 200, resp_body: ""} = Task.await(task, scaled(5_000))

    mon = Process.monitor(worker)
    send(worker, {:answer, {:replace, %{"stdout" => "late"}}})
    assert_receive {:DOWN, ^mon, :process, _, :normal}, scaled(5_000)
    state_of(intake)
    assert [%{hold: "expired", decision: nil}] = rows(intake, db)
  end

  test "a second post of a replaced call answers the replacement, and asks no one",
       %{db: db, start: start} do
    intake = start.(post_tool_use: telling(self(), fn _ -> {:replace, %{"stdout" => ""}} end))
    first = post(intake, ran("t1"))
    assert post(intake, ran("t1")).resp_body == first.resp_body
    assert_received {:asked, _}
    refute_received {:asked, _}
    assert [%{actor: "app", hold: "answered"}] = rows(intake, db)
  end

  test "with no callback a PreToolUse is stored nowhere and a PostToolUse keeps its duration",
       %{db: db, start: start} do
    intake = start.([])
    assert %{status: 200, resp_body: ""} = post(intake, tool("PreToolUse", "t1"))

    ran =
      body("PostToolUse", %{"tool_use_id" => "t1", "tool_name" => "Bash", "duration_ms" => 42})

    assert %{status: 200, resp_body: ""} = post(intake, ran)
    assert [%{event: "PostToolUse", data: data}] = rows(intake, db)

    assert JSON.decode!(data) == %{
             "tool_use_id" => "t1",
             "tool_name" => "Bash",
             "duration_ms" => 42
           }
  end

  # F-888: only this row says who started a background command, so it keeps that.
  test "a background call's row keeps its subagent, its task and its command",
       %{db: db, start: start} do
    intake = start.([])

    ran =
      body("PostToolUse", %{
        "tool_use_id" => "t1",
        "tool_name" => "Bash",
        "duration_ms" => 4,
        "agent_id" => "a1",
        "agent_type" => "general-purpose",
        "tool_input" => %{"command" => "make it", "run_in_background" => true},
        "tool_response" => %{
          "backgroundTaskId" => "b1",
          "backgroundOutputPath" => "/t/b1.output",
          "stdout" => "never kept"
        }
      })

    assert %{status: 200} = post(intake, ran)
    assert [%{data: data}] = rows(intake, db)

    assert JSON.decode!(data) == %{
             "tool_use_id" => "t1",
             "tool_name" => "Bash",
             "duration_ms" => 4,
             "agent_id" => "a1",
             "background" => %{
               "task" => "b1",
               "kind" => "bash",
               "command" => "make it",
               "output" => "/t/b1.output",
               "agent_type" => "general-purpose"
             }
           }
  end

  test "a PostToolUseFailure keeps the call's id and duration", %{db: db, start: start} do
    intake = start.([])

    failed =
      body("PostToolUseFailure", %{
        "tool_use_id" => "t2",
        "tool_name" => "Bash",
        "error" => "exit 1",
        "duration_ms" => 7
      })

    assert %{status: 200, resp_body: ""} = post(intake, failed)
    assert [%{event: "PostToolUseFailure", data: data}] = rows(intake, db)

    assert JSON.decode!(data) == %{
             "tool_use_id" => "t2",
             "tool_name" => "Bash",
             "duration_ms" => 7
           }
  end
end
