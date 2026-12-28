defmodule CodingAgentFramework.Runs.RemotePoolCopyTest do
  # A granted run's copy, its turn and its database on the host.
  # The setup is `RemotePoolSetup`'s. Each test is named for the step or rule of
  # `RemotePlace.tla`'s `PoolSpec` it checks, or of the model it names.
  use ExUnit.Case, async: true

  import CodingAgentFramework.RemotePoolSetup
  import CodingAgentFramework.TestHost, except: [await: 1, await: 2, await: 3]

  alias CodingAgentFramework.{Copies, Jobs, TestHost}

  setup {CodingAgentFramework.RemotePoolSetup, :pool}

  test "a pool run with a database gets its clone on the granted host", c do
    no_beat(c, "a")
    sql = "SELECT current_database() FROM pg_tables WHERE tablename = 'one'"
    command = ~s(: dbsuite; #{program!(:psql)} -X -A -t -c "#{sql}")

    assert {:ok, %{status: 0, output: out}} = wrapped(c, "toolu_d1", command)
    assert out =~ "caf-run: started on b (job run-toolu_d1-1)\n"
    assert out =~ ~r/^caf_[0-9a-f]{8}_job_run-toolu_d1-1$/m
  end

  # F-647: the host side ends 255, as when ssh loses its connection, after a line of output and
  # with no verdict. The end line and the note carry the number, and the tail carries the line.
  # The cut keeps the copy's turn for the step's window. A run that has that copy waits for it
  # within its own wait (F-746), and once that runs out is refused `turn_held` with the run that
  # holds it and the time it is free by. A run that has no copy yet takes another one (F-923).
  test "StatedEnd: a setup side that ends 255 says its status and tail; a rerun names its until",
       c do
    File.write!(Path.join(c.wt, "fail-cut"), "")
    reason = "setup:app_alpha:status_255"
    stated(c, "toolu_f_ssh", "setup", reason, "Connection to b closed", "wait")

    File.rm!(Path.join(c.wt, "fail-cut"))
    job = "run-toolu_f_ssh2-1"
    assert {:ok, "+copy-1"} = has_copy(c, "run-toolu_f_ssh2", "+copy-1")
    asked = System.os_time(:millisecond)

    assert {:ok, %{status: 75, output: out}} =
             wrapped(c, "toolu_f_ssh2", ": suite", "CAF_RUN_WAIT=2")

    assert System.os_time(:millisecond) - asked >= 2_000
    held = ~r/^caf-run: not run \(turn_held by run-toolu_f_ssh-1 until (\S+)\)$/m
    assert [_, until] = Regex.run(held, out)

    assert out =~
             "caf-run: #{job} on b: sync failed (turn_held by run-toolu_f_ssh-1 until #{until}); wait\n"

    # The window is the step's timeout (30 s here) and its lock wait, from the cut step's send.
    {:ok, at, 0} = DateTime.from_iso8601(until)
    assert DateTime.to_unix(at, :millisecond) > asked + 20_000
    refute out =~ "started on"

    assert {:ok, %{status: 0, output: out}} = wrapped(c, "toolu_f_ssh3", ": suite")
    refute out =~ "turn_held"
    assert %{state: "exited", copy: "+copy-2"} = row(c, "run-toolu_f_ssh3-1")
  end

  # F-651, `CopySetup.tla`'s `LoseStatus`: the side's outer shell is killed on the host, and the
  # step goes on to write its marker and print `caf-setup: ran`. ssh ends 255 with that line
  # last. The step is done: the run starts, and the turn goes back, so a rerun at once is not
  # refused `turn_held`. Its marker holds the digest, so its step is skipped.
  test "a setup side whose status is lost after its verdict reads as ran; a rerun is not held",
       c do
    no_beat(c, "a")
    File.write!(Path.join(c.wt, "fail-ssh"), "")

    assert {:ok, %{status: 0, output: out}} = wrapped(c, "toolu_f_lost", ": suite")
    assert File.exists?(Path.join(c.dir, "outer-killed"))
    assert out =~ "caf-run: started on b (job run-toolu_f_lost-1)\n"
    refute out =~ "not run"

    assert {:ok, %{status: 0, output: out}} = wrapped(c, "toolu_f_lost2", ": suite")
    assert out =~ "caf-run: started on b (job run-toolu_f_lost2-1)\n"
    refute out =~ "turn_held"
  end

  # Run `run` picked `copy` on host b before its first job, once the run before it gave it back.
  defp has_copy(c, run, copy) do
    given = fn -> if Enum.all?(holds(c), &(&1.state in ~w(done ended))), do: {:ok, :given} end
    assert {:ok, :given} = TestHost.await(given, scaled(20_000))
    Jobs.hold(c.jobs, run, %{host: "b", project: "p"}, [copy])
  end

  defp holds(c) do
    db = state_of(c.jobs).db
    for r <- Jobs.rows(c.jobs), h = Jobs.Holds.get(db, r.run, r.host), do: h
  end

  # F-746: the turn of a run's own copy that another holds is waited on within the run's wait, on
  # `Copies`' answer when it frees, and the run asks the pool again and runs.
  test "a pool run whose copy's turn is held waits for its release, then runs", c do
    no_beat(c, "a")
    assert {:ok, "+copy-1"} = has_copy(c, "run-toolu_f_turn", "+copy-1")
    where = %{host: "b", project: "p", copy: "+copy-1", kind: "jobs", name: "hold", run: "hold"}
    {:ok, ctx} = Copies.Held.context(%{hosts: c.on, copies: c.copies}, where, 5_000)
    assert {:ok, :taken} = Copies.take(c.copies, ctx.copy, "hold")
    t = Task.async(fn -> wrapped(c, "toolu_f_turn", ": suite") end)
    waiting = fn -> if state_of(c.copies).waiters != %{}, do: {:ok, :waiting} end
    assert {:ok, :waiting} = TestHost.await(waiting, scaled(20_000))
    assert {:ok, :given} = Copies.give_back(c.copies, ctx.copy, "hold")

    assert {:ok, %{status: 0, output: out}} = Task.await(t, scaled(60_000))
    assert out =~ "caf-run: run-toolu_f_turn-1 on b: sync failed (turn_held by hold); wait\n"
    assert out =~ "caf-run: run-toolu_f_turn-1 turn free; asking the pool again\n"
    assert out =~ "caf-run: started on b (job run-toolu_f_turn-2)\n"
  end

  # F-1000, `Copy.tla`'s `sideExit`: the sync's reset ended on the host with its own status (the
  # tree's folder is a file there), so its host side has exited and holds no lock. The turn
  # goes back with the job's end: the run's next job runs at once, never `turn_held`.
  test "F-1000: a sync whose host side ended with its own status gives the turn back", c do
    group = Path.join([c.dir, "b", "copies", "p", "+copy-1"])
    File.mkdir_p!(group)
    File.write!(Path.join(group, "app_alpha"), "")
    stated(c, "toolu_f_known", "sync", "sync:git_reset", "app_alpha")
    File.rm!(Path.join(group, "app_alpha"))

    assert {:ok, "+copy-1"} = has_copy(c, "run-toolu_f_known2", "+copy-1")
    assert {:ok, %{status: 0, output: out}} = wrapped(c, "toolu_f_known2", ": suite")
    assert out =~ "caf-run: started on b (job run-toolu_f_known2-1)\n"
    refute out =~ "turn_held"
  end
end
