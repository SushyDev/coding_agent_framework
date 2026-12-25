defmodule CodingAgentFramework.LoginsTest do
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Accounts, Logins}
  alias CodingAgentFramework.Logins.{Hosts, Status, Table}

  doctest Hosts
  doctest Status
  doctest Table

  @logged_in ~s({"loggedIn": true, "authMethod": "claude.ai", "loginExpiresAt": null})
  @logged_out ~s({"loggedIn": false, "authMethod": "none", "loginExpiresAt": null})

  # A stand-in of the app's run: it answers what the test put for each account, and counts runs.
  defp start(answers, opts \\ []) do
    {:ok, accounts} = Accounts.new(Path.join(test_dir(), "home"), ~w(work home))
    {:ok, said} = Agent.start_link(fn -> answers end)
    me = self()

    run = fn name ->
      send(me, {:ran, name})
      Agent.get(said, & &1[name])
    end

    {:ok, clock} = Agent.start_link(fn -> 1_000_000 end)
    db = Path.join(test_dir(), "logins.db")

    {:ok, logins} =
      Logins.start_link(
        [
          accounts: accounts,
          host: "h",
          db: db,
          run: run,
          notify: &send(me, &1),
          clock: fn -> Agent.get(clock, & &1) end
        ] ++ opts
      )

    %{logins: logins, said: said, clock: clock, accounts: accounts, db: db}
  end

  test "a check runs once, is kept for max_age, and runs again after it" do
    %{logins: logins, clock: clock} = start(%{"work" => {:ok, %{status: 0, output: @logged_in}}})
    assert Logins.check(logins, "work") == :ok
    assert_receive {:ran, "work"}
    assert_receive %{topic: "logins:h", ids: [_]}
    assert Logins.check(logins, "work") == :ok
    refute_received {:ran, _}
    Agent.update(clock, &(&1 + 10 * 60 * 1000))
    assert Logins.check(logins, "work") == :ok
    assert_receive {:ran, "work"}
    # The state did not change: no cue.
    refute_received %{topic: "logins:h"}
  end

  test "a refused login is kept as a row Prompts reads until a check finds it logged in" do
    %{logins: logins, said: said, db: db} =
      start(%{"home" => {:ok, %{status: 1, output: @logged_out}}})

    {:ok, conn} = Table.open(db)
    assert Logins.check(logins, "home") == {:refused, {:login, :logged_out}}
    assert [%{account: "home", state: "logged_out", refused_at: at}] = Table.refused(conn)
    assert is_integer(at)
    # Kept: no run until a recheck, the prompt's answer.
    assert Logins.check(logins, "home") == {:refused, {:login, :logged_out}}
    assert_receive {:ran, "home"}
    refute_received {:ran, _}
    Agent.update(said, &Map.put(&1, "home", {:ok, %{status: 0, output: @logged_in}}))
    assert Logins.recheck(logins, "home") == :ok
    assert Table.refused(conn) == []
  end

  # F-563, `Login.tla`'s Read and Recheck: `claude auth status` may still read logged in once the
  # server refused the login, so the screen's mark is kept until a check asked again.
  test "a login a screen found lost is marked once and kept until a recheck" do
    %{logins: logins, said: said, db: db} =
      start(%{"work" => {:ok, %{status: 0, output: @logged_in}}})

    {:ok, conn} = Table.open(db)
    assert Logins.check(logins, "work") == :ok
    assert_receive {:ran, "work"}
    assert_receive %{topic: "logins:h"}

    assert Logins.marked(logins, "work") == {:ok, false}
    assert Logins.lost(logins, "work", :expired) == :ok
    assert Logins.marked(logins, "work") == {:ok, true}
    assert_receive %{topic: "logins:h", ids: [_]}

    assert [%{account: "work", state: "lost", problem: "expired", refused_at: at}] =
             Table.refused(conn)

    # Marked again, by another look or another session: the same row, the same refusal.
    assert Logins.lost(logins, "work", :logged_out) == :ok
    refute_received %{topic: "logins:h"}
    assert [%{state: "lost", problem: "expired", refused_at: ^at}] = Table.refused(conn)

    # A check keeps the mark, though `claude auth status` would read logged in.
    assert Logins.check(logins, "work") == {:refused, {:login, :lost}}
    refute_received {:ran, _}
    assert Logins.lost(logins, "nope", :expired) == {:refused, {:unknown_account, "nope"}}

    Agent.update(said, &Map.put(&1, "work", {:ok, %{status: 1, output: @logged_out}}))
    assert Logins.recheck(logins, "work") == {:refused, {:login, :logged_out}}
    # F-582: only a login clears what keeps a logged-out screen shut.
    assert Logins.marked(logins, "work") == {:ok, true}
    assert [%{state: "logged_out", refused_at: ^at}] = Table.refused(conn)

    Agent.update(said, &Map.put(&1, "work", {:ok, %{status: 0, output: @logged_in}}))
    assert Logins.recheck(logins, "work") == :ok
    assert Logins.marked(logins, "work") == {:ok, false}
    assert Logins.marked(logins, "nope") == {:refused, {:unknown_account, "nope"}}
    assert Table.refused(conn) == []
  end

  test "a check that cannot tell is never kept, and says why" do
    %{logins: logins} =
      start(%{
        "work" => {:unknown, {:timeout, 15_000}},
        "home" => {:ok, %{status: 0, output: "not json"}}
      })

    assert {:unknown, {:login_check, _}} = Logins.check(logins, "work")
    assert {:unknown, {:login_check, _}} = Logins.check(logins, "work")
    assert_receive {:ran, "work"}
    assert_receive {:ran, "work"}
    assert {:unknown, {:login_check, problem}} = Logins.check(logins, "home")
    assert problem =~ "not_json"
    assert Logins.check(logins, "nope") == {:refused, {:unknown_account, "nope"}}
  end

  test "usable is prepared and logged in, in that order" do
    %{logins: logins, accounts: accounts} =
      start(%{"work" => {:ok, %{status: 0, output: @logged_in}}})

    assert Logins.usable(logins, accounts, "work") == {:refused, {:not_prepared, "work"}}
    refute_received {:ran, _}
    {:ok, account} = Accounts.prepare(accounts, "work", %{})
    assert Logins.usable(logins, accounts, "work") == {:ok, account}
  end

  # F-857, `Login.tla`'s Take, NoStaleMark and PromptOnce: an event's failure marks with its own
  # time, so one written at or before the last login, a tie too, marks nothing; many sessions
  # failing keep one prompt; and a session lost again after a login marks again.
  test "an event's failure marks once, and one at or before the last login is stale" do
    %{logins: logins, clock: clock, db: db} =
      start(%{"work" => {:ok, %{status: 0, output: @logged_in}}})

    {:ok, conn} = Table.open(db)
    fail = fn sid, id, at -> %{session: sid, id: id, at: at, reason: :expired} end

    assert Logins.failed(logins, "work", fail.("s1", 10, 900_000)) == {:ok, :marked}
    assert_receive %{topic: "logins:h", ids: [_]}
    assert Logins.failed(logins, "work", fail.("s2", 11, 900_001)) == {:ok, :marked}
    refute_received %{topic: "logins:h"}
    assert [%{state: "lost", refused_at: 1_000_000, failed: failed}] = Table.refused(conn)

    assert JSON.decode!(failed) == %{
             "s1" => %{"id" => 10, "at" => 900_000},
             "s2" => %{"id" => 11, "at" => 900_001}
           }

    Agent.update(clock, fn _ -> 2_000_000 end)
    assert Logins.recheck(logins, "work") == :ok
    assert %{state: "logged_in", login_at: 2_000_000, failed: nil} = Table.rows(conn)["work"]

    for at <- [1_999_999, 2_000_000] do
      assert Logins.failed(logins, "work", fail.("s1", 12, at)) == {:ok, :stale}
    end

    assert Logins.marked(logins, "work") == {:ok, false}
    assert Logins.failed(logins, "work", fail.("s1", 13, 2_000_001)) == {:ok, :marked}
    assert Logins.marked(logins, "work") == {:ok, true}

    assert Logins.failed(logins, "nope", fail.("s1", 14, 1)) ==
             {:refused, {:unknown_account, "nope"}}
  end

  # F-857, `Login.tla`'s StopClears and NoBadClear: a Stop clears a mark only for a session that
  # failed under it, after that failure: by row id against an event, by time against a look.
  test "a Stop clears only a mark its own session failed under, and only after the failure" do
    %{logins: logins, clock: clock, db: db} = start(%{})
    {:ok, conn} = Table.open(db)

    failure = %{session: "s1", id: 20, at: 1_000, reason: :expired}
    assert Logins.failed(logins, "work", failure) == {:ok, :marked}
    assert_receive %{topic: "logins:h"}

    for stop <- [%{session: "s2", id: 21, at: 1_005}, %{session: "s1", id: 19, at: 1_005}] do
      assert Logins.stopped(logins, "work", stop) == {:ok, :kept}
    end

    assert Logins.marked(logins, "work") == {:ok, true}
    assert Logins.stopped(logins, "work", %{session: "s1", id: 21, at: 1_005}) == {:ok, :cleared}
    assert_receive %{topic: "logins:h"}
    assert Logins.marked(logins, "work") == {:ok, false}
    assert %{state: "logged_in", login_at: 1_005, failed: nil} = Table.rows(conn)["work"]
    assert Logins.check(logins, "work") == :ok
    refute_received {:ran, _}

    # A look's failure has no row: the Stop must come after its time.
    Agent.update(clock, fn _ -> 2_000_000 end)
    assert Logins.lost(logins, "work", :expired, session: "s3") == :ok
    assert Logins.stopped(logins, "work", %{session: "s3", id: 99, at: 2_000_000}) == {:ok, :kept}

    assert Logins.stopped(logins, "work", %{session: "s3", id: 99, at: 2_000_001}) ==
             {:ok, :cleared}

    assert Logins.stopped(logins, "work", %{session: "s3", id: 100, at: 2_000_002}) ==
             {:ok, :kept}
  end

  # F-857, `Login.tla`'s PaneRead and PaneClears: a person's `/login` in a pane that failed
  # under the mark checks the login now; any other pane's line runs no check.
  test "a pane login rechecks only for a session that failed under the mark" do
    %{logins: logins, said: said} = start(%{"work" => {:ok, %{status: 1, output: @logged_out}}})

    assert Logins.lost(logins, "work", :expired, session: "s1") == :ok
    assert Logins.pane_login(logins, "work", "s2") == {:refused, :not_failed}
    refute_received {:ran, _}
    assert Logins.pane_login(logins, "work", "s1") == {:refused, {:login, :logged_out}}
    assert_receive {:ran, "work"}
    assert Logins.marked(logins, "work") == {:ok, true}

    # The login a person typed is on disk now: the second line's check reads it.
    Agent.update(said, &Map.put(&1, "work", {:ok, %{status: 0, output: @logged_in}}))
    assert Logins.pane_login(logins, "work", "s1") == :ok
    assert Logins.marked(logins, "work") == {:ok, false}
    assert Logins.pane_login(logins, "work", "s1") == {:refused, :not_failed}
    assert Logins.pane_login(logins, "nope", "s1") == {:refused, {:unknown_account, "nope"}}
  end

  # F-857's recordings: after a pane login, Claude Code sent the failed turn again on the new
  # login, which was refused too, drawn as "OAuth token revoked" under "Login successful". The
  # login's time is its check's start: that turn's failure written by then is stale, one written
  # after marks again, and a look that reads the line marks too.
  test "the turn sent again after a pane login marks again only after the login's time" do
    %{logins: logins, clock: clock, db: db} =
      start(%{"work" => {:ok, %{status: 0, output: @logged_in}}})

    {:ok, conn} = Table.open(db)
    again = fn id, at -> %{session: "s1", id: id, at: at, reason: :expired} end
    assert Logins.lost(logins, "work", :expired, session: "s1") == :ok
    Agent.update(clock, fn _ -> 2_000_000 end)
    assert Logins.pane_login(logins, "work", "s1") == :ok
    assert %{state: "logged_in", login_at: 2_000_000} = Table.rows(conn)["work"]

    for at <- [1_999_999, 2_000_000] do
      assert Logins.failed(logins, "work", again.(30, at)) == {:ok, :stale}
    end

    assert Logins.marked(logins, "work") == {:ok, false}
    assert Logins.failed(logins, "work", again.(31, 2_000_001)) == {:ok, :marked}
    assert Logins.marked(logins, "work") == {:ok, true}

    # The look's path: a recheck clears again, and the look that reads the line marks.
    Agent.update(clock, fn _ -> 3_000_000 end)
    assert Logins.recheck(logins, "work") == :ok
    assert Logins.marked(logins, "work") == {:ok, false}
    assert Logins.lost(logins, "work", :expired, session: "s1") == :ok
    assert Logins.marked(logins, "work") == {:ok, true}
  end
end
