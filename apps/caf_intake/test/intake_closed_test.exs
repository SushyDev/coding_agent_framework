defmodule CodingAgentFramework.IntakeClosedTest do
  @moduledoc """
  `PreToolUse` on another host's node (F-891, `model/tla/Intake.tla`'s closed tool hook): only the
  rules' word lets a call run.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.IntakeSetup
  import CodingAgentFramework.TestHost
  import CodingAgentFramework.TestLog

  alias CodingAgentFramework.{Intake, Store}
  alias CodingAgentFramework.Intake.{Once, Table}

  @moduletag :capture_log
  @again "caf gave no answer in time. Repeat the call."

  setup {CodingAgentFramework.IntakeSetup, :intake}

  setup %{start: start} do
    known = [closed: true, agent: fn _account, _session -> "builder-1" end]
    {:ok, start: fn opts -> start.(Keyword.merge(known, opts)) end}
  end

  defp tool(id, input \\ %{}),
    do: body("PreToolUse", %{"tool_use_id" => id, "tool_name" => "Bash", "tool_input" => input})

  # A callback that tells the test it runs, then waits for the test's answer.
  defp waiting(me) do
    fn event ->
      send(me, {:asked, self(), event.tool_use_id})

      receive do
        {:answer, answer} -> answer
      end
    end
  end

  defp posted(intake, id), do: Task.async(fn -> post(intake, tool(id)) end)
  defp got(task), do: Task.await(task, scaled(20_000))

  defp asked(id) do
    assert_receive {:asked, callback, ^id}, scaled(5_000)
    callback
  end

  defp word(conn) do
    assert conn.status == 200
    JSON.decode!(conn.resp_body)["hookSpecificOutput"]["permissionDecision"]
  end

  defp reason(conn),
    do: JSON.decode!(conn.resp_body)["hookSpecificOutput"]["permissionDecisionReason"]

  # Returns once a second post waits beside the one held.
  defp joined(intake) do
    joined = fn ->
      [hold] = Map.values(state_of(intake).holds)
      if hold[:older], do: {:ok, hold}
    end

    assert {:ok, _hold} = await(joined, scaled(10_000))
  end

  test "each answer of the rules is a stored decision, and only their word is no refusal",
       %{db: db, start: start} do
    rules = fn
      %{tool_use_id: "allow"} -> :allow
      %{tool_use_id: "deny"} -> {:deny, "not here"}
      %{tool_use_id: "pass"} -> :pass
      %{tool_use_id: "shape"} -> {:allow, nope: 1}
      %{tool_use_id: "junk"} -> :what
      %{tool_use_id: "raise"} -> raise "a text"
      %{tool_use_id: "exit"} -> exit(:gone)
    end

    intake = start.(pre_tool_use: rules)
    assert word(post(intake, tool("allow"))) == "allow"
    assert reason(post(intake, tool("deny"))) == "not here"
    assert %{status: 200, resp_body: "{}"} = post(intake, tool("pass"))

    for id <- ~w(shape junk raise exit) do
      conn = post(intake, tool(id))
      assert {word(conn), reason(conn)} == {"deny", @again}
    end

    assert Enum.map(rows(intake, db), &{&1.hold, &1.actor, &1.problem}) == [
             {"answered", "app", nil},
             {"answered", "app", nil},
             {"answered", "app", nil},
             {"answered", "caf", ~s(["bad_answer","nope"])},
             {"answered", "caf", ~s(["bad_answer","shape"])},
             {"answered", "caf", ~s(["rules","Elixir.RuntimeError"])},
             {"answered", "caf", ~s(["rules","gone"])}
           ]

    # Rule 3: a call asked again gets the answer it has, a pass too.
    assert %{status: 200, resp_body: "{}"} = post(intake, tool("pass"))
  end

  test "a rules' process that is killed refuses its call", %{start: start} do
    intake = start.(pre_tool_use: waiting(self()))
    task = posted(intake, "t1")
    Process.exit(asked("t1"), :kill)
    assert reason(got(task)) == @again
  end

  test "a session with no agent's row is denied, unasked, and logged once", %{start: start} do
    {me, row} = {self(), :atomics.new(1, [])}
    agent = fn _, _ -> if :atomics.get(row, 1) == 1, do: "builder-1" end

    rules = fn event ->
      send(me, {:asked, self(), event.tool_use_id})
      :allow
    end

    intake = start.(pre_tool_use: rules, agent: agent)

    log =
      capture_log(fn ->
        for id <- ~w(t1 t2) do
          conn = post(intake, tool(id))
          assert word(conn) == "deny"
          assert reason(conn) =~ "no row for this session's agent"
          assert reason(conn) =~ "repeat the call once"
        end

        settled(intake)
      end)

    assert length(String.split(log, "session s1 of work has no agent's row")) == 2
    refute_received {:asked, _, _}

    # The deny stands for its call, and a call made once the row is there is decided anew.
    :atomics.put(row, 1, 1)
    assert word(post(intake, tool("t1"))) == "deny"
    assert word(post(intake, tool("t3"))) == "allow"
  end

  test "an allow is not stored once the agent's row is gone", %{start: start} do
    row = :atomics.new(1, [])
    :atomics.put(row, 1, 1)
    agent = fn _, _ -> if :atomics.get(row, 1) == 1, do: "builder-1" end
    intake = start.(pre_tool_use: waiting(self()), agent: agent)

    task = posted(intake, "t1")
    callback = asked("t1")
    :atomics.put(row, 1, 0)
    send(callback, {:answer, :allow})
    assert reason(got(task)) =~ "no row for this session's agent"
  end

  test "the deadline refuses the call, and that stands", %{db: db, start: start} do
    intake = start.(pre_tool_use: waiting(self()), tool_deadline: 200)
    task = posted(intake, "t1")
    callback = asked("t1")
    assert reason(got(task)) == @again

    send(callback, {:answer, :allow})
    assert reason(post(intake, tool("t1"))) == @again
    refute_received {:asked, _, _}
    assert [%{hold: "answered", actor: "caf"}] = rows(intake, db)
  end

  test "two posts of one id wait for one answer of the rules", %{start: start} do
    intake = start.(pre_tool_use: waiting(self()), tool_deadline: scaled(8_000))
    first = posted(intake, "t1")
    callback = asked("t1")
    second = posted(intake, "t1")
    joined(intake)
    refute_received {:asked, _, _}

    send(callback, {:answer, :allow})
    assert {word(got(first)), word(got(second))} == {"allow", "allow"}
    refute_received {:asked, _, _}
  end

  test "a post that breaks off leaves its rules running, and the next ask gets their word",
       %{db: db, start: start} do
    intake = start.(pre_tool_use: waiting(self()), tool_deadline: scaled(8_000))
    task = posted(intake, "t1")
    callback = asked("t1")
    Task.shutdown(task, :brutal_kill)
    settled(intake)

    mon = Process.monitor(callback)
    send(callback, {:answer, :allow})
    assert_receive {:DOWN, ^mon, :process, _, :normal}, scaled(5_000)
    assert [%{hold: "unknown", decision: decision}] = rows(intake, db)
    assert %{status: 200, resp_body: ^decision} = post(intake, tool("t1"))
    refute_received {:asked, _, _}
  end

  test "a busy store at the deadline is no word: 503, nothing decided, and the next ask decides",
       %{db: db, start: start} do
    intake = start.(pre_tool_use: waiting(self()), tool_deadline: scaled(1_000), repay: 100)
    task = posted(intake, "t1")
    callback = asked("t1")

    {:ok, held} = await(fn -> Store.hold(db) end, scaled(10_000))
    send(callback, {:answer, :allow})
    assert %{status: 503, resp_body: ""} = got(task)
    # The plug's own bound may give the 503 while `Intake` still tries the store. Let go then, the
    # rules' word would be stored, and the next post would rightly read it.
    dropped = fn ->
      if :sys.get_state(intake, scaled(10_000)).holds == %{}, do: {:ok, :dropped}
    end

    assert {:ok, :dropped} = await(dropped, scaled(15_000))
    :ok = Store.let_go(held)
    assert [%{decision: nil}] = rows(db)

    again = fn ->
      case post(intake, tool("t1")) do
        %{status: 503} -> nil
        conn -> {:ok, conn}
      end
    end

    task = Task.async(fn -> await(again, scaled(15_000)) end)
    send(asked("t1"), {:answer, {:deny, "not here"}})
    assert {:ok, conn} = got(task)
    assert reason(conn) == "not here"
  end

  test "a post that never gets its row is no word", %{db: db, start: start} do
    intake = start.(pre_tool_use: fn _ -> :allow end, tool_deadline: scaled(500), repay: 60_000)
    {:ok, held} = await(fn -> Store.hold(db) end, scaled(10_000))
    assert %{status: 503} = post(intake, tool("t1"))
    :ok = Store.let_go(held)
    assert rows(db) == []
  end

  test "Intake ends with a call in hand: 503, and the next one decides it anew",
       %{db: db, start: start} do
    intake = start.(pre_tool_use: waiting(self()))
    task = posted(intake, "t1")
    callback = asked("t1")
    Process.exit(callback, :kill)
    assert reason(got(task)) == @again

    task = posted(intake, "t2")
    asked("t2")
    mon = Process.monitor(intake)
    Process.exit(intake, :kill)
    assert_receive {:DOWN, ^mon, :process, _, :killed}, scaled(5_000)
    assert %{status: 503} = got(task)

    # The test's supervisor started another, whose settle leaves the row without a decision.
    settled_row = fn ->
      case rows(db) do
        [_, %{hold: "lost", decision: nil}] -> {:ok, :lost}
        _ -> nil
      end
    end

    assert {:ok, :lost} = await(settled_row, scaled(10_000))
    [next] = for {Intake, pid, _, _} <- Supervisor.which_children(supervisor()), do: pid
    task = posted(next, "t2")
    send(asked("t2"), {:answer, :allow})
    assert word(got(task)) == "allow"
    # What the first `Intake` stored stands.
    assert reason(post(next, tool("t1"))) == @again
  end

  test "a drain gives a closed hook no word, and the call can be asked again",
       %{db: db, start: start} do
    intake = start.(pre_tool_use: waiting(self()))
    task = posted(intake, "t1")
    asked("t1")
    assert {:ok, %{passed: 0, lost: 1}} = Intake.drain(intake)
    assert %{status: 503} = got(task)
    assert [%{hold: "lost", decision: nil}] = rows(intake, db)

    # One that comes during the drain gets no word either.
    assert %{status: 503} = post(intake, tool("t2"))
    {:ok, :open} = Intake.reopen(intake)
    task = posted(intake, "t1")
    send(asked("t1"), {:answer, :pass})
    assert %{status: 200, resp_body: "{}"} = got(task)
  end

  test "a crash with a call in hand shows neither the call nor the secret", %{start: start} do
    wait = waiting(self())
    rules = &if(&1.tool_use_id == "t1", do: raise("marked-input"), else: wait.(&1))
    intake = start.(pre_tool_use: rules)
    mon = Process.monitor(intake)

    log =
      capture_log(fn ->
        assert reason(post(intake, tool("t1", %{"command" => "marked-input"}))) == @again
        task = Task.async(fn -> post(intake, tool("t2", %{"command" => "marked-input"})) end)
        asked("t2")
        # A message no clause takes: its error holds the message and the whole state as arguments.
        send(intake, {:no_such_message, "marked-input"})
        assert_receive {:DOWN, ^mon, :process, _, reason}, scaled(5_000)
        refute inspect(reason, limit: :infinity, printable_limit: :infinity) =~ "marked-input"
        assert %{status: 503} = got(task)
      end)

    assert log =~ "FunctionClauseError"
    refute log =~ "marked-input"
    refute log =~ secret()
  end

  test "the other hooks stay open", %{start: start} do
    intake = start.(post_tool_use: fn _ -> :pass end)
    done = body("PostToolUse", %{"tool_use_id" => "t1", "tool_name" => "Bash"})
    assert %{status: 200, resp_body: ""} = post(intake, done)
    # No rules at all: the closed hook still has its word.
    assert %{status: 200, resp_body: "{}"} = post(intake, tool("t2"))
  end

  # The deadline is short, so that a hold would end as `expired` and not hang the test.
  test "no hook waits for a person: a request and a denial are stored, and never held",
       %{db: db, start: start} do
    intake = start.(deadline: 1_000)

    for event <- ["PermissionRequest", "PermissionDenied"] do
      fields = %{"tool_use_id" => event, "tool_name" => "Bash", "reason" => "risky"}
      assert %{status: 200, resp_body: ""} = post(intake, body(event, fields))
    end

    rows = rows(intake, db)
    assert Enum.sort(Enum.map(rows, & &1.event)) == ["PermissionDenied", "PermissionRequest"]

    for row <- rows do
      assert %{hold: nil, actor: "nobody", held_at: nil, deadline: nil, decision: nil} = row
      assert {:refused, _} = Intake.answer(intake, row.id, :retry)
    end

    assert state_of(intake).holds == %{}
  end

  test "a Stop at the cap ends the turn, and is no person's prompt", %{db: db, start: start} do
    intake = start.(stop: fn _ -> {:block, "go on"} end, stop_cap: 2, stop_deadline: 1_000)
    assert %{status: 200, resp_body: "{" <> _} = post(intake, body("Stop"))
    assert %{status: 200, resp_body: ""} = post(intake, body("Stop"))

    assert [%{hold: "answered", actor: "app"}, last] = Enum.sort_by(rows(intake, db), & &1.id)
    assert %{hold: "passed", actor: "nobody", prompt: nil} = last
  end

  defp supervisor do
    {:ok, pid} = ExUnit.fetch_test_supervisor()
    pid
  end

  # A grant of the one call `tool/2` makes with this input.
  defp give(intake, input \\ %{"command" => "make it"}, for_ms \\ 600_000) do
    call = %{account: "work", session: "s1", subagent: nil, tool: "Bash", input: input}
    Intake.give_once(intake, call, System.os_time(:millisecond) + for_ms)
  end

  defp made(id), do: tool(id, %{"command" => "make it"})

  defp settle(db, outcome) do
    {:ok, table} = Table.open(db)
    [held] = Once.held(table)
    true = Once.settle(table, held, outcome, System.os_time(:millisecond))
    held.call
  end

  # Returns once the call with this id waits for a grant that another holds.
  defp waits(intake) do
    waits = fn ->
      if Enum.any?(Map.values(state_of(intake).holds), & &1[:waits]), do: :ok
    end

    assert await(fn -> if waits.(), do: {:ok, :waits} end, scaled(10_000)) == {:ok, :waits}
  end

  test "a one-time allow is taken by one call, whatever the rules let go on",
       %{db: db, start: start} do
    for {answer, n} <- Enum.with_index([:pass, :allow, :ask]) do
      intake = start.(pre_tool_use: fn _ -> answer end)
      {:ok, _id} = give(intake)
      assert word(post(intake, made("t#{n}"))) == "allow"
      assert %{actor: "once"} = List.last(rows(intake, db))
      # A second post of the same call gets the same word, and takes nothing.
      assert word(post(intake, made("t#{n}"))) == "allow"
      assert settle(db, :used) == "t#{n}"
      stop_supervised!(Intake)
    end
  end

  test "a deny, a correction, another input and a late call leave the allow",
       %{db: db, start: start} do
    rules = fn
      %{tool_use_id: "deny"} -> {:deny, "not here"}
      %{tool_use_id: "fix"} -> {:allow, updated_input: %{"command" => "make"}}
      _ -> :pass
    end

    intake = start.(pre_tool_use: rules)
    {:ok, _late} = give(intake, %{"command" => "make it"}, -1)
    assert post(intake, made("late")).resp_body == "{}"
    {:ok, _id} = give(intake)
    assert reason(post(intake, made("deny"))) == "not here"
    assert word(post(intake, made("fix"))) == "allow"
    assert post(intake, tool("other", %{"command" => "make"})).resp_body == "{}"
    {:ok, table} = Table.open(db)
    assert Once.held(table) == []
    assert word(post(intake, made("t1"))) == "allow"
    assert [%{call: "t1"}] = Once.held(table)
  end

  test "a repeat waits for the call that holds the allow, and takes it when that never ran",
       %{db: db, start: start} do
    intake = start.(pre_tool_use: fn _ -> :pass end, tool_deadline: scaled(8_000))
    {:ok, _id} = give(intake)
    assert word(post(intake, made("t1"))) == "allow"

    second = Task.async(fn -> post(intake, made("t2")) end)
    waits(intake)
    assert settle(db, :free) == "t1"
    Intake.once_settled(intake)
    assert word(got(second)) == "allow"

    # The second call ran, so the third goes by Claude Code's own rules.
    third = Task.async(fn -> post(intake, made("t3")) end)
    waits(intake)
    assert settle(db, :used) == "t2"
    Intake.once_settled(intake)
    assert got(third).resp_body == "{}"
  end

  test "a repeat that waits past its deadline is refused, and a restart keeps the allow held",
       %{db: db, start: start} do
    intake = start.(pre_tool_use: fn _ -> :pass end, tool_deadline: 200)
    {:ok, _id} = give(intake)
    assert word(post(intake, made("t1"))) == "allow"
    assert reason(post(intake, made("t2"))) == @again

    stop_supervised!(Intake)
    intake = start.(pre_tool_use: fn _ -> :pass end, tool_deadline: 200)
    assert reason(post(intake, made("t3"))) == @again
    assert settle(db, :free) == "t1"
    assert word(post(intake, made("t4"))) == "allow"
  end

  test "an Intake that is not closed takes no such allow", %{start: start} do
    assert give(start.(closed: false)) == {:refused, :not_closed}
  end
end
