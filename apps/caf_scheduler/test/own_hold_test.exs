defmodule CodingAgentFramework.OwnHoldTest do
  @moduledoc """
  A hold of this host with `own: true` (F-1052, `HostQuiet.tla`'s `NoOwnGrantHeld` and
  `OwnServed`): its new delegates and heavy runs wait with the hold's reason, its landings and main
  sessions are granted, and what runs goes on.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Scheduler, Store}
  alias CodingAgentFramework.Scheduler.Table

  @now 1_797_289_200_000
  # The wait the tests of a wait's end let run out.
  @subject_wait 100

  setup do
    {:ok, work} = Agent.start_link(fn -> MapSet.new() end)
    test = self()
    state = fn key -> if Agent.get(work, &(key in &1)), do: :ended, else: :live end

    opts = [
      db: Path.join(test_dir(), "leases.db"),
      host: "ws",
      resources: %{"slot" => 1, "seat" => 4, {"slot", "box"} => 1},
      holders: %{"work" => each_key(state)},
      notify: &send(test, {:cue, &1}),
      clock: fn -> @now end,
      interval: 3_600_000,
      max_wait: 3_600_000,
      place_keeps: 2
    ]

    %{opts: opts, work: work}
  end

  defp start(ctx, more \\ []) do
    spec = {Scheduler, Keyword.merge(ctx.opts, more)}
    start_supervised!(Supervisor.child_spec(spec, id: :scheduler))
  end

  defp req(id, class, more \\ %{}) do
    base = %{id: id, class: class, module: "m", account: nil, units: %{"seat" => 1}}
    base |> Map.put(:holder, {"work", id}) |> Map.merge(Map.new(more))
  end

  defp slot(id, class), do: req(id, class, units: %{"slot" => 1})

  defp ended(ctx, s, key) do
    Agent.update(ctx.work, &MapSet.put(&1, key))
    Scheduler.cue(s, %{topic: "jobs:ws"})
  end

  defp own(s, why \\ "disk full"), do: Scheduler.hold_host(s, "ws", why, own: true, by: "app")

  test "a new delegate and heavy run wait with the hold's reason until the release", ctx do
    s = start(ctx)
    assert {:ok, running} = Scheduler.request(s, req("d0", :delegate))
    assert {:ok, :held} = own(s)

    held = {:held, "disk full"}
    assert {:queued, %{barred: ^held}} = Scheduler.request(s, req("d1", :delegate))
    assert {:queued, %{barred: ^held}} = Scheduler.request(s, req("h1", :heavy))
    assert {:ok, %{waiting: waiting}} = Scheduler.view(s)
    assert [{"d1", ^held}, {"h1", ^held}] = Enum.sort(for w <- waiting, do: {w.id, w.why})

    # The two that pass, and another host, whose leases the option does not name.
    assert {:ok, _} = Scheduler.request(s, req("m1", :main))
    assert {:ok, _} = Scheduler.request(s, slot("l1", :landing))
    assert {:ok, _} = Scheduler.request(s, Map.put(slot("b1", :heavy), :where, %{host: "box"}))

    # Running work keeps its lease, and its id is answered it: it is no new one.
    assert {:ok, %{id: id, released_at: nil}} = Scheduler.request(s, req("d0", :delegate))
    assert id == running.id

    refute_received {:lease, _, _}
    assert {:ok, :released} = Scheduler.release_host(s, "ws")
    assert_receive {:lease, "d1", {:ok, _}}
    assert_receive {:lease, "h1", {:ok, _}}
  end

  test "without the option this host's own leases are granted, as before", ctx do
    s = start(ctx)
    assert {:ok, :held} = Scheduler.hold_host(s, "ws", "hot")
    assert {:ok, _} = Scheduler.request(s, req("d1", :delegate))
    assert {:ok, _} = Scheduler.request(s, req("h1", :heavy))
    assert {:ok, [%{own: false}]} = Scheduler.held_hosts(s)
    assert {:ok, %{hosts: hosts}} = Scheduler.view(s)
    assert %{held: "hot", own: false} = Enum.find(hosts, &(&1.host == "ws"))
  end

  test "a wait that ends under the hold names it, at the class's wait and the request's", ctx do
    s = start(ctx, max_wait: @subject_wait)
    assert {:ok, :held} = own(s)

    assert {:queued, _} = Scheduler.request(s, req("d1", :delegate))
    assert_receive {:lease, "d1", {:refused, {{:held, "disk full"}, @now}}}, scaled(5_000)

    assert {:queued, _} = Scheduler.request(s, req("h1", :heavy, wait: 50))
    assert_receive {:lease, "h1", {:refused, {{:held, "disk full"}, @now}}}, scaled(5_000)

    # Under a place key it keeps its place, and an ask under the key takes it.
    assert {:queued, _} = Scheduler.request(s, req("h2", :heavy, wait: 50, place: "k"))

    assert_receive {:lease, "h2", {:refused, {{:held, "disk full"}, @now, %{place: "k"}}}},
                   scaled(5_000)

    assert %{request_id: "h2", kept: 0, taken_by: nil} = row(s, "h2")
    assert {:ok, :released} = Scheduler.release_host(s, "ws")
    assert {:ok, _} = Scheduler.request(s, req("d2", :delegate))
  end

  defp row(s, id), do: Enum.find(Scheduler.leases(s), &(&1.request_id == id))

  test "a second hold that changes the option takes effect for the requests that wait", ctx do
    s = start(ctx)
    assert {:ok, :held} = own(s)
    assert {:queued, _} = Scheduler.request(s, req("d1", :delegate))

    # A hold that does not name the option leaves the first one's row as it is.
    assert {:ok, :already_held} = Scheduler.hold_host(s, "ws", "hot", by: "op")
    assert {:ok, :already_held} = own(s, "again")
    assert {:ok, [%{why: "disk full", own: true, held_by: "app"}]} = Scheduler.held_hosts(s)
    refute_received {:lease, "d1", _}

    assert {:ok, :changed} = Scheduler.hold_host(s, "ws", "hot", own: false, by: "op")
    assert_receive {:lease, "d1", {:ok, _}}
    assert {:ok, [%{why: "hot", own: false, held_by: "op"}]} = Scheduler.held_hosts(s)

    # And back: a request that waited for a free slot waits for the hold from then on.
    assert {:ok, _} = Scheduler.request(s, slot("h1", :heavy))
    assert {:queued, %{barred: nil}} = Scheduler.request(s, slot("h2", :heavy))
    assert {:ok, :changed} = own(s)
    ended(ctx, s, "h1")
    assert_receive {:cue, %{ids: [_]}}
    assert {:ok, %{waiting: [%{id: "h2", why: {:held, "disk full"}}]}} = Scheduler.view(s)
    refute_received {:lease, "h2", _}
  end

  # HostQuiet.tla's HeldTurn: the held run waited past its turn, and holds nothing back.
  test "a held heavy run's turn keeps no landing waiting", ctx do
    s = start(ctx, landing_run: 1)
    assert {:ok, _} = Scheduler.request(s, slot("l1", :landing))
    assert {:queued, _} = Scheduler.request(s, slot("h", :heavy))
    assert {:queued, _} = Scheduler.request(s, slot("l2", :landing))
    assert {:queued, _} = Scheduler.request(s, slot("l3", :landing))
    ended(ctx, s, "l1")
    assert_receive {:lease, "l2", {:ok, _}}

    assert {:ok, :held} = own(s)
    ended(ctx, s, "l2")
    assert_receive {:lease, "l3", {:ok, _}}
    refute_received {:lease, "h", _}
  end

  test "a restart keeps the option, and an older row reads without it", ctx do
    s = start(ctx)
    assert {:ok, :held} = own(s)
    :ok = stop_supervised(:scheduler)
    s = start(ctx)
    assert {:queued, %{barred: {:held, _}}} = Scheduler.request(s, req("d1", :delegate))
    assert {:ok, %{hosts: hosts}} = Scheduler.view(s)
    assert %{held: "disk full", own: true} = Enum.find(hosts, &(&1.host == "ws"))

    # The table as it was before the column.
    db = Path.join(test_dir(), "older.db")

    old =
      "CREATE TABLE host_holds (host TEXT PRIMARY KEY, why TEXT NOT NULL, " <>
        "since INTEGER NOT NULL, end_work INTEGER NOT NULL, held_by TEXT)"

    Store.write(
      db,
      old,
      &Store.query(&1, "INSERT INTO host_holds VALUES ('ws','hot',1,0,'op')", [])
    )

    {:ok, db} = Table.open(db)
    assert [%{host: "ws", why: "hot", own: false}] = Table.held_hosts(db)
  end

  test "the option is a boolean, and only this host has it", ctx do
    s = start(ctx)
    assert {:refused, {:bad, :own}} = Scheduler.hold_host(s, "ws", "x", own: :yes)
    assert {:refused, {:no_own, "box"}} = Scheduler.hold_host(s, "box", "x", own: true)
    assert {:ok, []} = Scheduler.held_hosts(s)
    assert {:ok, :held} = Scheduler.hold_host(s, "box", "x", own: false)
  end
end
