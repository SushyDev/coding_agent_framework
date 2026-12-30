defmodule CodingAgentFramework.UsageTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  import CodingAgentFramework.UsageSetup

  alias CodingAgentFramework.{Accounts, Store, TestHost, Usage, UsageSetup}
  alias CodingAgentFramework.Usage.{Allowance, Limit, Reading, Room, Table}

  doctest Usage
  doctest Reading
  doctest Table
  doctest Allowance
  doctest Limit
  doctest Room

  @windows [:used, :resets_at, :five_used, :five_resets_at]

  @now UsageSetup.now()

  defp window_gen do
    one_of([
      constant({nil, nil}),
      tuple({float(min: 0.0, max: 120.0), integer((@now - 10)..(@now + 10))})
    ])
  end

  defp reading_gen do
    one_of([
      map(
        {window_gen(), window_gen(), one_of([constant(nil), integer((@now - 10)..(@now + 10))])},
        fn {{u, r}, {fu, fr}, l} ->
          %{used: u, resets_at: r, five_used: fu, five_resets_at: fr, limited_until: l}
        end
      ),
      constant(nil),
      term()
    ])
  end

  # What the pick orders by, stated apart from `Room`: the five-hour room up to 10 %, then the
  # weekly room an hour. Every known reset here is within the five hours a rate counts at least.
  defp room_of(used, resets) when is_float(used) and is_integer(resets) and resets > @now,
    do: if(used >= 100.0, do: :spent, else: 100.0 - used)

  defp room_of(_, _), do: 100.0

  defp expected(%{used: u, resets_at: r, five_used: fu, five_resets_at: fr, limited_until: l}) do
    rooms = [room_of(u, r), room_of(fu, fr)]

    if :spent in rooms or (is_integer(l) and l > @now) do
      :spent
    else
      [week, five] = rooms
      known? = is_float(u) and is_integer(r) and r > @now
      {min(five, 10.0), week * 24 / if(known?, do: 5, else: 168)}
    end
  end

  defp expected(_), do: {10.0, 100.0 * 24 / 168}

  property "pick answers the most weekly room for the time to its reset, never a spent one" do
    check all(
            readings <- map(list_of({member_of(~w(a b c d)), reading_gen()}), &Map.new/1),
            among <- list_of(member_of(~w(a b c d e)), max_length: 6)
          ) do
      rooms = for a <- Enum.uniq(among), do: {a, expected(readings[a])}
      open = for {a, r} <- rooms, r != :spent, do: {a, r}

      case Usage.pick(readings, among, @now) do
        {:ok, account} ->
          {^account, room} = List.keyfind(open, account, 0)
          assert Enum.all?(open, fn {_, r} -> r <= room end)
          # The first in `among` at the same room.
          assert hd(for {a, r} <- open, r == room, do: a) == account

        {:refused, {:allowance, at}} ->
          assert open == [] and rooms != []
          assert is_integer(at) and at > @now * 1000

        {:refused, :no_account} ->
          assert among == []
      end
    end
  end

  test "the order of the open accounts, case by case" do
    day = 86_400
    at = fn used, days -> %{used: used, resets_at: @now + round(days * day)} end
    five = &Map.merge(&1, %{five_used: &2, five_resets_at: @now + 3_600})

    for {name, a, b, picked} <- [
          {"room lost sooner goes first", at.(76.0, 4.1), at.(77.0, 2.5), "b"},
          {"at the same reset, the most room", at.(76.0, 3), at.(77.0, 3), "a"},
          {"1 % that resets in a minute does not win", at.(99.0, 0.001), at.(40.0, 6), "b"},
          {"a whole room about to reset does", at.(20.0, 0.001), at.(0.0, 7), "a"},
          {"a nearly spent five hours comes last", five.(at.(20.0, 1), 91.0), at.(90.0, 6), "b"},
          {"10 % of the five hours is enough", five.(at.(20.0, 1), 90.0), at.(90.0, 6), "a"},
          {"both nearly spent: the more five-hour room", five.(at.(20.0, 1), 95.0),
           five.(at.(90.0, 6), 92.0), "b"},
          {"no reading is a whole week's room", nil, at.(80.0, 2), "a"},
          {"no reading loses to a faster rate", nil, at.(60.0, 2), "b"},
          {"a reset passed is as no reading", nil, at.(99.0, -1), "a"},
          {"a reset passed, named first", at.(99.0, -1), nil, "a"},
          {"an unknown reset is as no reading", nil, %{used: 50.0}, "a"},
          {"a tie goes to the first", at.(50.0, 3), at.(50.0, 3), "a"}
        ] do
      assert {name, Usage.pick(%{"a" => a, "b" => b}, ~w(a b), @now)} == {name, {:ok, picked}}
    end

    # Share.tla's PickBelow: a move takes the one below the share, a start the one lost sooner.
    readings = %{"a" => at.(92.0, 0.3), "b" => at.(50.0, 5)}
    assert Usage.pick(readings, ~w(a b), @now) == {:ok, "a"}
    assert Usage.pick(readings, ~w(a b), @now, week_least: 10) == {:ok, "b"}
    assert Usage.pick(readings, ~w(a), @now, week_least: 10) == {:ok, "a"}
  end

  test "an old reading stays good: only its window's reset gives the room back" do
    old = %{used: 70.0, resets_at: @now + 100, seen_at: 1}
    assert Room.room(old, @now) == {:room, 30.0}
    assert Room.room(old, @now + 100) == {:room, 100.0}
    assert Usage.pick(%{"a" => old, "b" => %{old | used: 60.0}}, ~w(a b), @now) == {:ok, "b"}
    assert Reading.status(old, @now) == {:current, 70.0}
    assert Reading.status(old, @now + 100) == {:assumed, 0.0}
  end

  test "an account able to spend credits is spent at its limit all the same" do
    limited = %{used: 1.0, resets_at: @now + 900, limited_until: @now + 60, can_spend: true}
    assert Room.room(limited, @now) == {:spent, (@now + 60) * 1000}
    assert Usage.pick(%{"a" => limited}, ["a", "b"], @now) == {:ok, "b"}
    assert Usage.pick(%{"a" => limited}, ["a"], @now + 60) == {:ok, "a"}
  end

  # AccountLimit.tla's MarkOwnModel (F-564): a model family's limit is kept under its family,
  # never as the account's, and spends the account only for new work on that model.
  test "a model's limit is the model's: the account still has room for another model" do
    %{usage: usage, db: db} = start(~w(a b), clock: fn -> @now end)
    ev = %{"source" => "transcript", "session" => "s1"}
    record = &%{"status" => "rejected", "resetsAt" => &2, "rateLimitType" => &1}
    opus = %{at: @now * 1000, evidence: ev, limit: record.("seven_day_opus", @now + 4 * 86_400)}

    assert {:ok, %{ids: [{"a", _}]}} = Usage.take(usage, "a", opus)
    {:ok, %{readings: %{"a" => a} = readings}} = Usage.readings(usage)
    assert %{limited_until: nil, limit_window: nil} = a
    assert %{"opus" => %{"until" => until, "window" => "seven_day_opus"}} = a.model_limits
    assert until == @now + 4 * 86_400

    # The gate reads the account's windows; the pick reads the new work's model.
    {:ok, conn} = Allowance.open(db)
    assert Allowance.check(conn, "a", now: @now) == :room
    assert Usage.pick(readings, ["a"], @now, model: "sonnet") == {:ok, "a"}

    assert Usage.pick(readings, ["a"], @now, model: "claude-opus-4-1") ==
             {:refused, {:allowance, until * 1000}}

    assert Usage.pick(readings, ["a", "b"], @now, model: "opus") == {:ok, "b"}

    # A read of the files with none keeps the row while it holds a model's limit.
    assert {:ok, _} = Usage.read(usage)
    assert {:ok, %{readings: %{"a" => %{model_limits: %{"opus" => _}}}}} = Usage.readings(usage)
    # An account window spends it for every model, the model's limit kept beside it.
    five = %{at: @now * 1000, evidence: ev, limit: record.("five_hour", @now + 600)}
    assert {:ok, %{ids: [_]}} = Usage.take(usage, "a", five)
    {:ok, %{readings: %{"a" => a} = readings}} = Usage.readings(usage)
    assert %{limited_until: five_until, model_limits: %{"opus" => _}} = a
    assert five_until == @now + 600

    assert Usage.pick(readings, ["a"], @now, model: "sonnet") ==
             {:refused, {:allowance, five_until * 1000}}
  end

  test "a limit record is an exact fact: a later reset replaces it, a late earlier one does not" do
    %{usage: usage, db: db} = start(~w(a b), clock: fn -> @now end)
    record = &%{"status" => "rejected", "resetsAt" => &1, "rateLimitType" => "seven_day"}
    ev = %{"source" => "transcript", "session" => "s1"}

    assert {:ok, %{ids: [{"a", _}]}} =
             Usage.take(usage, "a", %{at: @now * 1000, evidence: ev, limit: record.(@now + 600)})

    assert_receive %{topic: "usage:h:a", ids: [_]}
    {:ok, %{readings: %{"a" => a}}} = Usage.readings(usage)

    assert %{
             limited_until: until,
             limit_window: "seven_day",
             can_spend: false,
             evidence: evidence
           } = a

    assert until == @now + 600
    # The evidence names when the limit was reached (F-498).
    assert evidence == Map.put(ev, "at", @now * 1000)
    {:ok, conn} = Allowance.open(db)
    assert Allowance.check(conn, "a", now: @now) == {:spent, (@now + 600) * 1000}

    # Read late, an earlier reset changes nothing; a later one replaces it.
    late = %{at: @now * 1000, evidence: ev, limit: record.(@now + 60)}
    assert {:ok, %{ids: []}} = Usage.take(usage, "a", late)
    later = %{at: @now * 1000, evidence: ev, limit: record.(@now + 900)}
    assert {:ok, %{ids: [_]}} = Usage.take(usage, "a", later)
    assert Allowance.check(conn, "a", now: @now) == {:spent, (@now + 900) * 1000}

    # A record that is not a rejection adds nothing; one malformed is refused.
    allowed = %{at: @now * 1000, evidence: ev, limit: %{"status" => "allowed"}}
    assert {:ok, %{ids: []}} = Usage.take(usage, "a", allowed)
    bad = %{at: @now * 1000, evidence: ev, limit: %{"status" => "rejected"}}
    assert {:refused, {:malformed, _}} = Usage.take(usage, "a", bad)
    assert {:refused, {:unknown_account, "z"}} = Usage.take(usage, "z", later)

    # A read of the files keeps the limit of an account that has no file.
    assert {:ok, _} = Usage.read(usage)
    {:ok, %{readings: %{"a" => a}}} = Usage.readings(usage)
    assert a.limited_until == @now + 900
  end

  # F-498: a main limited on another account was moved here, and its transcript came along
  # with the limit line in it.
  test "a limit naming another window than the account's own, under its limit, is not the account's" do
    %{usage: usage} = start(~w(a b), clock: fn -> @now end)
    own_reset = @now + 5 * 86_400
    ev = %{"source" => "transcript", "session" => "s1"}
    record = &%{"status" => "rejected", "resetsAt" => &1, "rateLimitType" => "seven_day"}
    week = &%{"seven_day" => %{"utilization" => &1, "resetsAt" => own_reset}}

    # The account's own week is at half: a line naming another reset is not taken.
    assert {:ok, %{ids: [_]}} =
             Usage.take(usage, "a", %{at: @now * 1000, evidence: ev, windows: week.(0.5)})

    copied = %{at: @now * 1000 + 1, evidence: ev, limit: record.(@now + 2 * 86_400)}
    assert {:ok, %{ids: []}} = Usage.take(usage, "a", copied)
    assert {:ok, %{readings: %{"a" => %{limited_until: nil, used: 50.0}}}} = Usage.readings(usage)

    # A line naming its own week's reset is the account's.
    own = %{at: @now * 1000 + 2, evidence: ev, limit: record.(own_reset)}
    assert {:ok, %{ids: [_]}} = Usage.take(usage, "a", own)
    assert {:ok, %{readings: %{"a" => %{limited_until: ^own_reset}}}} = Usage.readings(usage)

    # A limit taken before the account had a reading, then a reading under its limit of another
    # window: the limit is dropped.
    assert {:ok, %{ids: [_]}} = Usage.take(usage, "b", copied)
    assert {:ok, %{readings: %{"b" => %{limited_until: until}}}} = Usage.readings(usage)
    assert until == @now + 2 * 86_400

    assert {:ok, %{ids: [_]}} =
             Usage.take(usage, "b", %{at: @now * 1000 + 3, evidence: ev, windows: week.(0.5)})

    assert {:ok, %{readings: %{"b" => %{limited_until: nil, evidence: nil}}}} =
             Usage.readings(usage)

    # A full week is the account's limit whatever reset the line names.
    full = %{at: @now * 1000 + 4, evidence: ev, windows: week.(1)}
    assert {:ok, %{ids: [_]}} = Usage.take(usage, "b", full)
    later = %{at: @now * 1000 + 5, evidence: ev, limit: record.(@now + 2 * 86_400)}
    assert {:ok, %{ids: [_]}} = Usage.take(usage, "b", later)
    assert {:ok, %{readings: %{"b" => %{limited_until: ^until}}}} = Usage.readings(usage)
  end

  # F-498 (b): AccountLimit.tla's Drops, and OwnLimitHeld.
  test "the account's newer reading of a limit's own window, under its limit, drops the limit" do
    %{usage: usage} = start(~w(a b c), clock: fn -> @now end)
    reset = @now + 5 * 86_400
    ev = %{"source" => "transcript", "session" => "s1"}
    limit = %{"status" => "rejected", "resetsAt" => reset, "rateLimitType" => "seven_day"}
    week = &%{"seven_day" => %{"utilization" => &1, "resetsAt" => reset}}
    at = @now * 1000

    # A reading under the limit from before the limit was reached does not decide.
    for x <- ~w(a b) do
      assert {:ok, _} = Usage.take(usage, x, %{at: at - 1, evidence: ev, windows: week.(0.97)})
      assert {:ok, %{ids: [_]}} = Usage.take(usage, x, %{at: at, evidence: ev, limit: limit})
    end

    # A newer reading of the full window keeps it; one under the limit drops it.
    assert {:ok, _} = Usage.take(usage, "a", %{at: at + 1, evidence: ev, windows: week.(1)})
    assert {:ok, _} = Usage.take(usage, "b", %{at: at + 1, evidence: ev, windows: week.(0.97)})
    assert {:ok, %{readings: r}} = Usage.readings(usage)
    assert %{limited_until: ^reset, used: 100.0} = r["a"]
    assert %{limited_until: nil, evidence: nil, used: 97.0} = r["b"]

    # A line read late, as after a restart, older than a reading under the limit: not taken.
    assert {:ok, _} = Usage.take(usage, "c", %{at: at + 1, evidence: ev, windows: week.(0.97)})
    assert {:ok, %{ids: []}} = Usage.take(usage, "c", %{at: at, evidence: ev, limit: limit})
    assert {:ok, %{readings: %{"c" => %{limited_until: nil}}}} = Usage.readings(usage)
  end

  defmodule FakeStream do
    @moduledoc "A stand-in of `Stream`'s `rows/2`: the rows an Agent holds."
    def rows(agent, _opts), do: {:ok, %{rows: Agent.get(agent, & &1)}}
  end

  test "a transcript's limit line is the account's record, once, on its account's cue" do
    alias CodingAgentFramework.Transcripts

    tdb = Path.join(TestHost.test_dir(), "transcripts.db")
    {:ok, conn} = Transcripts.Table.open(tdb)
    %{usage: usage} = start(~w(a b), transcripts_db: tdb, clock: fn -> @now end)

    line = fn uuid, resets ->
      JSON.encode!(%{
        "type" => "assistant",
        "uuid" => uuid,
        "timestamp" => "2026-11-21T06:48:44.124Z",
        "isApiErrorMessage" => true,
        "apiError" => "usage_limit_reached",
        "quotaLimits" => %{
          "status" => "rejected",
          "resetsAt" => resets,
          "rateLimitType" => "seven_day"
        },
        "message" => %{"id" => uuid, "stop_reason" => "stop_sequence", "content" => []}
      }) <> "\n"
    end

    put = fn bytes ->
      {:ok, fold} = Transcripts.Fold.take(Transcripts.Fold.new(), bytes)
      row = %{path: "/t/s1.jsonl", fold: fold, rewrites: 0, problem: nil}
      Transcripts.Table.write(conn, "h", [{"b", [{"s1", row}]}], @now * 1000)
      :ok = Usage.cue(usage, %{topic: "transcripts:h:b", ids: [1]})
    end

    put.(line.("l1", @now + 600))
    assert_receive %{topic: "usage:h:b", ids: [_]}
    {:ok, %{readings: %{"b" => b}}} = Usage.readings(usage)
    assert %{limited_until: until, limit_window: "seven_day"} = b
    assert until == @now + 600
    assert %{"source" => "transcript", "session" => "s1", "line" => "l1", "at" => _} = b.evidence

    # The same line read again adds nothing; a later limit's line replaces it.
    put.(line.("l1", @now + 600))
    refute_receive %{topic: "usage:h:b"}, 100
    put.(line.("l1", @now + 600) <> line.("l2", @now + 900))
    assert_receive %{topic: "usage:h:b", ids: [_]}
    assert {:ok, %{readings: %{"b" => %{limited_until: later}}}} = Usage.readings(usage)
    assert later == @now + 900
  end

  # F-498 (a): AccountLimit.tla's Marked. A move (the Mover) and a resume on another account
  # (Mains) both copy by `Transcripts.Copy`, so its marker closes both.
  test "a limit line a copy brought is never the account's; one written after the copy is" do
    alias CodingAgentFramework.Transcripts

    dir = TestHost.test_dir()
    tdb = Path.join(dir, "transcripts.db")
    {:ok, conn} = Transcripts.Table.open(tdb)
    %{usage: usage} = start(~w(a b), transcripts_db: tdb, clock: fn -> @now end)

    line = fn uuid, at, resets ->
      JSON.encode!(%{
        "type" => "assistant",
        "uuid" => uuid,
        "timestamp" => at |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601(),
        "isApiErrorMessage" => true,
        "apiError" => "usage_limit_reached",
        "quotaLimits" => %{
          "status" => "rejected",
          "resetsAt" => resets,
          "rateLimitType" => "seven_day"
        },
        "message" => %{"id" => uuid, "stop_reason" => "stop_sequence", "content" => []}
      }) <> "\n"
    end

    # The session hit the limit on its first account, then was copied to b, with no reading
    # of b at all.
    {from, to} = {Path.join(dir, "from"), Path.join(dir, "to")}
    {:ok, source} = Transcripts.path(from, "/srv/app", "s1")
    File.mkdir_p!(Path.dirname(source))
    File.write!(source, line.("l1", System.os_time(:millisecond) - 60_000, @now + 600))
    :ok = Transcripts.Copy.copy(from, to, "/srv/app", "s1")
    {:ok, copy} = Transcripts.path(to, "/srv/app", "s1")
    copied = Transcripts.Copy.copied_at(copy)

    put = fn bytes ->
      {:ok, fold} = Transcripts.Fold.take(Transcripts.Fold.new(), bytes)
      row = %{path: copy, fold: fold, rewrites: 0, problem: nil}
      Transcripts.Table.write(conn, "h", [{"b", [{"s1", row}]}], @now * 1000)
      :ok = Usage.cue(usage, %{topic: "transcripts:h:b", ids: [1]})
    end

    put.(File.read!(copy))
    refute_receive %{topic: "usage:h:b"}, 200
    refute match?({:ok, %{readings: %{"b" => _}}}, Usage.readings(usage))

    # The session hits b's own limit after the copy: that line is b's.
    put.(File.read!(copy) <> line.("l2", copied + 1, @now + 900))
    assert_receive %{topic: "usage:h:b", ids: [_]}
    assert {:ok, %{readings: %{"b" => b}}} = Usage.readings(usage)
    assert b.limited_until == @now + 900
    assert %{"line" => "l2"} = b.evidence
  end

  test "a headless session's stream gives the windows and the limit, on its cue" do
    {:ok, rows} = Agent.start_link(fn -> [] end)
    # The readings' clock is the test's, so the five-hour window's reset is still ahead.
    %{accounts: accounts, usage: usage} =
      start(~w(a b), stream: {FakeStream, rows}, clock: fn -> @now end)

    {:ok, dir} = Accounts.config_dir(accounts, "b")
    transcript = Path.join([dir, "projects", "-work", "s1.jsonl"])

    allowed = %{
      "status" => "allowed_warning",
      "unifiedWindows" => %{
        "five_hour" => %{"utilization" => 0.02, "resetsAt" => @now + 3600, "status" => "allowed"},
        "seven_day" => %{"utilization" => 0.41, "resetsAt" => @now + 86_400}
      }
    }

    row = %{
      session: "s1",
      transcript: transcript,
      written_at: @now * 1000,
      rate_limit: allowed
    }

    Agent.update(rows, fn _ -> [row] end)
    :ok = Usage.cue(usage, %{topic: "stream:h", ids: [1]})
    assert_receive %{topic: "usage:h:b", ids: [_]}
    {:ok, %{readings: %{"b" => b}}} = Usage.readings(usage)
    assert %{used: 41.0, five_used: 2.0, source: "stream", limited_until: nil} = b

    # The measured rejection names its window and reset; the other window stays.
    rejected = %{
      "status" => "rejected",
      "resetsAt" => @now + 600,
      "rateLimitType" => "five_hour",
      "overageStatus" => "rejected",
      "unifiedWindows" => %{"five_hour" => %{"utilization" => 1, "resetsAt" => @now + 3600}}
    }

    Agent.update(rows, fn _ ->
      [%{row | written_at: @now * 1000 + 5, rate_limit: rejected}]
    end)

    :ok = Usage.cue(usage, %{topic: "stream:h", ids: [1]})
    assert_receive %{topic: "usage:h:b", ids: [_]}
    {:ok, %{readings: %{"b" => b}}} = Usage.readings(usage)
    assert %{used: 41.0, five_used: 100.0, limited_until: until, can_spend: false} = b
    assert until == @now + 600
    assert %{"source" => "stream", "session" => "s1", "at" => _} = b.evidence

    # A status line written before the stream's reading does not replace it.
    {:ok, path} = Accounts.usage_file(accounts, "b")
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, JSON.encode!(week(45, @now + 86_400)))
    File.touch!(path, @now - 60)
    assert {:ok, _} = Usage.read(usage)

    assert {:ok, %{readings: %{"b" => %{five_used: 100.0, source: "stream"}}}} =
             Usage.readings(usage)

    # A later one does.
    File.touch!(path, @now + 60)
    assert {:ok, _} = Usage.read(usage)

    assert {:ok,
            %{readings: %{"b" => %{used: 45.0, source: "status_line", limited_until: ^until}}}} =
             Usage.readings(usage)
  end

  # F-455's rule, stated apart from the code: within one window (resets within 600 s) a lower
  # figure is not taken, and a window with an earlier reset is not either.
  defp kept(nil, reading), do: reading

  defp kept(good, reading) do
    Enum.reduce([{:used, :resets_at}, {:five_used, :five_resets_at}], reading, fn {u, r}, acc ->
      old? =
        is_number(good[u]) and is_number(reading[u]) and is_integer(good[r]) and
          is_integer(reading[r]) and
          if(abs(reading[r] - good[r]) <= 600,
            do: reading[u] < good[u] - 1.0e-6,
            else: reading[r] < good[r]
          )

      if old?, do: %{acc | u => good[u], r => good[r]}, else: acc
    end)
  end

  defp file_gen do
    one_of([
      map({float(min: 0.0, max: 100.0), integer()}, fn {u, r} -> JSON.encode!(week(u, r)) end),
      map({term(), term()}, fn {u, r} -> JSON.encode!(week(inspect(u), inspect(r))) end),
      constant(~s({"rate_limits": null})),
      constant(~s({"rate_limits": {"seven_day": {"used_percentage": 1}}})),
      constant(~s([1, 2])),
      binary(max_length: 20),
      constant(:missing)
    ])
  end

  property "each read is total over what the files hold, and keeps the last good reading" do
    check all(
            rounds <-
              list_of(fixed_map(%{"a" => file_gen(), "b" => file_gen()}),
                min_length: 1,
                max_length: 4
              ),
            max_runs: 25
          ) do
      %{accounts: accounts, usage: usage} = start(~w(a b))
      File.mkdir_p!(Path.join(accounts.home, "usage"))

      Enum.reduce(rounds, %{}, fn files, good ->
        for name <- ~w(a b) do
          {:ok, path} = Accounts.usage_file(accounts, name)

          case Map.get(files, name, :missing) do
            :missing -> File.rm(path)
            bytes -> File.write!(path, bytes)
          end
        end

        assert {:ok, _} = Usage.read(usage)
        {:ok, %{readings: readings}} = Usage.readings(usage)

        for name <- ~w(a b), into: %{} do
          bytes = Map.get(files, name, :missing)
          parsed = if bytes == :missing, do: :missing, else: Reading.parse(bytes)

          case parsed do
            :missing ->
              refute Map.has_key?(readings, name)
              {name, nil}

            {:ok, reading} ->
              kept = kept(good[name], reading)

              assert Map.take(readings[name], [:problem | @windows]) ==
                       Map.put(kept, :problem, nil)

              {name, kept}

            {:malformed, _} ->
              assert Map.take(readings[name], @windows) ==
                       (good[name] || Map.new(@windows, &{&1, nil}))

              assert is_binary(readings[name].problem)
              {name, good[name]}
          end
        end
      end)

      GenServer.stop(usage)
    end
  end

  test "the five-hour window is stored beside the weekly one, and gates a start" do
    %{accounts: accounts, usage: usage, db: db} = start(~w(a b), clock: fn -> @now end)
    File.mkdir_p!(Path.join(accounts.home, "usage"))
    week = ~s("seven_day": {"used_percentage": 10, "resets_at": #{@now + 900}})
    five = ~s("five_hour": {"used_percentage": 100, "resets_at": #{@now + 60}})

    for {name, limits} <- [{"a", week <> "," <> five}, {"b", week}] do
      {:ok, path} = Accounts.usage_file(accounts, name)
      File.write!(path, ~s({"rate_limits": {#{limits}}}))
    end

    assert {:ok, _} = Usage.read(usage)
    {:ok, %{readings: %{"a" => a}}} = Usage.readings(usage)
    assert %{five_used: 100.0, five_resets_at: reset} = a
    {:ok, conn} = Allowance.open(db)
    assert Allowance.check(conn, "a", now: @now) == {:spent, reset * 1000}
    assert Allowance.check(conn, "b", now: @now) == :room
    assert Allowance.check(conn, "none", now: @now) == :room
  end

  test "each window comes from the newest source that has it, and a reset five-hour one is unread" do
    {:ok, clock} = Agent.start_link(fn -> @now end)

    %{accounts: accounts, usage: usage, db: db} =
      start(~w(a), clock: fn -> Agent.get(clock, & &1) end)

    {:ok, path} = Accounts.usage_file(accounts, "a")
    File.mkdir_p!(Path.dirname(path))
    ev = %{"source" => "transcript", "session" => "s1"}

    unified = fn five, at ->
      %{"five_hour" => %{"utilization" => five, "resetsAt" => @now + 3600}}
      |> Map.merge(
        if at, do: %{"seven_day" => %{"utilization" => 0.3, "resetsAt" => at}}, else: %{}
      )
    end

    windows_of = fn ->
      {:ok, %{readings: %{"a" => a}}} = Usage.readings(usage)
      Map.take(a, ~w(used source seen_at five_used five_source five_seen_at five_resets_at)a)
    end

    # A reading with both windows.
    fact = %{at: @now * 1000, evidence: ev, windows: unified.(0.4, @now + 86_400)}
    assert {:ok, %{ids: [_]}} = Usage.take(usage, "a", fact)

    # A newer status line with only the weekly window: the weekly is its, the five-hour stays.
    File.write!(path, JSON.encode!(week(39, @now + 86_400)))
    File.touch!(path, @now + 60)
    assert {:ok, _} = Usage.read(usage)

    assert %{used: 39.0, source: "status_line", five_used: 40.0, five_source: "stream"} =
             windows_of.()

    assert %{seen_at: 1_800_000_060_000, five_seen_at: 1_800_000_000_000} = windows_of.()

    # A newer one with the five-hour window replaces it.
    five = %{"used_percentage" => 55, "resets_at" => @now + 3600}

    File.write!(
      path,
      JSON.encode!(put_in(week(49, @now + 86_400), ["rate_limits", "five_hour"], five))
    )

    File.touch!(path, @now + 120)
    assert {:ok, _} = Usage.read(usage)
    assert %{used: 49.0, five_used: 55.0, five_source: "status_line"} = windows_of.()

    # An older reading of it does not, and neither does an older weekly one.
    old = %{at: (@now + 90) * 1000, evidence: ev, windows: unified.(0.9, @now + 86_400)}
    assert {:ok, %{ids: []}} = Usage.take(usage, "a", old)
    assert %{used: 49.0, five_used: 55.0, five_seen_at: 1_800_000_120_000} = windows_of.()

    # A newer reading of the five-hour window alone replaces only it.
    new = %{at: (@now + 180) * 1000, evidence: ev, windows: unified.(0.7, nil)}
    assert {:ok, %{ids: [_]}} = Usage.take(usage, "a", new)

    assert %{used: 49.0, source: "status_line", five_used: 70.0, five_source: "stream"} =
             windows_of.()

    # Past its reset the five-hour window is unread, in the readings and the Tracker's view, and
    # its room is whole; the stored row keeps it until a newer reading has it.
    Agent.update(clock, fn _ -> @now + 3600 end)

    assert %{used: 49.0, five_used: nil, five_resets_at: nil, five_source: nil, five_seen_at: nil} =
             windows_of.()

    {:ok, %{readings: readings}} = Usage.readings(usage)
    assert Room.room(readings["a"], @now + 3600) == {:room, 51.0}
    {:ok, conn} = Table.open(db)
    {:ok, %{rows: rows}} = Table.rows(conn)
    assert [%{five_used: 70.0}] = rows
    view = Table.meta().view
    assert [%{five_used: nil, assumed: false}] = view.(rows, clock: fn -> @now + 3600 end)
    assert [%{five_used: 70.0}] = view.(rows, clock: fn -> @now end)
  end

  # The table before F-309: one time and source for the row, not one per window.
  @old_schema """
  CREATE TABLE usage_readings (
    id INTEGER PRIMARY KEY, account TEXT NOT NULL UNIQUE,
    used REAL, resets_at INTEGER, five_used REAL, five_resets_at INTEGER, seen_at INTEGER,
    problem TEXT, source TEXT, limited_until INTEGER, limit_window TEXT, can_spend INTEGER,
    evidence TEXT, written_at INTEGER NOT NULL);
  CREATE TABLE usage_reads (one INTEGER PRIMARY KEY CHECK (one = 1), read_at INTEGER NOT NULL);
  """

  test "a row from before each window kept its own time keeps its five-hour window's" do
    path = Path.join(TestHost.test_dir(), "usage.db")
    {:ok, old} = Store.open(path, @old_schema, [])
    old_at = (@now - 600) * 1000

    Store.query(
      old,
      "INSERT INTO usage_readings (account, used, resets_at, five_used, five_resets_at, " <>
        "seen_at, source, written_at) VALUES ('a', 10.0, ?1, 30.0, ?2, ?3, 'stream', ?3)",
      [@now + 86_400, @now + 3600, old_at]
    )

    Store.query(old, "INSERT INTO usage_reads VALUES (1, ?1)", [old_at])

    # The open that adds the columns gives the five-hour window the row's time and source; an
    # open of the file once it is up to date runs no backfill, so it takes no write lock.
    both = &Map.take(&1, ~w(seen_at source five_seen_at five_source)a)
    {:ok, db} = Table.open(path)
    {:ok, %{rows: [row]}} = Table.rows(db)

    assert both.(row) == %{
             seen_at: old_at,
             source: "stream",
             five_seen_at: old_at,
             five_source: "stream"
           }

    unfilled = "INSERT INTO usage_readings (account, five_used, seen_at, written_at) "
    Store.query(db, unfilled <> "VALUES ('b', 1.0, 1, 1)", [])
    {:ok, again} = Table.open(path)

    assert [[nil]] =
             Store.query(again, "SELECT five_seen_at FROM usage_readings WHERE id = 2", [])

    Store.query(again, "DELETE FROM usage_readings WHERE account = 'b'", [])

    # A newer reading with only the weekly window moves the weekly's time, not the five-hour's.
    %{accounts: accounts, usage: usage} = start(~w(a), db: path, clock: fn -> @now end)
    {:ok, file} = Accounts.usage_file(accounts, "a")
    File.mkdir_p!(Path.dirname(file))
    File.write!(file, JSON.encode!(week(19, @now + 86_400)))
    File.touch!(file, @now + 60)
    assert {:ok, _} = Usage.read(usage)
    {:ok, %{readings: %{"a" => a}}} = Usage.readings(usage)

    assert %{used: 19.0, five_used: 30.0} = a

    assert both.(a) == %{
             seen_at: (@now + 60) * 1000,
             source: "status_line",
             five_seen_at: old_at,
             five_source: "stream"
           }
  end

  # F-325: an idle read wrote its reads row, so it took the file's write lock every interval.
  test "a read that changes nothing writes nothing after the first; a newer status line writes" do
    me = self()

    %{accounts: accounts, usage: usage, db: path} =
      start(["a"], read_mark: &send(me, {:mark, &1}))

    now = System.os_time(:second)
    {:ok, file} = Accounts.usage_file(accounts, "a")
    File.mkdir_p!(Path.dirname(file))
    File.write!(file, JSON.encode!(week(5, now + 86_400)))
    assert {:ok, _} = Usage.read(usage)
    {:ok, db} = Table.open(path)
    {:ok, %{read_at: at, rows: [row]}} = Table.rows(db)

    version = Store.query(db, "PRAGMA data_version", [])
    for _ <- 1..20, do: assert({:ok, _} = Usage.read(usage))
    assert Store.query(db, "PRAGMA data_version", []) == version
    assert {:ok, %{read_at: ^at, rows: [^row]}} = Table.rows(db)
    # Each read of the files, the idle ones too, tells its time (F-712).
    for _ <- 1..21, do: assert_received({:mark, %{topic: "usage:h:a", read_at: m}} when m >= at)

    File.write!(file, JSON.encode!(week(7, now + 86_400)))
    File.touch!(file, now + 60)
    assert {:ok, _} = Usage.read(usage)
    assert Store.query(db, "PRAGMA data_version", []) != version
    assert {:ok, %{rows: [%{used: 7.0}]}} = Table.rows(db)
  end

  # F-455: every session on the account rewrites the one status-line file with the figure of its
  # own last answer, so a newer file may hold an older figure. Within one window it never falls.
  test "a window's usage never falls within one reset; a later reset is taken, an earlier not" do
    %{accounts: accounts, usage: usage, db: path} = start(["a"])
    now = System.os_time(:second)
    reset = now + 86_400
    {:ok, file} = Accounts.usage_file(accounts, "a")
    File.mkdir_p!(Path.dirname(file))
    {:ok, db} = Table.open(path)

    write = fn reading, at ->
      File.write!(file, JSON.encode!(reading))
      File.touch!(file, at)
      assert {:ok, _} = Usage.read(usage)
      {:ok, %{rows: [row]}} = Table.rows(db)
      row
    end

    assert %{used: 40.0} = write.(week(40, reset), now)
    # An idle session's older snapshot, written later: not taken.
    assert %{used: 40.0} = write.(week(19, reset), now + 10)
    # The same window rounded a few seconds apart is the same window.
    assert %{used: 40.0} = write.(week(19, reset + 5), now + 20)
    assert %{used: 44.0} = write.(week(44, reset), now + 30)
    # The next window: a lower figure is taken, and a snapshot of the last window is not.
    assert %{used: 2.0} = write.(week(2, reset + 7 * 86_400), now + 40)
    assert %{used: 2.0} = write.(week(44, reset), now + 50)
    # A reset past belief (a month ahead) is not a later window.
    assert %{used: 2.0} = write.(week(90, now + 30 * 86_400), now + 60)
  end

  # The account's file rewritten with `text` at second `at`, then read; answers the stored row.
  defp told(%{accounts: accounts, usage: usage, db: path}, text, at) do
    {:ok, file} = Accounts.usage_file(accounts, "a")
    File.mkdir_p!(Path.dirname(file))
    File.write!(file, JSON.encode!(text))
    File.touch!(file, at)
    assert {:ok, _} = Usage.read(usage)
    {:ok, db} = Table.open(path)
    {:ok, %{rows: [row]}} = Table.rows(db)
    row
  end

  # F-797: measured when an account's week was reset three days before its time: its working
  # sessions said 2 to 5 %, an idle one still 98 %, all with the same reset.
  test "a window reset before its time is read from a session's new answer, and no idle one undoes it" do
    ctx = start(["a"], clock: fn -> @now end)
    reset = @now + 3 * 86_400

    say = fn session, api, used, at ->
      told(ctx, week_of(session, api, used, reset), @now + at)
    end

    assert %{used: 97.0} = say.("busy", 10, 97, 0)
    assert %{used: 97.0} = say.("idle", 10, 98, 1)
    assert %{used: 98.0} = say.("busy", 20, 98, 2)
    # The reset: the working session's next answer is lower, and taken.
    assert %{used: 1.0, seen_at: seen} = say.("busy", 30, 1, 3)
    assert seen == (@now + 3) * 1000
    # The idle session's rewrite is neither taken nor does it touch the row's time.
    assert %{used: 1.0, seen_at: ^seen} = say.("idle", 10, 98, 4)
    # A session first seen now may be of any age.
    assert %{used: 1.0, seen_at: ^seen} = say.("late", 10, 60, 5)
    assert %{used: 2.0} = say.("late", 20, 2, 6)
    # The idle session works again: its answer is the account's figure.
    assert %{used: 3.0} = say.("idle", 20, 3, 7)
  end

  test "the row's time moves with an answer that confirms its figure, never with a rewrite" do
    ctx = start(["a"], clock: fn -> @now end)
    say = fn api, at -> told(ctx, week_of("s1", api, 40, @now + 86_400), @now + at).seen_at end
    first = @now * 1000

    assert say.(10, 0) == first
    assert say.(10, 10) == first
    assert say.(20, 20) == first + 20_000
  end

  test "each window is judged alone; an idle session's five-hour window ending is no answer" do
    ctx = start(["a"], clock: fn -> @now end)
    {week, five} = {@now + 86_400, @now + 3600}
    say = fn text, at -> told(ctx, text, @now + at) end

    assert %{used: 40.0, five_used: 50.0} = say.(week_of("s1", 1, 40, week, {50, five}), 0)
    assert %{used: 40.0, five_used: 3.0} = say.(week_of("s1", 2, 40, week, {3, five}), 1)
    assert %{used: 40.0, five_used: 3.0} = say.(week_of("s2", 1, 90, week, {80, five}), 2)
    assert %{used: 40.0, five_used: 3.0} = say.(week_of("s2", 1, 90, week), 3)
  end

  test "an answer of an earlier reset is taken, one whose reset has passed is not" do
    ctx = start(["a"], clock: fn -> @now end)
    say = fn api, used, reset, at -> told(ctx, week_of("s1", api, used, reset), @now + at) end

    assert %{used: 40.0} = say.(1, 40, @now + 5 * 86_400, 0)
    assert %{used: 20.0, resets_at: at} = say.(2, 20, @now + 86_400, 1)
    assert at == @now + 86_400
    assert %{used: 20.0} = say.(3, 99, @now - 60, 2)
  end

  test "after a start a session's first figure waits for its next change" do
    %{db: db} = ctx = start(["a"], clock: fn -> @now end)

    say = fn ctx, api, used, at ->
      told(ctx, week_of("s1", api, used, @now + 86_400), @now + at)
    end

    assert %{used: 5.0} = say.(ctx, 1, 5, 0)
    GenServer.stop(ctx.usage)

    ctx = start(["a"], clock: fn -> @now end, db: db)
    assert %{used: 5.0} = say.(ctx, 1, 98, 1)
    assert %{used: 6.0} = say.(ctx, 2, 6, 2)
  end

  # The account's true share moves by answers and by resets at any time; the file holds what any
  # session, idle or not, last wrote. A session's changed figure is the truth as it is written,
  # and every other write leaves the row as it was.
  property "the row follows the account's true share through resets, whatever idle sessions write" do
    step =
      one_of([
        tuple({constant(:answer), member_of(~w(s1 s2 s3)), integer(1..30)}),
        tuple({constant(:rewrite), member_of(~w(s1 s2 s3))}),
        constant(:reset)
      ])

    check all(steps <- list_of(step, max_length: 25), max_runs: 25) do
      ctx = start(["a"], clock: fn -> @now end)

      say = fn {api, used}, s, at ->
        told(ctx, week_of(s, api, used, @now + 86_400), @now + at)
      end

      # Every session has answered once, the row holding the last one's figure.
      own = Map.new(~w(s1 s2 s3), &{&1, {0, 1}})
      for s <- ~w(s1 s2 s3), do: say.(own[s], s, 0)

      steps
      |> Enum.with_index(1)
      |> Enum.reduce({1, own, 1.0}, fn
        {:reset, _at}, {_true, own, row} ->
          {0, own, row}

        {{:rewrite, s}, at}, {share, own, row} ->
          assert say.(own[s], s, at).used == row
          {share, own, row}

        {{:answer, s, more}, at}, {share, own, row} ->
          {api, last} = own[s]
          share = share + more
          own = Map.put(own, s, {api + 1, share})
          used = say.(own[s], s, at).used
          assert used == if(share == last, do: row, else: share / 1)
          {share, own, used}
      end)

      GenServer.stop(ctx.usage)
    end
  end

  test "a stream's next event is taken when it falls; its first only when it does not" do
    {:ok, rows} = Agent.start_link(fn -> [] end)

    %{accounts: accounts, usage: usage} =
      start(["a"], stream: {FakeStream, rows}, clock: fn -> @now end)

    {:ok, dir} = Accounts.config_dir(accounts, "a")

    say = fn session, share, at ->
      info = %{
        "status" => "allowed",
        "unifiedWindows" => %{
          "seven_day" => %{"utilization" => share, "resetsAt" => @now + 86_400}
        }
      }

      row = %{
        session: session,
        transcript: Path.join([dir, "projects", "-work", session <> ".jsonl"]),
        written_at: @now * 1000 + at,
        rate_limit: info
      }

      Agent.update(rows, fn _ -> [row] end)
      :ok = Usage.cue(usage, %{topic: "stream:h", ids: [1]})
      {:ok, %{readings: %{"a" => %{used: used}}}} = Usage.readings(usage)
      used
    end

    assert say.("s1", 0.5, 0) == 50.0
    assert say.("s2", 0.25, 1) == 50.0
    assert say.("s1", 0.125, 2) == 12.5
  end

  describe "a busy store (F-469)" do
    # Another connection holds the file's write lock past `Store.busy_bound/0`: the tick is
    # skipped and counted, the part lives on, and the next tick reads and writes as usual.
    test "a tick is skipped, a call answers store_busy, and the next tick runs" do
      %{accounts: accounts, usage: usage, db: db} = start(["a"], interval: 60_000)
      assert_receive %{topic: "usage:h:a"}, TestHost.scaled(10_000)
      now = System.os_time(:second)
      {:ok, file} = Accounts.usage_file(accounts, "a")
      File.mkdir_p!(Path.dirname(file))
      File.write!(file, JSON.encode!(week(5, now + 86_400)))

      {:ok, held} = TestHost.await(fn -> Store.hold(db) end)

      skips =
        TestHost.skips_of(usage, "Usage", fn ->
          send(usage, :tick)
          send(usage, :tick)

          assert %{busy: %{skipped: 2, streak: 2}} =
                   :sys.get_state(usage, TestHost.scaled(10_000))
        end)

      assert skips == 1
      assert Usage.read(usage) == {:unknown, :store_busy}
      refute_received %{topic: "usage:h:a"}

      :ok = Store.let_go(held)
      send(usage, :tick)
      assert_receive %{topic: "usage:h:a", ids: [_]}, TestHost.scaled(10_000)
      assert %{busy: %{skipped: 2, streak: 0}} = TestHost.state_of(usage)
      assert {:ok, %{readings: %{"a" => %{used: 5.0}}}} = Usage.readings(usage)
    end

    test "a stream cue is skipped, and the next cue takes the stream" do
      {:ok, rows} = Agent.start_link(fn -> [] end)

      %{accounts: accounts, usage: usage, db: db} =
        start(~w(a b), stream: {FakeStream, rows}, clock: fn -> @now end)

      rejected = %{
        "status" => "rejected",
        "resetsAt" => @now + 600,
        "rateLimitType" => "five_hour"
      }

      {:ok, dir} = Accounts.config_dir(accounts, "b")
      transcript = Path.join([dir, "projects", "-work", "s1.jsonl"])

      row = %{
        session: "s1",
        transcript: transcript,
        written_at: @now * 1000,
        rate_limit: rejected
      }

      Agent.update(rows, fn _ -> [row] end)

      {:ok, held} = TestHost.await(fn -> Store.hold(db) end)

      CodingAgentFramework.TestLog.capture_log(fn ->
        :ok = Usage.cue(usage, %{topic: "stream:h", ids: [1]})
        assert %{busy: %{skipped: 1, streak: 1}} = :sys.get_state(usage, TestHost.scaled(10_000))
      end)

      refute_received %{topic: "usage:h:b"}
      :ok = Store.let_go(held)
      :ok = Usage.cue(usage, %{topic: "stream:h", ids: [1]})
      assert_receive %{topic: "usage:h:b", ids: [_]}, TestHost.scaled(10_000)
      assert %{busy: %{streak: 0}} = TestHost.state_of(usage)
    end
  end

  defmodule TellingStream do
    @moduledoc """
    A stand-in of `Stream`'s `rows/2` that tells the test each read and what it read. Its
    Agent holds `{mode, rows}`: in mode `:fail` a read answers `{:unknown, :held}` once, and
    the next reads pass.
    """
    def rows({test, agent}, _opts) do
      case Agent.get_and_update(agent, fn {mode, rows} -> {{mode, rows}, {:pass, rows}} end) do
        {:fail, _} ->
          send(test, {:stream_read, :failed})
          {:unknown, :held}

        {:pass, rows} ->
          send(test, {:stream_read, rows})
          {:ok, %{rows: rows}}
      end
    end
  end

  defp stream_reads(reads) do
    receive do
      {:stream_read, read} -> stream_reads(reads ++ [read])
    after
      0 -> reads
    end
  end

  # F-860 (`CueMerge.tla`): the stream's cues queued before a read are that one read, and it
  # reads the rows as they are at the last cue.
  test "a thousand queued stream cues are one read, of the last cue's rows" do
    {:ok, held} = Agent.start_link(fn -> {:pass, []} end)
    %{usage: usage} = start(["a"], stream: {TellingStream, {self(), held}})
    last = [%{session: "s-last", rate_limit: nil}]

    :sys.suspend(usage)
    for _ <- 1..999, do: Usage.cue(usage, %{topic: "stream:h"})
    Agent.update(held, fn {mode, _} -> {mode, last} end)
    Usage.cue(usage, %{topic: "stream:h"})
    :sys.resume(usage)

    # The call waits behind the queued cues, so their one read is done once it answers.
    _ = TestHost.state_of(usage)
    assert stream_reads([]) == [last]
  end

  # F-860: taken, the cues bring nothing more, so a read that failed is brought again by a
  # bounded timer, with no cue.
  test "a stream read that failed is read again after again_after, with no cue" do
    {:ok, held} = Agent.start_link(fn -> {:fail, []} end)
    %{usage: usage} = start(["a"], stream: {TellingStream, {self(), held}}, again_after: 50)

    Usage.cue(usage, %{topic: "stream:h"})
    assert_receive {:stream_read, :failed}, TestHost.scaled(5_000)
    assert_receive {:stream_read, []}, TestHost.scaled(5_000)
  end
end
