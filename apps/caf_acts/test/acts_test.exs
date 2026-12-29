defmodule CodingAgentFramework.ActsTest do
  @moduledoc """
  `Acts` on a SQLite file in the test's own directory: one claim per state under the unique
  index, a restart's interrupt, the fault ledger, the cue, and the rows it takes from the two
  tables it replaced.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Acts, Store}
  alias CodingAgentFramework.Acts.Table

  doctest Acts
  doctest Table

  setup do
    dir = test_dir()
    me = self()
    opts = [db: Path.join(dir, "acts.db"), host: "h", instance: "i", notify: &send(me, &1)]
    {:ok, dir: dir, opts: opts, acts: start!(opts, "s1")}
  end

  defp start!(opts, start_id) do
    {:ok, acts} = Acts.start_link([start_id: start_id] ++ opts)
    acts
  end

  defp status(acts, id), do: elem(Acts.get(acts, id), 1).status

  test "one claim per state, whoever the actor and the act", %{acts: acts} do
    assert {:ok, a} = Acts.claim(acts, "app-main", "app-a", {:stuck, 1}, :interrupt)
    assert_received %{topic: "acts:h:i", ids: [^a]}

    assert Acts.claim(acts, "operator", "app-a", {:stuck, 1}, :resume) ==
             {:refused, {:claimed, "app-main"}}

    assert {:ok, b} = Acts.claim(acts, "app-main", "app-a", {:stuck, 2}, :interrupt)
    assert {:ok, c} = Acts.claim(acts, "app-main", "app-b", {:stuck, 1}, :interrupt)

    assert {:ok, [%{id: ^a, state: ~s(["stuck",1]), act: "interrupt"}, %{id: ^b}, %{id: ^c}]} =
             Acts.rows(acts)

    # A state stays claimed whatever its claim's end.
    assert {:ok, :not_verified} = Acts.settle(acts, a, :not_verified, answer: {:ok, :sent})

    assert Acts.claim(acts, "operator", "app-a", {:stuck, 1}, :resume) ==
             {:refused, {:already_claimed, "app-main"}}

    assert {:ok, %{outcome: "not_verified", answer: ~s(["ok","sent"])}} = Acts.get(acts, a)
    assert Acts.settle(acts, a, :verified) == {:refused, {:not_open, :settled}}
    assert Acts.settle(acts, 999, :verified) == {:refused, :unknown_act}
  end

  test "a row with a status a later build wrote is refused by its text, and Acts goes on",
       %{acts: acts, opts: opts} do
    {:ok, id} = Acts.claim(acts, "app-main", "alpha", "k1", :reopen)
    {:ok, db} = Table.open(opts[:db])
    Store.query(db, "UPDATE acts SET status = 'f982 parked' WHERE id = ?1", [id])
    status = {:unknown, "f982 parked"}

    assert Acts.acted(acts, id) == {:refused, {:not_claimed, status}}
    assert Acts.settle(acts, id, :verified) == {:refused, {:not_open, status}}
    assert Acts.note(acts, id, "key", "value") == {:refused, {:not_open, status}}
    assert {:ok, %{status: "f982 parked"}} = Acts.get(acts, id)
  end

  test "an act whose outcome waits, settled later with the act's time kept", %{acts: acts} do
    {:ok, id} = Acts.claim(acts, "recoveries:h:s", "alpha", "k1", :reopen)
    assert {:ok, :acted} = Acts.acted(acts, id, answer: "ok", detail: "%3")
    assert Acts.acted(acts, id) == {:refused, {:not_claimed, :acted}}
    {:ok, %{acted_at: at}} = Acts.get(acts, id)
    assert {:ok, :recovered} = Acts.settle(acts, id, :recovered, acted: true)

    assert {:ok, %{status: "settled", acted_at: ^at, detail: "%3", reason: nil}} =
             Acts.get(acts, id)
  end

  # F-589: what an open act waits on, kept on its row while it waits, cleared after.
  test "a note sets or clears one key of an open act's detail, and an ended act takes none",
       %{acts: acts} do
    {:ok, id} = Acts.claim(acts, "operator", "app-main", 1, :move)
    {:ok, :acted} = Acts.acted(acts, id)
    assert_received %{ids: [^id]}
    assert_received %{ids: [^id]}

    # Clearing a key the detail never had writes nothing and cues nothing.
    assert {:ok, :noted} = Acts.note(acts, id, :waits_on, nil)
    assert {:ok, %{detail: nil}} = Acts.get(acts, id)
    refute_received %{ids: [^id]}

    assert {:ok, :noted} = Acts.note(acts, id, :waits_on, %{scope_loaded: "caf-a-main"})
    assert_received %{topic: "acts:h:i", ids: [^id]}
    assert {:ok, %{detail: ~s({"waits_on":{"scope_loaded":"caf-a-main"}})}} = Acts.get(acts, id)

    # The same wait again writes nothing; another key keeps the wait.
    assert {:ok, :noted} = Acts.note(acts, id, "waits_on", %{"scope_loaded" => "caf-a-main"})
    refute_received %{ids: [^id]}
    assert {:ok, :noted} = Acts.note(acts, id, :step, "resume")
    assert {:ok, %{detail: detail}} = Acts.get(acts, id)

    assert JSON.decode!(detail) == %{
             "step" => "resume",
             "waits_on" => %{"scope_loaded" => "caf-a-main"}
           }

    assert {:ok, :noted} = Acts.note(acts, id, :waits_on, nil)
    assert {:ok, %{detail: ~s({"step":"resume"})}} = Acts.get(acts, id)

    assert {:ok, :verified} = Acts.settle(acts, id, :verified)

    assert Acts.note(acts, id, :waits_on, %{scope_loaded: "x"}) ==
             {:refused, {:not_open, :settled}}

    assert Acts.note(acts, 999, :waits_on, nil) == {:refused, :unknown_act}
  end

  # ActsCut.tla's ClaimSkipped (F-949).
  test "a claim of a skipped state is a new row, and sets the skipped one aside", %{acts: acts} do
    {:ok, id} = Acts.skip(acts, "r", "alpha", "k1", :reopen, {:sample_too_old, 40})
    assert {:ok, ^id} = Acts.skip(acts, "r", "alpha", "k1", :reopen, {:sample_too_old, 50})
    assert {:ok, %{status: "skipped", reason: ~s(["sample_too_old",50])}} = Acts.get(acts, id)
    {:ok, other} = Acts.claim(acts, "r", "beta", "k1", :reopen)
    assert {:ok, ^other} = Acts.newest(acts)
    assert {:ok, claim} = Acts.claim(acts, "r", "alpha", "k1", :reopen)
    assert claim > other
    assert {:ok, %{status: "claimed", reason: nil, state: "k1"}} = Acts.get(acts, claim)

    assert {:ok, %{status: "skipped", state: nil, detail: ~s({"state":"k1"})}} =
             Acts.get(acts, id)

    assert Acts.skip(acts, "r", "alpha", "k1", :reopen, :late) == {:refused, {:claimed, "r"}}
  end

  test "a restart closes another start's open claims as interrupted, never this start's", ctx do
    {:ok, open} = Acts.claim(ctx.acts, "app-main", "app-a", 1, :interrupt)
    {:ok, done} = Acts.claim(ctx.acts, "app-main", "app-b", 1, :interrupt)
    {:ok, :verified} = Acts.settle(ctx.acts, done, :verified)

    # A second open in the same start closes nothing live.
    again = start!(ctx.opts, "s1")
    assert status(again, open) == "claimed"

    restarted = start!(ctx.opts, "s2")
    assert {status(restarted, open), status(restarted, done)} == {"interrupted", "settled"}

    assert Acts.claim(restarted, "app-main", "app-a", 1, :interrupt) ==
             {:refused, {:already_claimed, "app-main"}}

    assert Acts.settle(restarted, open, :verified) == {:refused, {:not_open, :interrupted}}
    assert {:ok, [%{id: ^open}]} = Acts.faults(restarted)
  end

  # F-810: another connection holds the lock through a restart. `Acts` starts, as its start no
  # longer writes. The earlier start's claim reads `claimed` while the lock is held; once it is
  # gone, the `:cut` timer writes it `interrupted`.
  test "a start under a held lock starts, and cuts the earlier start's claim after", ctx do
    {:ok, open} = Acts.claim(ctx.acts, "app-main", "app-a", 1, :interrupt)
    :ok = GenServer.stop(ctx.acts)
    {:ok, lock} = await(fn -> Store.hold(ctx.opts[:db]) end, scaled(10_000))

    {acts, log} =
      CodingAgentFramework.TestLog.with_log(fn ->
        acts = start_supervised!({Acts, [start_id: "s2"] ++ ctx.opts})
        assert %{busy: %{skipped: 1}} = :sys.get_state(acts, scaled(30_000))
        acts
      end)

    assert log =~ "Acts skipped a tick"
    assert status(acts, open) == "claimed"
    :ok = Store.let_go(lock)
    cut = fn -> if status(acts, open) == "interrupted", do: {:ok, :cut} end
    assert {:ok, :cut} = await(cut, scaled(15_000))
  end

  # F-192: a healer's restart closes the person's claims it held, whatever else a row's detail
  # holds: text that is not JSON, a map beside the healer, or another healer's name.
  test "an actor that restarts closes the claims that name it as their healer", %{acts: acts} do
    {:ok, pane} = Acts.claim(acts, "r1", "alpha", "k1", :reopen, detail: "%3")
    {:ok, word} = Acts.claim(acts, "sam", "beta", "k1", :reopen, detail: "plain words")

    {:ok, press} =
      Acts.claim(acts, "sam", "gamma", "k1", :press_stop, detail: %{by: "sam"}, healer: "r1")

    {:ok, other} = Acts.claim(acts, "sam", "delta", "k1", :reopen, healer: "r2")
    assert {:ok, %{detail: ~s({"by":"sam","healer":"r1"})}} = Acts.get(acts, press)
    assert Acts.interrupt(acts, "r1") == {:ok, [pane, press]}

    assert Enum.map([pane, word, press, other], &status(acts, &1)) ==
             ~w(interrupted claimed interrupted claimed)
  end

  test "an actor that restarts closes its own claims; a person clears what waits", %{acts: acts} do
    {:ok, mine} = Acts.claim(acts, "r1", "alpha", "k1", :reopen)
    {:ok, other} = Acts.claim(acts, "r2", "alpha", "k2", :reopen)
    assert {:ok, [^mine]} = Acts.interrupt(acts, "r1")
    assert {status(acts, mine), status(acts, other)} == {"interrupted", "claimed"}

    assert {:ok, [^mine]} = Acts.clear(acts, [mine, other])
    assert {:ok, []} = Acts.clear(acts, [mine])
    assert {:ok, %{cleared_at: at}} = Acts.get(acts, mine)
    assert is_integer(at)
  end

  test "a record takes no claim; the fault ledger is a query of the rows", %{acts: acts} do
    {:ok, a} = Acts.record(acts, "app-main", "app-a", :start, :recovered)
    {:ok, b} = Acts.record(acts, "app-main", "app-a", :start, :failed, reason: {:exit, 1})
    {:ok, c} = Acts.claim(acts, "app-main", "app-a", 3, :resume)
    {:ok, :unknown} = Acts.settle(acts, c, :unknown, reason: :timeout)

    assert {:ok, [%{id: ^a, state: nil}, %{id: ^b}, %{id: ^c}]} = Acts.rows(acts, target: "app-a")
    assert {:ok, [%{id: ^b, reason: ~s(["exit",1])}, %{id: ^c}]} = Acts.faults(acts)
    assert {:ok, [%{id: ^c}]} = Acts.faults(acts, act: [:resume, "end"])
    assert Acts.rows(acts, owner: "x") == {:refused, {:no_column, :owner}}
  end

  # F-126's new-5: nothing is pruned, so a reader reads by actor and time; nil is NULL.
  test "rows since a time, by any of its times, and a NULL column", ctx do
    time = :counters.new(1, [])
    clock = fn -> :counters.get(time, 1) end
    acts = start!(Keyword.put(ctx.opts, :clock, clock), "s2")

    :counters.put(time, 1, 10)
    {:ok, old} = Acts.claim(acts, "r", "a", 1, :reopen)
    Acts.settle(acts, old, :failed, reason: :repeating)
    {:ok, open} = Acts.claim(acts, "r", "a", 2, :reopen)
    :counters.put(time, 1, 20)
    Acts.acted(acts, open)
    {:ok, new} = Acts.claim(acts, "r", "b", 3, :reopen)

    ids = fn filter -> Enum.map(elem(Acts.rows(acts, filter), 1), & &1.id) end
    assert ids.(actor: "r", since: 20) == [open, new]
    assert ids.(actor: "r", target: "a", since: 20) == [open]
    assert ids.(actor: "r", reason: "repeating", cleared_at: nil) == [old]

    :counters.put(time, 1, 30)
    Acts.clear(acts, [old])
    assert ids.(actor: "r", since: 30) == [old]
    assert ids.(actor: "r", reason: "repeating", cleared_at: nil) == []
  end

  # F-828, `Menu.tla`'s ActsClaim: a claim read at or past its caller's deadline writes nothing,
  # so a caller that gave up on it never leaves a claim behind; one in time is taken.
  test "a claim read past its caller's deadline writes nothing", ctx do
    acts = start!(Keyword.put(ctx.opts, :clock, fn -> 1_000 end), "s2")

    assert {:refused, :caller_gone} =
             Acts.claim(acts, "sam", "alpha", "answer:a", :answer, caller_deadline: 1_000)

    assert {:ok, []} = Acts.rows(acts, target: "alpha")

    assert {:refused, {:bad, :caller_deadline}} =
             Acts.claim(acts, "sam", "alpha", "answer:a", :answer, caller_deadline: "soon")

    assert {:ok, id} =
             Acts.claim(acts, "sam", "alpha", "answer:a", :answer, caller_deadline: 1_001)

    assert {:ok, [%{id: ^id, state: "answer:a", status: "claimed"}]} =
             Acts.rows(acts, target: "alpha", state: "answer:a")
  end

  # Claim.tla's Free (F-231's new-6): a stop refused before it acted, settled not_verified with
  # `free: true`, leaves its state free, and the next claim of that state is taken; the refused
  # row stays a fault, its state in its detail. A refusal not freed, and a row that acted, keep
  # their state.
  test "a claim refused before it acted frees its state; one that acted keeps it", %{acts: acts} do
    state = %{report: "queued"}
    {:ok, refused} = Acts.claim(acts, "operator", "app-api", state, :stop, detail: %{why: 1})
    reason = {:report, "queued"}

    assert {:ok, :not_verified} =
             Acts.settle(acts, refused, :not_verified, answer: {:refused, reason}, free: true)

    assert {:ok, again} = Acts.claim(acts, "operator", "app-api", state, :stop)
    assert again != refused

    assert {:ok, %{state: nil, outcome: "not_verified", detail: detail} = old} =
             Acts.get(acts, refused)

    assert Acts.fault?(old)
    assert %{"why" => 1, "state" => text} = JSON.decode!(detail)
    assert text == Store.text(state)

    # An act that ran keeps its state, even asked to free it.
    assert {:ok, :not_verified} = Acts.settle(acts, again, :not_verified, acted: true, free: true)

    assert {:refused, {:already_claimed, "operator"}} =
             Acts.claim(acts, "operator", "app-api", state, :stop)

    # A refusal not freed, one a person must look at first, keeps it too.
    {:ok, kept} = Acts.claim(acts, "recoveries", "app-api", %{lost: 3}, :reopen)
    assert {:ok, :failed} = Acts.settle(acts, kept, :failed, reason: :repeating)

    assert {:refused, {:already_claimed, "recoveries"}} =
             Acts.claim(acts, "recoveries", "app-api", %{lost: 3}, :reopen)
  end

  # F-631 (`StopClaim.tla`'s Over): `over: :unverified` takes over a settled row of the same act
  # whose stop was not confirmed, `over: :settled` any settled row. An open row still refuses
  # `claimed`. Both take a row a restart cut (F-952): its act may still run, but an end names one
  # process, and that process ended twice is ended once. A claim with no `over:` is refused it.
  test "an end takes a settled or cut claim of its state over, never an open one", ctx do
    acts = ctx.acts
    {:ok, lost} = Acts.claim(acts, "app-main", "app-unit", 1, :end)

    assert Acts.claim(acts, "app-main", "app-unit", 1, :end, over: :settled) ==
             {:refused, {:claimed, "app-main"}}

    assert {:ok, :not_verified} = Acts.settle(acts, lost, :not_verified, acted: true)
    assert {:ok, again} = Acts.claim(acts, "app-main", "app-unit", 1, :end, over: :unverified)
    assert {:ok, %{state: nil, detail: ~s({"state":"1"})}} = Acts.get(acts, lost)

    # Not a verified row, nor another act's: those wait for the state to move, or the operator.
    assert {:ok, :verified} = Acts.settle(acts, again, :verified, acted: true)
    {:ok, answer} = Acts.claim(acts, "app-main", "app-unit", 2, :answer)
    assert {:ok, :not_verified} = Acts.settle(acts, answer, :not_verified, acted: true)

    for state <- [1, 2] do
      assert {:refused, {:already_claimed, "app-main"}} =
               Acts.claim(acts, "app-main", "app-unit", state, :end, over: :unverified)

      assert {:ok, _} = Acts.claim(acts, "operator", "app-unit", state, :end, over: :settled)
    end

    {:ok, cut} = Acts.claim(acts, "app-main", "app-unit", 3, :end)
    {:ok, _cut} = Acts.claim(acts, "app-main", "app-unit", 5, :answer)
    GenServer.stop(acts)
    acts = start!(ctx.opts, "s2")

    # Another act's cut row waits for the operator: its act may have run, and may not twice.
    for {state, opts} <- [{3, []}, {5, []}, {5, [over: :unverified]}] do
      assert Acts.claim(acts, "app-main", "app-unit", state, :end, opts) ==
               {:refused, {:already_claimed, "app-main"}}
    end

    assert {:ok, _} = Acts.claim(acts, "app-main", "app-unit", 3, :end, over: :unverified)
    assert {:ok, %{status: "interrupted", state: nil}} = Acts.get(acts, cut)
    assert {:ok, _} = Acts.claim(acts, "operator", "app-unit", 5, :end, over: :settled)

    assert Acts.claim(acts, "operator", "app-unit", 4, :end, over: :all) ==
             {:refused, {:bad, :over}}
  end

  test "an answer that does not come is unknown, and a missing Acts refused", %{acts: acts} do
    :sys.suspend(acts)
    assert {:unknown, {:timeout, 50}} = Acts.rows(acts, [], timeout: 50)
    :sys.resume(acts)
    GenServer.stop(acts)
    assert {:refused, :no_acts} = Acts.rows(acts)
  end

  test "F-126: the rows of the recoveries and claims tables are taken once, converted", ctx do
    path = Path.join(ctx.dir, "old.db")
    claims = Path.join(ctx.dir, "claims.db")
    write_recoveries!(path)
    write_claims!(claims)

    acts = start!([db: path, claims: claims, host: "h", instance: "i"], "s9")
    {:ok, rows} = Acts.rows(acts)

    assert [
             %{actor: "recoveries:ws:t", target: "alpha", state: "ws:t:lost_viewer:alpha:0:7"} =
               failed,
             %{target: "alpha", status: "interrupted", reason: nil},
             %{act: "end", status: "acted", answer: "ok", detail: "%2"},
             %{status: "skipped", reason: ~s(["sample_too_old",31001])},
             %{actor: "app-main", target: "app-a", act: "fix", status: "settled"} = fix,
             %{target: "service:app-b", status: "interrupted"}
           ] = rows

    assert %{status: "settled", outcome: "failed", reason: "repeating", cleared_at: nil} = failed
    assert fix.state == Store.text(%{epoch: 2, held: ["r"]}) and fix.outcome == "not_verified"

    # A state claimed before stays claimed.
    assert Acts.claim(acts, "operator", "app-a", %{held: ["r"], epoch: 2}, :interrupt) ==
             {:refused, {:already_claimed, "app-main"}}

    # Both old tables are gone, so a second start takes nothing again.
    {:ok, db} = Store.open(path, "")
    assert Store.query(db, "SELECT name FROM sqlite_master WHERE name = 'recoveries'", []) == []
    {:ok, old} = Store.open(claims, "")
    assert Store.query(old, "SELECT name FROM sqlite_master WHERE name = 'claims'", []) == []
    GenServer.stop(acts)
    acts = start!([db: path, claims: claims, host: "h", instance: "i"], "s10")
    assert {:ok, ^rows} = Acts.rows(acts)
  end

  # The recoveries table as F-118 left it, with its `inspect` reasons.
  defp write_recoveries!(path) do
    {:ok, db} =
      Store.open(path, """
      CREATE TABLE recoveries (
        id INTEGER PRIMARY KEY, host TEXT NOT NULL, server TEXT NOT NULL, key TEXT NOT NULL,
        kind TEXT NOT NULL, socket TEXT NOT NULL, generation INTEGER, since INTEGER,
        status TEXT NOT NULL, reason TEXT, pane TEXT, open TEXT,
        claimed_at INTEGER NOT NULL, opened_at INTEGER, ended_at INTEGER, cleared_at INTEGER,
        UNIQUE (host, server, key));
      """)

    for {key, kind, status, reason, pane, open} <- [
          {"lost_viewer:alpha:0:7", "lost_viewer", "failed", ":repeating", nil, nil},
          {"lost_viewer:alpha:0:9", "lost_viewer", "unknown", ":interrupted", nil, nil},
          {"end:alpha:42:Tue", "end", "opened", nil, "%2", "ok"},
          {"lost_viewer:beta:0:3", "lost_viewer", "skipped", "{:sample_too_old, 31001}", nil, nil}
        ] do
      Store.insert(db, "recoveries",
        host: "ws",
        server: "t",
        key: key,
        kind: kind,
        socket: if(key =~ "beta", do: "beta", else: "alpha"),
        status: status,
        reason: reason,
        pane: pane,
        open: open,
        claimed_at: 5
      )
    end
  end

  # The claims table as F-119 left it, with its terms stored as Erlang's external format.
  defp write_claims!(path) do
    {:ok, db} =
      Store.open(path, """
      CREATE TABLE claims (
        id INTEGER PRIMARY KEY, caller TEXT NOT NULL, target BLOB NOT NULL, state BLOB NOT NULL,
        start_id TEXT NOT NULL, status TEXT NOT NULL, created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL);
      """)

    for {target, state, status} <- [
          {"app-a", %{held: ["r"], epoch: 2}, "not_verified"},
          {{:service, "app-b"}, 1, "claimed"}
        ] do
      Store.insert(db, "claims",
        caller: "app-main",
        target: {:blob, :erlang.term_to_binary(target)},
        state: {:blob, :erlang.term_to_binary(state)},
        start_id: "s0",
        status: status,
        created_at: 1,
        updated_at: 2
      )
    end
  end
end
