defmodule CodingAgentFramework.Sessions.OrdersTest do
  use ExUnit.Case, async: true

  alias CodingAgentFramework.Sessions.Orders
  alias CodingAgentFramework.Stream.{Fold, Interrupt}

  doctest Orders

  @body %{
    "commit" => "c0ffee",
    "start_id" => 7,
    "account" => "work",
    "project" => "app",
    "branch" => "app/fix",
    "model" => "opus",
    "effort" => nil,
    "parent" => "app-main",
    "meta" => %{"unit" => "7"},
    "resume" => nil,
    "permission_mode" => "auto",
    "viewer" => [200, 50],
    "variables" => %{"CAF_DB_PREFIX" => "caf_0a1b2c3d_af78d83bd_"},
    "first" => %{"uuid" => "u0", "text" => "Fix it."}
  }

  @view %{
    row: nil,
    fold: nil,
    ran: false,
    boot: "boot1",
    now: 0,
    commit: "c0ffee",
    runs_with: nil,
    store: "3"
  }
  @begun %{state: :begun, boot: "boot1", deadline: 100}
  @handed %{@begun | state: :handed}

  defp start(body \\ %{}), do: %{n: 1, kind: "start", fence: 1, body: Map.merge(@body, body)}

  defp message(n, uuid \\ "u1"),
    do: %{n: n, kind: "message", fence: 1, body: %{"uuid" => uuid, "text" => "hi"}}

  defp stop(n, how), do: %{n: n, kind: "end", fence: 1, body: %{"how" => how}}

  defp row(status, reason \\ nil), do: %{status: status, reason: reason, start_order: "3:1:1"}
  defp view(row, fold \\ nil, more \\ %{}), do: Map.merge(%{@view | row: row, fold: fold}, more)

  defp fold(uuid), do: Fold.mark(Fold.new(), {:message, uuid, "hi"}, "", 0)
  defp delivered(uuid), do: put_in(fold(uuid).messages[uuid].state, :delivered)
  defp idle, do: %{Fold.new() | live_seen: true}
  # The process is gone, and neither its log nor the transcript has the message.
  defp lost(uuid), do: Fold.exit_seen(fold(uuid), fn _ -> false end)

  describe "read/1" do
    test "a start says all that the instance decided, and none of the node's own" do
      assert {:ok, {:start, start}} = Orders.read(start())
      assert start.first == %{uuid: "u0", text: "Fix it."}
      assert start.viewer == {200, 50}
      assert start.permission_mode == "auto"
      assert start.variables == %{"CAF_DB_PREFIX" => "caf_0a1b2c3d_af78d83bd_"}
    end

    test "a missing, a wrong and an unknown field are each refused by name" do
      for {change, name} <- [
            {%{"account" => nil}, "account"},
            {%{"permission_mode" => nil}, "permission_mode"},
            {%{"viewer" => [0, 50]}, "viewer"},
            {%{"first" => %{"uuid" => "u0"}}, "first"},
            {%{"cwd" => "/w"}, "cwd"}
          ] do
        assert Orders.read(start(change)) == {:refused, {:bad, name}}
      end

      assert Orders.read(stop(1, "soon")) == {:refused, {:bad, "how"}}
      assert Orders.read(%{message(1) | kind: "answer"}) == {:refused, {:unknown_kind, "answer"}}
    end

    test "only a known launch variable goes, and its value is no path" do
      for given <-
            [%{"PATH" => "x"}, %{"CAF_DB_PREFIX" => "/etc/x"}, %{"CAF_DB_PREFIX" => "a\n"}] ++
              [
                %{"CLAUDE_CODE_DISABLE_ARTIFACT" => "0"},
                %{"CLAUDE_CODE_DISABLE_ARTIFACT" => "1\n"}
              ] do
        assert Orders.read(start(%{"variables" => given})) == {:refused, {:bad, "variables"}}
      end

      both = %{"CAF_DB_PREFIX" => "caf_a_", "CLAUDE_CODE_DISABLE_ARTIFACT" => "1"}
      assert {:ok, {:start, %{variables: ^both}}} = Orders.read(start(%{"variables" => both}))
      assert Orders.variables() == Map.keys(both)
    end
  end

  describe "a start" do
    test "goes while no row names it, again after a restart and a loss of power" do
      other = %{row("stopped") | start_order: "2:1:1"}

      for {act, row} <- [
            {nil, nil},
            {@begun, nil},
            {@begun, other},
            {%{@begun | boot: "b0"}, nil}
          ] do
        assert {:act, 1, {:start, %{order: "3:1:1"}}} =
                 Orders.next([start()], acts(act), view(row))
      end
    end

    test "for another build is refused before it begins" do
      assert Orders.next([start(%{"commit" => "dead"})], %{}, @view) ==
               {:settle, 1, :refused, {:commit, "c0ffee"}}
    end

    test "goes on when it names what the node runs with, or the node's commit" do
      view = %{@view | runs_with: "3-aa"}

      # The second is of an instance that compares the commits, one of an older release for example.
      for word <- ["3-aa", "c0ffee"],
          do:
            assert({:act, 1, {:start, _}} = Orders.next([start(%{"commit" => word})], %{}, view))

      for word <- ["3-bb", "dead"] do
        assert Orders.next([start(%{"commit" => word})], %{}, view) ==
                 {:settle, 1, :refused, {:commit, "c0ffee"}}
      end

      # The node went back to a release that has no such word.
      assert Orders.next([start(%{"commit" => "3-aa"})], %{}, @view) ==
               {:settle, 1, :refused, {:commit, "c0ffee"}}
    end

    test "waits until the log of the run before it is read to the end" do
      ended = %{row("stopped") | start_order: "2:1:1"}
      assert judged(start(), nil, view(ended, fold("u9"))) == :wait
      over = Fold.pass_over(lost("u9"), "u9")
      assert {:act, {:start, _}} = judged(start(), nil, view(ended, over))
    end

    test "is judged by its own row" do
      late = %{now: 100}

      for {view, expected} <- [
            {view(nil, nil, late), {:unknown, :deadline}},
            {view(row("starting")), :wait},
            {view(row("running")), :wait},
            {view(row("running"), fold("u0")), :wait},
            {view(row("running"), fold("u0"), late), {:unknown, :no_replay}},
            {view(row("running"), delivered("u0")), {:done, nil}},
            {view(row("stopped"), delivered("u0")), :wait},
            {view(row("stopped"), %{delivered("u0") | gone: true}), {:done, nil}},
            {view(row("stopped", "exit 1"), lost("u0")), {:unknown, "exit 1"}},
            {view(row("unknown", "deadline")), {:unknown, "deadline"}},
            {view(row("refused", "no login")), {:refused, "no login"}},
            {view(row("refused", "exit 1"), nil, %{ran: true}), {:refused, {:ran, "exit 1"}}},
            {view(row("refused"), nil, %{boot: "boot2"}), {:unknown, :power_lost}}
          ] do
        assert {view, judged(start(), @begun, view)} == {view, expected}
      end
    end

    test "that was refused with its first line marked asks the spool who has it" do
      view = view(row("refused", "exit 1"), lost("u0"), %{ran: true})
      assert judged(start(), @begun, view) == {:act, {:take_back, "u0"}}
      assert judged(start(), @handed, view) == {:unknown, "exit 1"}

      assert Orders.answered({:take_back, "u0"}, {:ok, :back}, @begun, view) ==
               {:refused, {:ran, "exit 1"}}
    end
  end

  describe "a message" do
    test "goes in when the turn ended, and waits while it runs" do
      assert judged(message(1), nil, view(row("running"), idle())) ==
               {:act, {:message, "u1", "hi"}}

      assert judged(message(1), nil, view(row("running"), delivered("u0"))) == :wait
      assert judged(message(1), nil, view(row("running"))) == :wait
    end

    test "is for the run of its own fence" do
      view = view(%{row("running") | start_order: "3:1:2"}, idle())
      assert judged(message(1), nil, view) == {:refused, :no_process}
    end

    test "is judged by its evidence once the process is gone" do
      dark = %{boot: "boot2"}

      for {act, view, expected} <- [
            {nil, view(row("stopped"), %{idle() | gone: true}), {:refused, :no_process}},
            {@begun, view(row("stopped"), %{idle() | gone: true}), {:refused, :no_process}},
            {@begun, view(row("stopped")), {:refused, :no_process}},
            # F-978: the stored fold can't be read, so it does not say that the message is not in.
            {nil, view(row("stopped"), nil, %{unreadable: true}), {:refused, :no_process}},
            {@begun, view(row("stopped"), nil, %{unreadable: true}), {:unknown, :row_unreadable}},
            {@handed, view(row("running"), nil, %{unreadable: true}),
             {:unknown, :row_unreadable}},
            {@begun, view(row("stopped"), %{delivered("u1") | gone: true}), {:done, nil}},
            {@handed, view(row("stopped"), fold("u1")), :wait},
            {@handed, view(row("stopped"), lost("u1")), {:unknown, :no_replay}},
            {@begun, view(row("stopped"), lost("u1")), {:act, {:take_back, "u1"}}},
            {@begun, view(row("stopped"), lost("u1"), dark), {:unknown, :power_lost}},
            {@begun, view(row("stopped"), %{delivered("u1") | gone: true}, dark), {:done, nil}}
          ] do
        assert {act, view, judged(message(1), act, view)} == {act, view, expected}
      end
    end

    test "goes again after a resume under its own uuid" do
      view = view(row("running"), Fold.again(lost("u1")))
      assert judged(message(1, "u1"), nil, view) == {:act, {:message, "u1", "hi"}}
      passed = %{view | fold: Fold.pass_over(view.fold, "u1")}
      assert judged(message(1, "u1"), nil, passed) == {:act, {:message, "u1", "hi"}}
      # Begun again and never marked again: the old mark says nothing of this order.
      over = view(row("stopped"), Fold.pass_over(lost("u1"), "u1"))
      assert judged(message(1, "u1"), @begun, over) == {:refused, :no_process}
    end

    # PassedOver.tla, `Owed`.
    test "that is lost is passed over once its order has its outcome, before all else" do
      view = view(row("stopped"), lost("u1"))
      orders = [message(1), %{start() | n: 2}]
      assert {:settle, 1, :unknown, _} = Orders.next(orders, %{1 => @handed}, view)
      settled = %{1 => %{@handed | state: :settled}}
      assert Orders.next(orders, settled, view) == {:word, "u1"}
      # The instance applied the outcome, so the order is gone.
      assert Orders.next([%{start() | n: 2}], %{}, view) == {:word, "u1"}
      assert Orders.next([], %{}, view) == {:word, "u1"}

      passed = %{view | fold: Fold.pass_over(view.fold, "u1")}
      assert {:act, 2, {:start, _}} = Orders.next(orders, settled, passed)
      lives = view(row("running"), Fold.again(passed.fold))
      assert Orders.next([message(3, "u2")], %{}, lives) == {:act, 3, {:message, "u2", "hi"}}
    end

    test "once handed lets the next order look, which waits for its turn" do
      orders = [message(1), message(2, "u2")]
      acts = %{1 => @handed}
      assert Orders.next(orders, acts, view(row("running"), fold("u1"))) == :wait
      done = %{delivered("u1") | idle: true}
      assert Orders.next(orders, acts, view(row("running"), done)) == {:settle, 1, :done, nil}

      assert Orders.next(orders, %{1 => %{@begun | state: :settled}}, view(row("running"), done)) ==
               {:act, 2, {:message, "u2", "hi"}}
    end
  end

  # HostNow.tla. The end of the hook is a word of the view, and the deadline is 100.
  describe "a now order" do
    defp now(n, uuid \\ "u1", text \\ "hi"),
      do: %{message(n, uuid) | kind: "now", body: %{"uuid" => uuid, "text" => text}}

    defp hooked(uuid) do
      {:ok, fold} = Fold.hook(delivered("u0"), [uuid], 0)
      view(row("running"), fold)
    end

    defp running(uuid \\ "u0"),
      do: {Map.put(row("running"), :session_id, "s1"), delivered(uuid)}

    defp took(orders, acts \\ %{}, rows \\ running(), ask \\ %{}) do
      ask = Map.merge(%{session: "s1", room: 100}, ask)
      for order <- Orders.hookable(orders, acts, rows, ask), do: order.n
    end

    test "goes in as any message does once no turn runs" do
      view = view(row("running"), idle())
      assert Orders.next([now(2)], %{}, view) == {:act, 2, {:message, "u1", "hi"}}
      done = view(row("running"), delivered("u1"))
      assert Orders.next([now(2)], %{2 => @handed}, done) == {:settle, 2, :done, nil}
    end

    test "that a hook has waits for its end, and no fold and no turn's end settles it" do
      hooked = %{2 => %{@begun | state: :hooked}}
      view = hooked("u1")
      next = &Orders.next([now(2)], hooked, Map.merge(view, &1))
      ended = Fold.event(view.fold, %{"type" => "result", "user_message_uuids" => ["u0"]})
      assert next.(%{}) == :wait
      assert next.(%{fold: ended}) == :wait
      # It is neither lost nor over with its process.
      assert next.(%{row: row("stopped"), fold: Fold.exit_seen(ended, fn _ -> false end)}) ==
               :wait

      assert next.(%{words: %{2 => :delivered}}) == {:settle, 2, :done, :tool_call}
      assert next.(%{words: %{2 => :back}}) == {:act, 2, {:unhook, "u1", :back, 100}}
      assert next.(%{words: %{2 => :unknown}}) == {:act, 2, {:unhook, "u1", :unknown, 100}}
      assert next.(%{now: 100}) == {:act, 2, {:unhook, "u1", :unknown, 100}}
      # A word that came before the deadline was read is the better one.
      assert next.(%{now: 100, words: %{2 => :delivered}}) == {:settle, 2, :done, :tool_call}
    end

    test "is out of the fold before it is open again or unknown" do
      act = %{@begun | state: :hooked}
      answered = &Orders.answered({:unhook, "u1", &1, 100}, &2, &3, hooked("u1"))
      assert answered.(:back, {:ok, :out}, act) == :open
      assert answered.(:unknown, {:ok, :out}, act) == {:unknown, :tool_call}
      assert answered.(:back, {:unknown, :store_busy}, act) == :wait
      # A hook took it again since.
      assert answered.(:back, {:ok, :out}, %{act | deadline: 200}) == :look
    end

    test "that a hook has lets an end now pass, and holds up one after the messages" do
      acts = %{2 => %{@begun | state: :hooked}}
      ends = view(row("running"), idle())
      assert Orders.next([now(2), stop(3, "now")], acts, ends) == {:act, 3, {:end, :now}}
      assert Orders.next([now(2), stop(3, "after_messages")], acts, ends) == :wait
    end

    test "is taken by a hook, oldest first and as many as fit, past the messages that wait" do
      assert took([message(2, "u2"), now(3, "u3"), now(4, "u4")]) == [3, 4]
      long = String.duplicate("é", 99)
      assert took([now(3, "u3", long), now(4, "u4")]) == [3]
      assert took([now(3, "u3", long <> "éé"), now(4, "u4")]) == []
    end

    test "is taken by no hook that is not its run's, or beside a start, an end or another hook" do
      assert took([now(2)]) == [2]
      assert took([%{now(2) | fence: 2}]) == []
      assert took([now(2)], %{}, running(), %{session: "s2"}) == []
      assert took([now(2)], %{}, {nil, nil}) == []
      assert took([start(), now(2)]) == []
      assert took([start(), now(2)], %{1 => %{@begun | state: :settled}}) == [2]
      for how <- ["now", "after_messages"], do: assert(took([now(2), stop(3, how)]) == [])
      assert took([now(2), now(3, "u3")], %{2 => %{@begun | state: :hooked}}) == []
      # One whose line is being written, and one that the fold has of an earlier order.
      assert took([now(2), now(3, "u3")], %{2 => @begun}) == []
      assert took([now(2)], %{}, running("u1")) == []
    end
  end

  describe "an end" do
    test "now passes the messages before it, and takes back a line that no claim has" do
      orders = [message(1), message(2, "u2"), stop(3, "now")]
      view = view(row("running"), fold("u1"))
      settled = %{@begun | state: :settled}

      assert Orders.next(orders, %{1 => @begun}, view) == {:act, 1, {:take_back, "u1"}}
      assert Orders.answered({:take_back, "u1"}, {:ok, :back}, @begun, view) == {:refused, :ended}
      assert Orders.answered({:take_back, "u1"}, {:refused, :claimed}, @begun, view) == :handed
      assert Orders.next(orders, %{1 => @handed}, view) == {:settle, 2, :refused, :ended}

      assert Orders.next(orders, %{1 => @handed, 2 => settled}, view) == {:act, 3, {:end, :now}}
    end

    test "after the messages waits for each one's outcome and for the turn" do
      orders = [message(1), stop(2, "after_messages")]
      # Even a turn that reads ended does not let it pass a message with no outcome.
      view = view(row("running"), %{fold("u1") | idle: true})
      assert Orders.next(orders, %{1 => @handed}, view) == :wait

      settled = %{1 => %{@begun | state: :settled}}
      assert Orders.next(orders, settled, view(row("running"), delivered("u1"))) == :wait

      done = %{delivered("u1") | idle: true}

      assert Orders.next(orders, settled, view(row("running"), done)) ==
               {:act, 2, {:end, :after_messages}}
    end

    test "is judged by the row" do
      for {row, expected} <- [
            {nil, {:refused, :no_session}},
            {row("stopped"), {:done, nil}},
            {row("refused", "exit 1"), {:done, nil}},
            {row("stopping"), :wait},
            {row("stopping", "left"), :wait},
            {row("stopping", "no exit"), {:unknown, "no exit"}},
            {row("orphan", "no socket"), {:unknown, "no socket"}},
            {row("unknown", "deadline"), {:unknown, "deadline"}}
          ] do
        assert {row, judged(stop(1, "now"), @begun, view(row))} == {row, expected}
      end
    end
  end

  test "an answer that settles nothing waits for a cue, and is not asked again at once" do
    start = {:start, %{order: "3:1:1"}}
    message = {:message, "u1", "hi"}

    for {job, answer, view, expected} <- [
          {start, {:ok, %{pid: 1}}, @view, :look},
          {start, {:refused, {:order_made, "3:1:1"}}, view(row("running")), :look},
          {start, {:refused, :no_login}, view(row("refused")), :look},
          {start, {:refused, {:exists, "running"}}, @view, {:refused, {:exists, "running"}}},
          {start, {:unknown, :store_busy}, @view, :wait},
          {message, {:refused, :turn_running}, @view, :wait},
          {message, {:refused, :too_long}, @view, {:refused, :too_long}},
          {message, {:unknown, :deadline}, @view, :wait},
          {{:end, false}, {:unknown, {:left, %{}}}, @view, :wait},
          {{:take_back, "u1"}, {:unknown, :deadline}, @view, :wait},
          {{:take_back, "u1"}, {:ok, :back}, %{@view | boot: "boot2"}, {:unknown, :power_lost}},
          {{:end, :now}, {:ok, :stopped}, @view, {:done, nil}},
          {{:end, :now}, {:unknown, :store_busy}, @view, :wait},
          {{:end, :now}, {:unknown, {:no_exit, []}}, @view, {:unknown, {:no_exit, []}}},
          {{:end, :now}, {:refused, {:not_delegate, "parent"}}, @view,
           {:refused, {:not_delegate, "parent"}}},
          {{:end, :after_messages}, {:refused, {:not_idle, :running}}, @view, :wait}
        ] do
      assert {job, answer, Orders.answered(job, answer, @begun, view)} == {job, answer, expected}
    end
  end

  test "an end with a `how` that this build does not know is refused, and ends nothing" do
    for body <- [%{"how" => "own_two"}, %{"how" => "own"}, %{"how" => "own", "connection" => 7}] do
      order = %{n: 1, kind: "end", fence: 1, body: body}
      assert {:refused, {:bad, _}} = Orders.read(order)

      assert {:settle, 1, :refused, {:bad, _}} =
               Orders.next([order], %{}, %{row: nil, store: "s", fold: nil})
    end
  end

  test "an own end is stale for an agent that is not at rest, where another end waits" do
    own = %{n: 1, kind: "end", fence: 1, body: %{"how" => "own", "connection" => "c7"}}

    for fold <- [nil, %{idle: false, gone: false, messages: %{}}] do
      view = %{row: %{status: "running"}, store: "s", fold: fold}
      assert Orders.next([own], %{}, view) == {:settle, 1, :refused, :stale}
      assert Orders.next([stop(1, "after_messages")], %{}, view) == :wait
    end

    view = %{
      row: %{status: "running"},
      store: "s",
      fold: %{idle: true, gone: false, messages: %{}}
    }

    assert Orders.next([own], %{}, view) == {:act, 1, {:end, {:own, "c7"}}}
  end

  describe "an interrupt (HostInterrupt)" do
    @body_i %{"turn" => "u0", "connection" => "one"}
    @id "interrupt-3:1:1"

    defp interrupt, do: %{n: 1, kind: "interrupt", fence: 1, body: @body_i}

    # The turn of u0 runs, and the fold has the interrupt.
    defp asked do
      fold =
        Fold.event(fold("u0"), %{"type" => "system", "subtype" => "init", "session_id" => "s"})

      replay = %{"type" => "user", "isReplay" => true, "uuid" => "u0"}
      {:ok, fold} = Interrupt.ask(Fold.event(fold, replay), @id, "u0")
      fold
    end

    test "passes the messages before it, and lets them go on once it is written" do
      orders = [%{message(1, "u5") | n: 1}, %{interrupt() | n: 2}]
      view = view(row("running"), delivered("u0"))

      assert Orders.next(orders, %{}, view) ==
               {:act, 2, {:interrupt, "interrupt-3:2:1", "u0", "one"}}

      # While it waits, the message waits for the turn's end only.
      orders = [interrupt(), message(2, "u5")]
      ended = %{asked() | idle: true}
      view = view(row("running"), ended)
      assert Orders.next(orders, acts(@begun), view) == {:act, 2, {:message, "u5", "hi"}}
    end

    test "is not made after its deadline, nor before an end that is there" do
      running = view(row("running"), delivered("u0"))
      assert {:act, {:interrupt, @id, "u0", "one"}} = judged(interrupt(), @begun, running)
      late = view(row("running"), delivered("u0"), %{now: 100})
      assert judged(interrupt(), @begun, late) == {:refused, :late}

      assert Orders.next([interrupt(), stop(2, "now")], %{}, running) ==
               {:settle, 1, :refused, :ended}

      # One that was begun may be under way in `Stream`, so only its word counts.
      assert {:act, 1, _} = Orders.next([interrupt(), stop(2, "now")], acts(@begun), running)
    end

    test "of an earlier run is refused when it was not begun, and unknown when it was" do
      again = view(%{row("running") | start_order: "3:9:2"}, delivered("u0"))
      assert Orders.next([interrupt()], %{}, again) == {:settle, 1, :refused, :no_process}
      assert judged(interrupt(), @begun, again) == {:unknown, :exited}
      # The same session has its fold still, and what that says counts.
      known = view(again.row, Interrupt.back(asked(), @id))
      assert judged(interrupt(), @begun, known) == {:refused, :not_written}
    end

    test "LateLine: late is said only while the fold has none" do
      late = view(row("running"), asked(), %{now: 100})
      assert judged(interrupt(), @begun, late) == :wait
      back = view(row("running"), Interrupt.back(asked(), @id))
      assert judged(interrupt(), @begun, back) == {:refused, :not_written}
      unreadable = view(row("running"), nil, %{unreadable: true})
      assert judged(interrupt(), @begun, unreadable) == {:unknown, :row_unreadable}
    end
  end

  defp acts(nil), do: %{}
  defp acts(act), do: %{1 => act}

  # What `next/3` says of one order alone, without its number.
  defp judged(order, act, view) do
    case Orders.next([%{order | n: 1}], acts(act), view) do
      {:settle, 1, outcome, reason} -> {outcome, reason}
      {:act, 1, job} -> {:act, job}
      :wait -> :wait
    end
  end
end
