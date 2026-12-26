defmodule CodingAgentFramework.WaitsKindsTest do
  # The framework's own kinds, with readers the test plays (F-888).
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Waits
  alias CodingAgentFramework.Waits.{Kind, Kinds}

  doctest Kind
  doctest Kinds

  @start "Sat Nov 14 09:00:00 2026"

  defp kinds(readers) do
    none = fn _ -> {:unknown, :not_played} end
    none = %{run: none, job: none, started: none, running: none, service: fn _, _, _ -> none end}
    none = Map.put(none, :each, scaled(1_000))
    Kinds.new(Map.merge(none, readers))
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

    # A run whose script a move cut wakes its agent once its results are settled.
    cut = %{state: "ended", line: "ended exit 2", cut_at: 1, job: "run-7", host: "box"}
    cut = Map.merge(cut, %{results: "written", results_text: nil, results_why: nil})

    for {more, says} <- [
          {%{results: nil},
           "A move ended the command that waited for it. Its job: run-7 on box."},
          {%{}, "Its results were written."},
          {%{results_text: "2 of 40 failed"}, "Its results were written: 2 of 40 failed"},
          {%{results_why: "line_break"},
           "Its results were written. The app's line about them is left out: line_break."},
          {%{results: "unwritten", results_why: "timeout", host: nil},
           "Its results were not written: timeout. Its job: run-7."}
        ] do
      read = kinds(%{run: fn _ -> {:ok, Map.merge(cut, more)} end})["run"].read
      assert read.(%{"r" => nil}) == %{"r" => {:ended, "Its end: ended exit 2. " <> says}}
    end

    owed = kinds(%{run: fn _ -> {:ok, %{cut | results: "owed"}} end})["run"]
    assert owed.read.(%{"r" => nil}) == %{"r" => :open}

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

  test "a service is waited on from the start that runs at the ask, each in its own process" do
    test = self()
    since = %{pid: 7, started: @start, log_from: 5}

    look = fn name, until, given ->
      send(test, {:look, name, until, given})

      case {name, until, given} do
        {"db", {:line, _}, %{from: 90}} -> {:ok, {:line, "ready", 96}}
        {"db", {:line, _}, _} -> {:open, Map.put(since, :from, 90)}
        {"db", :exit, _} -> {:open, since}
        {"web", {:port, port}, _} -> {:ok, {:port, port}}
        {"old", _, nil} -> {:open, since}
        {"old", _, _} -> {:ok, :exited}
        {"slow", _, nil} -> {:open, since}
        {"slow", _, _} -> receive(do: (:never -> :ok))
        {name, _, nil} when name != "gone" -> {:refused, {:no_service, name}}
        {"gone", _, nil} -> {:open, since}
        {"gone", _, _} -> {:refused, {:no_service, "gone"}}
      end
    end

    kind = kinds(%{service: look})["service"]
    assert {kind.cues, kind.needs} == {["services"], ["until"]}
    take = &kind.take.(%{"service" => &1, "until" => &2})

    assert take.("web", %{"port" => 80}) == {:ended, "Port 80 listens."}
    assert take.("none", "exit") == {:refused, {:no_service, "none"}}
    assert take.(7, "exit") == {:refused, {:bad, "service"}}

    for bad <- ["end", %{"line" => 1}, %{"line" => "a", "port" => 1}, 5],
        do: assert(take.("db", bad) == {:refused, {:bad, "until"}})

    assert {:ok, line} = take.("db", %{"line" => "ready"})
    [exit, old, slow, gone] = for n <- ~w(db old slow gone), do: elem(take.(n, "exit"), 1)

    assert kind.read.(Map.new([line, exit, old, slow, gone], &{&1, nil})) == %{
             line => {:open, "90"},
             exit => :open,
             old => {:ended, "The service exited."},
             slow => {:unknown, :timeout},
             gone => :gone
           }

    # The start that ran at the ask is what each later look is given, and a line's place.
    given = Map.put(since, :from, nil)
    assert_received {:look, "db", {:line, "ready"}, ^given}
    assert kind.read.(%{line => "90"}) == %{line => {:ended, "Its line: ready"}}
  end

  defmodule Landing do
    @moduledoc false
    # An app's kind: a stack's file holds its state, and the config's options name its folder.
    @behaviour Kind

    @impl true
    def needs, do: []

    @impl true
    def take(%{"landing" => stack}, opts) do
      case says(stack, opts) do
        :open -> {:ok, stack}
        :gone -> {:refused, {:no_stack, stack}}
        ended -> ended
      end
    end

    @impl true
    def read(marks, opts), do: Map.new(marks, fn {stack, _} -> {stack, says(stack, opts)} end)

    defp says(stack, opts) do
      case File.read(Path.join(opts[:dir], stack)) do
        {:ok, "queued"} -> :open
        {:ok, sha} -> {:ended, "Landed as #{sha}."}
        {:error, :enoent} -> :gone
      end
    end
  end

  defmodule Broken do
    @moduledoc false
    @behaviour Kind
    @impl true
    def needs, do: []
    @impl true
    def take(_on, _opts), do: {:ok, "x"}
    @impl true
    def read(_marks, how: :hangs), do: receive(do: (:never -> %{}))
    def read(_marks, how: :raises), do: raise("oops")
  end

  test "an app's kinds hold waits, and a broken one leaves only its own unanswered" do
    dir = test_dir()
    stack = Path.join(dir, "stack-7")
    File.write!(stack, "queued")
    test = self()

    kinds =
      Kind.all(%{
        "landing" => {Landing, dir: dir},
        "hangs" => {Broken, how: :hangs},
        "raises" => {Broken, how: :raises}
      })

    part =
      start_supervised!(
        {Waits,
         db: Path.join(dir, "caf.db"),
         host: "test",
         kinds: kinds,
         interval: 50,
         timeout: scaled(1_000),
         ended: fn _names -> {:ok, []} end,
         tell: fn agent, text, key ->
           send(test, {:tell, agent, text, key})
           {:ok, 1}
         end}
      )

    hold = &Waits.ask(part, "app-main", %{on: %{&1 => &2}, timeout: 3_600_000})
    assert hold.("landing", "stack-1") == {:refused, {:no_stack, "stack-1"}}
    for kind <- ~w(hangs raises), do: assert({:ok, {:held, _}} = hold.(kind, "x"))
    assert {:ok, {:held, %{id: id}}} = hold.("landing", "stack-7")

    # Written aside, so no read finds the file empty.
    File.write!(stack <> ".new", "abc123")
    File.rename!(stack <> ".new", stack)
    key = "wait:test:#{id}"
    assert_receive {:tell, "app-main", text, ^key}, scaled(5_000)
    assert text =~ "ended. Landed as abc123."

    # Asked again once landed, it is ended at once. The broken kinds' waits are still open.
    assert {:ok, {:ended, %{text: "Landed as abc123."}}} = hold.("landing", "stack-7")
    assert {:ok, [%{on: %{"hangs" => "x"}}, %{on: %{"raises" => "x"}}]} = Waits.list(part)
  end
end
