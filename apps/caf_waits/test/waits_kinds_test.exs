defmodule CodingAgentFramework.WaitsKindsTest do
  # The framework's own kinds, with readers the test plays (F-888).
  use ExUnit.Case, async: true

  alias CodingAgentFramework.Waits.Kinds

  doctest Kinds

  @start "Sat Nov 14 09:00:00 2026"

  defp kinds(readers) do
    none = fn _ -> {:unknown, :not_played} end
    Kinds.new(Map.merge(%{run: none, job: none, started: none, running: none}, readers))
  end

  test "a run is open while queued or sent, and each end says its line" do
    rows = %{
      "r1" => {:ok, %{state: "queued", line: nil}},
      "r2" => {:ok, %{state: "sent", line: nil}},
      "r3" => {:ok, %{state: "ended", line: "ended exit 2 fetch done"}},
      "r4" => {:ok, %{state: "lost", line: "ended unknown lost"}},
      "r5" => {:unknown, {:exit, :timeout}}
    }

    kind = kinds(%{run: &Map.get(rows, &1, {:refused, {:no_run, &1}})})["run"]
    assert kind.cues == ["runs"]

    assert kind.read.(Map.new(~w(r1 r2 r3 r4 r5 r6), &{&1, nil})) == %{
             "r1" => :open,
             "r2" => :open,
             "r3" => {:ended, "Its end: ended exit 2 fetch done."},
             "r4" => {:ended, "Its end: ended unknown lost."},
             "r5" => {:unknown, {:exit, :timeout}},
             "r6" => :gone
           }

    assert kind.take.(%{"run" => "r2"}) == {:ok, "r2"}
    assert kind.take.(%{"run" => "r3"}) == {:ended, "Its end: ended exit 2 fetch done."}
    # At the ask, no such run is a refusal: nothing was ever waited on.
    assert kind.take.(%{"run" => "r6"}) == {:refused, {:no_run, "r6"}}
    assert kind.take.(%{"run" => "r5"}) == {:unknown, {:exit, :timeout}}
    for bad <- [7, "", nil], do: assert(kind.take.(%{"run" => bad}) == {:refused, {:bad, "run"}})
  end

  test "a job is open until its row has a reason, which its end says with exit and log" do
    row = %{reason: nil, exit: nil, log: "/j/1.log", host: "box"}

    rows = %{
      "j1" => row,
      "j2" => %{row | reason: "failed", exit: 2},
      "j3" => %{row | reason: "not_run", log: nil}
    }

    kind = kinds(%{job: &{:ok, rows[&1]}})["job"]

    assert kind.read.(Map.new(rows, fn {id, _} -> {id, nil} end)) == %{
             "j1" => :open,
             "j2" => {:ended, "Its end: failed, exit 2. Its log on box: /j/1.log"},
             "j3" => {:ended, "Its end: not_run."}
           }
  end

  test "a pid is waited on by its start time, all in one read" do
    test = self()
    states = %{7 => :live, 8 => :gone, 9 => :replaced, 10 => :unknown}

    running = fn procs ->
      send(test, {:ps, Enum.sort(procs)})
      Map.new(procs, fn {pid, _} = proc -> {proc, states[pid]} end)
    end

    started = &Map.get(%{7 => {:ok, @start}, 10 => :unknown}, &1, :gone)
    kind = kinds(%{started: started, running: running})["pid"]
    assert kind.take.(%{"pid" => 7}) == {:ok, "7 #{@start}"}
    assert kind.take.(%{"pid" => 8}) == {:refused, {:no_process, 8}}
    assert kind.take.(%{"pid" => 10}) == {:unknown, :ps}
    for bad <- ["7", 1, -7], do: assert(kind.take.(%{"pid" => bad}) == {:refused, {:bad, "pid"}})

    ended = {:ended, "Its exit code is not known."}

    assert kind.read.(for pid <- 7..10, into: %{}, do: {"#{pid} #{@start}", nil}) == %{
             "7 #{@start}" => :open,
             "8 #{@start}" => ended,
             "9 #{@start}" => ended,
             "10 #{@start}" => {:unknown, :ps}
           }

    assert_received {:ps, [{7, @start}, {8, @start}, {9, @start}, {10, @start}]}
    refute_received {:ps, _}
  end
end
