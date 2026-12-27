defmodule CodingAgentFramework.Delegates.TurnTest do
  @moduledoc "The pure part of `Delegates`: a start's checks and what a `Stream` row says."
  use ExUnit.Case, async: true

  doctest CodingAgentFramework.Delegates.OnHost

  alias CodingAgentFramework.Delegates.{Table, Turn}
  alias CodingAgentFramework.Sessions.Hosts
  alias CodingAgentFramework.Stream.Fold
  alias CodingAgentFramework.TestHost

  doctest Turn
  doctest Table

  @project %{name: "app", branches: ~r/\Aunit\//, cap: 2}
  @row %{brief_uuid: "b1", resume_uuid: nil}

  test "a start names a project it was given and a branch its pattern takes" do
    projects = %{"app" => @project, "odd" => %{name: "odd"}, "zero" => %{@project | cap: 0}}
    assert {:ok, %{name: "app", cap: 2}} = Turn.check(projects, "app", "unit/one")
    assert {:refused, {:unknown_project, "web"}} = Turn.check(projects, "web", "unit/one")
    assert {:refused, {:bad, :branch}} = Turn.check(projects, "app", "main")
    assert {:refused, {:bad, :branch}} = Turn.check(projects, "app", nil)
    assert {:refused, {:bad, :project}} = Turn.check(projects, "odd", "unit/one")
    assert {:refused, {:bad, :cap}} = Turn.check(projects, "zero", "unit/one")
  end

  # F-975: an end's own turn may leave a command open, brought in as a line or by a hook.
  test "a turn that took an end and left a command open holds the report" do
    for hook? <- [false, true] do
      fold = begun(Fold.new(), "b1") |> Fold.event(turn_result("It runs.", "r1", ["b1"]))
      fold = begun(fold, "p1")

      {fold, end_uuid} =
        if hook?, do: {elem(Fold.hook(fold, ["e1"], 1), 1), "e1"}, else: {fold, "p1"}

      rows = [%{status: "delivered", marks: [end_uuid], later: true}]
      first = fold.messages["b1"].result
      assert {{:finished, %{text: "It runs."}}, ^rows} = Turn.ends(@row, fold, first, rows)

      task = %{"type" => "system", "subtype" => "task_started", "task_id" => "t1"}
      fold = Fold.event(fold, Map.put(task, "description", "the tests"))
      fold = Fold.event(fold, turn_result("Red; I test.", "r2", ["p1"]))
      assert {{:open, %{work: %{"t1" => "the tests"}}}, []} = Turn.ends(@row, fold, first, rows)

      done = %{"type" => "system", "subtype" => "task_notification", "task_id" => "t1"}
      fold = fold |> Fold.event(done) |> Fold.event(turn_result("Green.", "r3", []))
      assert {{:finished, %{text: "Green."}}, []} = Turn.ends(@row, fold, first, rows)
    end
  end

  describe "the turns of an agent on another host" do
    setup do
      {:ok, db} = Hosts.open(Path.join(TestHost.test_dir(), "hosts.db"))
      Hosts.fence(db, "mac", "a", 1)
      %{db: db}
    end

    # The node tells a turn, as the link's `on_facts:` takes it.
    defp tell(db, messages, more) do
      n = System.unique_integer([:positive, :monotonic])

      body = %{
        "id" => hd(messages),
        "turn" => n,
        "messages" => messages,
        "is_error" => false,
        "offset" => n
      }

      fact = %{n: n, agent: "a", kind: "turn", fence: 1, body: Map.merge(body, more), order: nil}
      {:ok, _, _} = Hosts.apply_fact(db, "ws", "mac", fact)
    end

    # What `Delegates` does with a fold, with the brief's own result to begin with.
    defp ends(db, rows) do
      fold = %{messages: db |> Hosts.turns("mac", "a", 0, 100) |> Hosts.messages()}
      Turn.ends(@row, fold, fold.messages["b1"].result, rows)
    end

    defp ended(uuid), do: %{status: "delivered", marks: [uuid], later: true}

    test "end as here: the report is the reply of the last turn that took an end", %{db: db} do
      tell(db, ["b1"], %{"report" => "It runs."})
      [one, two] = rows = [ended("e1"), ended("e2")]
      assert {{:finished, %{text: "It runs."}}, ^rows} = ends(db, rows)
      tell(db, ["e1"], %{"report" => "Red."})
      assert {{:finished, %{text: "Red."}}, [^two]} = ends(db, rows)
      # An empty reply leaves the one before.
      tell(db, ["e2"], %{"report" => nil})
      assert {{:finished, %{text: "Red."}}, []} = ends(db, rows)
      assert {{:finished, %{text: "Red."}}, []} = ends(db, [one])
    end

    test "say another message's reply as `outside`, however it came in", %{db: db} do
      tell(db, ["b1"], %{"report" => "It runs."})
      # The end went into the turn of a message of someone else.
      tell(db, ["e1", "m1"], %{"report" => "Hello."})
      assert {{:finished, %{text: "It runs.", outside: "Hello."}}, []} = ends(db, [ended("e1")])
      # That message's turn closed the chain of this one.
      tell(db, ["e2"], %{"report" => "Green.", "outside" => "Hi."})
      assert {{:finished, %{text: "Green.", outside: "Hi."}}, []} = ends(db, [ended("e2")])
    end

    test "are no report while a command is open, or when they stopped", %{db: db} do
      tell(db, ["b1"], %{"report" => "It runs."})
      tell(db, ["e1"], %{"report" => nil, "open" => ["the tests"]})

      assert {{:open, %{work: work, reply: %{text: "It runs."}}}, []} = ends(db, [ended("e1")])
      assert Map.values(work) == ["the tests"]

      for {why, n} <- [{"limit", 2}, {"logged_out", 3}] do
        tell(db, ["e#{n}"], %{"report" => "You've hit your limit", "stopped" => why})
        rows = [ended("e#{n}")]
        assert {{:finished, %{text: "It runs."}}, ^rows} = ends(db, rows)
      end

      # A turn of the fence before is another run's.
      Hosts.fence(db, "mac", "a", 2)
      tell(db, ["e4"], %{"report" => "Late."})
      rows = [ended("e4")]
      assert {{:finished, %{text: "It runs."}}, ^rows} = ends(db, rows)
    end
  end

  # F-975: a result is an end's only under that end's own uuid, so an earlier turn's is never it.
  test "an earlier turn's result does not take an end, whatever its row says" do
    fold = begun(Fold.new(), "b1") |> Fold.event(turn_result("It runs.", "r1", ["b1"]))
    first = fold.messages["b1"].result
    fold = begun(fold, "p1") |> Fold.event(turn_result("As I said.", "r2", ["p1"]))
    fold = Fold.mark(fold, {:message, "e1", "run-1 ended"}, "", 0)

    for status <- ~w(queued sending delivered) do
      rows = [%{status: status, marks: ["e1"], later: true}]
      assert {{:finished, ^first}, ^rows} = Turn.ends(@row, fold, first, rows)
    end
  end

  defp begun(fold, uuid) do
    line = %{"type" => "user", "isReplay" => true, "uuid" => uuid}
    fold |> Fold.mark({:message, uuid, "hi"}, "", 0) |> Fold.take(JSON.encode!(line) <> "\n")
  end

  defp turn_result(text, uuid, uuids),
    do: %{"type" => "result", "result" => text, "uuid" => uuid, "user_message_uuids" => uuids}

  test "a brief's turn waits for its result; the brief itself is Mailbox's to write" do
    assert :waiting = Turn.next(@row, fold(%{}))
    assert :waiting = Turn.next(@row, fold(%{"b1" => %{state: :writing}}))
    assert :waiting = Turn.next(@row, fold(%{"b1" => %{state: :delivered}}, false))

    assert {:finished, %{text: "r"}} =
             Turn.next(@row, fold(%{"b1" => %{state: :delivered}}, true, result("r", "b1")))
  end

  test "a resumed process waits for its own message: the earlier turn's result does not count" do
    # KillSeen under the resume's uuid: the brief's replay and the follow again's idle are old.
    fold = fold(%{"b1" => %{state: :delivered}}, true, result("half", "b1"))
    resumed = %{@row | resume_uuid: "r1"}
    assert :waiting = Turn.next(resumed, fold)
    assert Turn.uuid(resumed) == "r1"
    assert :waiting = Turn.next(resumed, put_in(fold.messages["r1"], %{state: :writing}))

    assert {:finished, %{text: "r"}} =
             Turn.next(
               resumed,
               Fold.upgrade(%{
                 fold
                 | messages: %{"r1" => %{state: :delivered}},
                   last_result: result("r", "r1")
               })
             )
  end

  test "a brief found undelivered waits for Mailbox's resend; a gone process with none is exited" do
    assert :waiting = Turn.next(@row, fold(%{"b1" => %{state: :undelivered}}))
    assert :exited = Turn.next(@row, %{fold(%{"b1" => %{state: :undelivered}}) | gone: true})
    # A turn whose message went in but whose result never came, as a kill leaves it.
    assert :exited = Turn.next(@row, %{fold(%{"b1" => %{state: :delivered}}, false) | gone: true})
    # A finish, then an exit: the result came first.
    done = %{fold(%{"b1" => %{state: :delivered}}, true, result(nil, "b1")) | gone: true}
    assert {:finished, %{text: ""}} = Turn.next(@row, done)
  end

  # F-570 and F-857, `Login.tla`'s Read and NoReportLoggedOut: a result whose turn's last
  # assistant line carries `error: "authentication_failed"` is no report, whatever its text; a
  # line Claude Code adds later reads expired. Its near misses carry no such field: the line as
  # a plain error, another error, and a reply that quotes the line.
  test "a result that reads the login lost is no report; a reply that quotes it is one" do
    delivered = %{"b1" => %{state: :delivered}}
    expired = "Login expired · Please run /login"
    auth = "authentication_failed"

    lost = fn text, error ->
      Map.merge(result(text, "b1"), %{is_error: error != nil, error: error})
    end

    assert {:logged_out, :expired} = Turn.next(@row, fold(delivered, true, lost.(expired, auth)))

    assert {:logged_out, :logged_out} =
             Turn.next(
               @row,
               fold(delivered, true, lost.("Not logged in · Please run /login\n", auth))
             )

    assert {:logged_out, :expired} =
             Turn.next(
               @row,
               fold(delivered, true, lost.("Session over · Please run /login", auth))
             )

    for {text, error} <- [
          {expired, nil},
          {expired, "rate_limit"},
          {"The CLI said \"#{expired}\" once; I logged in and finished.", nil},
          {"Here is my report.\n#{expired}", nil}
        ] do
      assert {:finished, %{text: ^text}} =
               Turn.next(@row, fold(delivered, true, lost.(text, error)))
    end
  end

  test "a result that names another message is not this turn's" do
    # A self-started turn's, or a later message's: the brief still waits for its own.
    assert :waiting =
             Turn.next(@row, fold(%{"b1" => %{state: :delivered}}, true, result("x", "m2")))
  end

  # Delegate.tla's StartAgain: a start idempotent per branch.
  test "a second start of a branch: new, the live delegate, again, or refused" do
    row = %{name: "app-unit-a", status: "running", report: "none"}
    agent = %{kind: "delegate", parent: "m", status: "running"}

    assert Turn.again(nil, nil, "m") == :new
    assert Turn.again(%{row | status: "refused"}, agent, "m") == :new
    assert Turn.again(row, %{agent | status: "ended"}, "m") == :new
    assert Turn.again(%{row | status: "finished"}, %{agent | status: "ended"}, "m") == :new
    assert Turn.again(row, nil, "m") == :new

    assert Turn.again(row, agent, "m") == :already
    assert Turn.again(%{row | status: "finished", report: "taken"}, agent, "m") == :already
    assert Turn.again(row, %{agent | status: "stopped"}, "m") == :again

    assert Turn.again(Map.merge(row, %{status: "starting", deadline: 9}), nil, "m") ==
             {:refused, {:starting, "app-unit-a", 9}}

    assert Turn.again(Map.merge(row, %{status: "resuming", deadline: 9}), agent, "m") ==
             {:refused, {:starting, "app-unit-a", 9}}

    assert Turn.again(row, agent, "n") == {:refused, {:other_parent, "app-unit-a"}}

    # A report on its way, a stop under way, or a move: neither live nor gone.
    finished = %{row | status: "finished", report: "taken"}

    assert Turn.again(finished, %{agent | status: "stopped"}, "m") ==
             {:refused,
              {:delegate, %{name: "app-unit-a", status: "finished", session: "stopped"}}}

    assert {:refused, {:delegate, %{session: "stopping"}}} =
             Turn.again(row, %{agent | status: "stopping"}, "m")

    assert {:refused, {:delegate, %{session: "running"}}} =
             Turn.again(row, Map.put(agent, :move, "draining"), "m")
  end

  defp result(text, uuid), do: %{text: text, user_message_uuids: [uuid]}

  # A fold as an earlier build stored it, loaded as `Stream.Table` loads one.
  defp fold(messages, idle \\ true, last \\ nil),
    do: Fold.upgrade(%{gone: false, idle: idle, messages: messages, last_result: last})
end
