defmodule CodingAgentFramework.Sessions.OrdersTest do
  use ExUnit.Case, async: true

  alias CodingAgentFramework.Sessions.Orders
  alias CodingAgentFramework.Stream.Fold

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

  @view %{row: nil, fold: nil, ran: false, boot: "boot1", now: 0, commit: "c0ffee", store: "3"}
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
      for given <- [%{"PATH" => "x"}, %{"CAF_DB_PREFIX" => "/etc/x"}, %{"CAF_DB_PREFIX" => "a\n"}] do
        assert Orders.read(start(%{"variables" => given})) == {:refused, {:bad, "variables"}}
      end

      assert Orders.variables() == ["CAF_DB_PREFIX"]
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
