defmodule CodingAgentFramework.Sessions.TurnTest do
  use ExUnit.Case, async: true

  alias CodingAgentFramework.Sessions.Turn

  doctest Turn

  @start "Tue Nov 17 09:00:00 2026"
  @main %{status: "running", role: "parent", pid: 7, proc_start: @start}
  @session_file %{pid: 7, proc_start: @start, alive: :live, status: "idle"}

  # F-113's new-2: one read is never the only sign that a turn ended, when it decides a write.
  test "an interactive turn has ended only when its file reads idle and its waiter is held" do
    assert Turn.interactive(@main, [@session_file], true, 0) == :ended
    assert Turn.interactive(@main, [@session_file], false, 0) == :idle
    assert Turn.interactive(@main, [@session_file], :unread, 0) == :idle
    assert Turn.interactive(@main, [%{@session_file | status: "busy"}], true, 0) == :running
    # A background command still runs after the turn ended (Claude Code 2.1.322, F-142): the
    # turn has ended, and a typed line goes in (F-406).
    assert Turn.interactive(@main, [%{@session_file | status: "shell"}], true, 0) == :ended
    assert Turn.interactive(@main, [%{@session_file | status: "shell"}], false, 0) == :background
    assert Turn.interactive(@main, [%{@session_file | status: "waiting"}], true, 0) == :waiting
    assert Turn.interactive(@main, [%{@session_file | alive: :gone}], true, 0) == :gone
    assert Turn.interactive(@main, [%{@session_file | status: "new"}], true, 0) == :unread
    # Another process's file, by its pid or its start time, is not this session's.
    assert Turn.interactive(@main, [%{@session_file | pid: 8}], true, 0) == :unread
    assert Turn.interactive(@main, [%{@session_file | proc_start: "Mon"}], true, 0) == :unread

    assert Turn.interactive(%{@main | status: "stopping"}, [@session_file], true, 0) ==
             :not_running
  end

  test "a headless turn is its fold's: ended once the result is read" do
    row = %{status: "running", role: "delegate"}
    fold = %{idle: true, gone: false, ending: false, requests: %{}}
    assert Turn.headless(row, fold) == :ended
    assert Turn.headless(row, %{fold | idle: false}) == :running
    held = %{"r1" => %{state: :held}}
    assert Turn.headless(row, %{fold | idle: false, requests: held}) == :waiting
    assert Turn.headless(row, %{fold | ending: true}) == :ending
    assert Turn.headless(row, %{fold | gone: true}) == :gone
    assert Turn.headless(row, nil) == :unread
    assert Turn.headless(%{row | status: "stopping"}, fold) == :not_running
  end

  # F-570, `Login.tla`'s Type: a turn that ended on a lost login takes nothing written into
  # it, so `Mailbox` and a go-on never read it as an ended turn. A reply that is no error reads
  # ended as before.
  test "a headless turn that ended on a lost login is not an ended turn" do
    # `Aside.tla`: the panel of the framework's own side question is no dialog (PanelIsNoDialog),
    # and what it may hide is bounded (HiddenEnds, PermissionShown, OlderShown, OtherStartShown).
    test "the framework's own side question reads as what was behind it, for its time only" do
      mark = %{
        "start" => 5,
        "question" => "Say OK.",
        "status" => "idle",
        "at" => 10,
        "until" => 20
      }

      row = Map.merge(@main, %{started_at: 5, aside: JSON.encode!(mark)})
      open = %{"waitingFor" => "dialog open"}
      file = Map.merge(@session_file, %{status: "waiting", status_updated_at: 10, extra: open})
      reads = fn row, file, now -> Turn.interactive(row, [file], false, now) end

      assert reads.(row, file, 10) == :idle
      assert Turn.interactive(row, [file], true, 19) == :ended
      shell = %{row | aside: JSON.encode!(%{mark | "status" => "shell"})}
      assert reads.(shell, file, 19) == :background

      # Left behind, it ends by itself.
      assert reads.(row, file, 20) == :waiting
      # Another start's, none, and one that can't be read.
      assert reads.(%{row | started_at: 6}, file, 10) == :waiting

      for text <- [nil, "{}", "no"],
          do: assert(reads.(%{row | aside: text}, file, 10) == :waiting)

      # A dialog of a turn's, one from before the field, and one whose time is not known.
      permission = %{file | extra: %{"waitingFor" => "permission prompt"}}
      assert reads.(row, permission, 10) == :waiting
      assert reads.(row, %{file | extra: %{}}, 10) == :waiting
      assert reads.(row, %{file | status_updated_at: 9}, 10) == :waiting
      assert reads.(row, %{file | status_updated_at: nil}, 10) == :waiting
      # Any other word of the file stays.
      assert reads.(row, %{file | status: "busy"}, 10) == :running
      assert reads.(row, %{file | alive: :gone}, 10) == :gone
    end

    row = %{status: "running", role: "delegate"}
    text = "Login expired · Please run /login"
    expired = %{is_error: true, error: "authentication_failed", text: text}
    fold = %{idle: true, gone: false, ending: false, requests: %{}, last_result: expired}
    assert Turn.headless(row, fold) == :logged_out
    assert Turn.headless(row, %{fold | last_result: %{expired | error: nil}}) == :ended
    assert Turn.headless(row, %{fold | gone: true}) == :gone
  end

  test "a row limited is never idle nor an ended turn, whatever its evidence says" do
    limit = ~s({"until":1800000000,"step":"idle"})
    main = Map.put(@main, :usage_limit, limit)
    assert Turn.interactive(main, [@session_file], true, 0) == :limited
    assert Turn.interactive(%{main | usage_limit: nil}, [@session_file], true, 0) == :ended
    assert Turn.interactive(%{main | status: "stopped"}, [@session_file], true, 0) == :not_running

    delegate = %{status: "running", role: "delegate", usage_limit: limit}
    assert Turn.headless(delegate, %{idle: true, gone: false, ending: false}) == :limited
    assert Turn.of(delegate, %{fold: %{idle: true}}) == :limited
  end

  test "a headless delegate is not idle while a background command of its own runs" do
    alias CodingAgentFramework.Stream.Fold
    row = %{status: "running", role: "delegate"}
    started = %{"type" => "system", "subtype" => "task_started", "task_id" => "b1"}
    fold = Fold.event(Fold.event(Fold.new(), %{"type" => "result"}), started)
    assert Turn.headless(row, fold) == :running

    ended = %{"type" => "system", "subtype" => "task_notification", "task_id" => "b1"}
    assert Turn.headless(row, Fold.event(fold, Map.put(ended, "status", "completed"))) == :ended
    # The process's exit ends its commands with it.
    assert Turn.headless(row, Fold.exit_seen(fold, fn _ -> false end)) == :gone
    assert Fold.again(Fold.exit_seen(fold, fn _ -> false end)).tasks == %{}
  end

  test "of/2 takes the function for the row's kind" do
    fold = %{idle: true, gone: false, ending: false}
    assert Turn.of(%{status: "running", role: "delegate"}, %{fold: fold}) == :ended
    assert Turn.of(@main, %{files: [@session_file], waiter: true, now: 0}) == :ended
    assert Turn.of(@main, %{files: [@session_file], now: 0}) == :idle
  end
end
