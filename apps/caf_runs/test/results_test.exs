defmodule CodingAgentFramework.Runs.ResultsTest do
  # F-888, `ScriptCut.tla`'s owed results, on a real `Runs.Follow` and a job's log that the test
  # plays. `remote_follow_cut_test.exs` has them on a real job.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Runs.{Follow, Results, Table}

  doctest Results

  # F-978: a release that is gone back to follows a run whose spec has a later build's option.
  test "a spec with an option this VM never saw is read, its other options too" do
    {bytes, _name} = unseen(%{opts: [later: 1, fetch: ["out.json"]]}, :later)
    text = Base.encode64(bytes)
    assert [{_, 1}, {:fetch, ["out.json"]}] = Table.spec(text).opts
    row = %{id: "run-7", line: "ended exit 0 fetch done", data: nil, spec: text}
    assert Results.run(row).fetched == ["out.json"]
  end

  @caller "41 x"

  defmodule EndedJobs do
    # `Jobs` for one run with these jobs, the first of them ended.
    @moduledoc false
    use GenServer

    def start_link(jobs), do: GenServer.start_link(__MODULE__, jobs)

    @impl true
    def init(jobs), do: {:ok, jobs}

    @impl true
    def handle_call({:of_run, _}, _from, jobs), do: {:reply, jobs, jobs}
    def handle_call({:result, _}, _from, jobs), do: {:reply, {:ok, hd(jobs)}, jobs}
    def handle_call(_other, _from, jobs), do: {:reply, {:unknown, :stand_in}, jobs}
  end

  setup do
    dir = test_dir()
    me = self()

    follow = [
      dir: Path.join(dir, "follow"),
      # Never asked: no row is open once its test reads it.
      jobs: me,
      interval: 60_000,
      owes: 60_000,
      tell: fn told -> with({:told, _} <- send(me, {:told, told}), do: :ok) end,
      notify: &send(me, {:cue, &1})
    ]

    %{dir: dir, follow: follow}
  end

  defp follow(c, more \\ []),
    do: start_supervised!({Follow, Keyword.merge(c.follow, more)}, id: make_ref())

  # The part, cued as `Cues` does it: with each cue the follow writes.
  defp results(c, follow, results, more \\ []) do
    opts = [follow: follow, dir: Path.join(c.dir, "results"), results: results, log: &log/2]
    start_supervised!({Results, Keyword.merge(opts, [interval: 60_000] ++ more)}, id: make_ref())
  end

  # A log of three pieces.
  defp log("run-1", 0), do: {:ok, %{text: "one\n", next: 4}}
  defp log("run-1", 4), do: {:ok, %{text: "two\n", next: 8}}
  defp log("run-1", 8), do: {:ok, %{text: "", next: 8}}

  # A run sent, with `--data` unless `data` is nil.
  defp sent(follow, data \\ "suite 7") do
    run = %{id: "run-1", agent: "fix-1", key: nil, class: :heavy, command: "mix test"}
    spec = %{where: %{host: "box"}, worktree: "/w", argv: ["x"], opts: [fetch: ["out.json"]]}
    {:ok, _} = Follow.ask(follow, Map.merge(run, %{caller: @caller, data: data}))
    :ok = Follow.job(follow, "run-1", "run-1", spec)
    :ok = Follow.sent(follow, "run-1", "run-1", 1)
  end

  defp ended(follow), do: Follow.ended(follow, "run-1", "ended", "ended exit 2 fetch done")

  defp row(follow) do
    {:ok, row} = Follow.row(follow, "run-1")
    row
  end

  # The row once its results are no longer owed, read again at each cue of the follow.
  defp settled(follow) do
    case row(follow) do
      %{results: "owed"} ->
        assert_receive {:cue, %{topic: "runs"}}, scaled(10_000)
        settled(follow)

      row ->
        row
    end
  end

  # A cut run's row, once `answer` was called for it.
  defp settle(c, answer, more) do
    follow = follow(c, more)
    sent(follow)
    :ok = Follow.mark_cut(follow, [@caller])
    :ok = ended(follow)
    results(c, follow, answer)
    settled(follow)
  end

  test "the app is given a cut run's end, data and whole log, and its line is kept", c do
    me = self()
    follow = follow(c)

    part =
      results(c, follow, fn run ->
        {:ok, path} = run.log
        send(me, {:results, run, File.read!(path)})
        {:ok, "2 of 40 tests failed"}
      end)

    sent(follow)
    :ok = Follow.mark_cut(follow, [@caller])
    assert %{state: "sent", results: nil} = row(follow)
    :ok = ended(follow)
    assert %{results: "owed", results_by: by} = row(follow)
    assert_in_delta by, System.os_time(:millisecond) + 60_000, 30_000

    Results.cue(part, %{topic: "runs"})
    assert_receive {:results, run, "one\ntwo\n"}, scaled(10_000)
    assert %{id: "run-1", exit: 2, fetched: ["out.json"], data: "suite 7"} = run

    assert %{results: "written", results_text: "2 of 40 tests failed", results_why: nil} =
             settled(follow)

    assert File.ls!(Path.join(c.dir, "results")) == []

    # The held wait tells the end, so the follow does not, and never tries again.
    assert %{told: 1} = row(follow)
    refute_received {:told, _}

    # One answer is all: a later one changes nothing.
    assert Follow.results(follow, "run-1", {:unwritten, "late"}) == {:refused, :not_owed}
  end

  # A cut run whose job, `run-1`, was lost after the mark and asked again as `run-1-2`, which waits
  # in the queue. One that waits there first is not marked (F-924).
  defp asked_again(follow) do
    sent(follow)
    :ok = Follow.mark_cut(follow, [@caller])
    spec = %{where: %{}, worktree: "/w", argv: ["x"], opts: []}
    :ok = Follow.job(follow, "run-1", "run-1-2", spec)
    assert %{state: "sent", job: "run-1-2"} = row(follow)
  end

  # The log of `run-1`: `log/2` has none of another job.
  defp its_log(run) do
    {:ok, path} = run.log
    {:ok, File.read!(path) |> String.replace("\n", " ")}
  end

  test "a cut run that goes back to its lost job gives the app that job's log", c do
    follow = follow(c)
    asked_again(follow)
    :ok = Follow.sent(follow, "run-1", "run-1", 1)
    :ok = ended(follow)
    results(c, follow, &its_log/1)
    assert %{job: "run-1", results_text: "one two ", results_why: nil} = settled(follow)
  end

  test "so does one whose stream was cut first: the follow finds the lost job's end", c do
    row = %{lease: 1, host: "box", stale: nil, code: nil}
    lost = Map.merge(row, %{id: "run-1", state: "exited", code: 2, began: 1})
    asked = Map.merge(row, %{id: "run-1-2", state: "interrupted", began: nil})
    jobs = start_supervised!({EndedJobs, [lost, asked]})
    follow = follow(c, jobs: jobs)
    asked_again(follow)
    Follow.check(follow)
    assert %{job: "run-1", line: "ended exit 2" <> _} = at_end(follow)

    # Started once the results are owed, as it reads them then and gets no cue here.
    results(c, follow, &its_log/1)
    assert %{results_text: "one two ", results_why: nil} = settled(follow)
  end

  # The row once the follow read the run's end, read again at each cue of the follow.
  defp at_end(follow) do
    with %{state: "sent"} <- row(follow) do
      assert_receive {:cue, %{topic: "runs"}}, scaled(10_000)
      at_end(follow)
    end
  end

  test "a run that ended before the mark is not marked, and owes nothing", c do
    follow = follow(c)
    sent(follow)
    :ok = ended(follow)
    assert_received {:told, %{what: :ended}}
    assert Follow.mark_cut(follow, [@caller]) == {:refused, {:ended, ["run-1"]}}
    assert %{results: nil, cut_at: nil} = row(follow)
    assert Follow.owed(follow) == {:ok, []}
  end

  test "nothing is owed without data, without a cut, or for an app that writes none", c do
    for {data, cut?, owes} <- [{nil, true, 60_000}, {"d", false, 60_000}, {"d", true, nil}] do
      follow = follow(c, dir: test_dir(), owes: owes)
      sent(follow, data)
      if cut?, do: :ok = Follow.mark_cut(follow, [@caller])
      :ok = ended(follow)
      assert %{state: "ended", results: nil, results_by: nil} = row(follow)
      assert Follow.owed(follow) == {:ok, []}
    end
  end

  @tag :capture_log
  test "each other answer says why, and a line out of shape is left out", c do
    for {answer, results, text, why} <- [
          {fn _ -> :ok end, "written", nil, nil},
          {fn _ -> {:ok, String.duplicate("é", 250)} end, "written", String.duplicate("é", 250),
           nil},
          {fn _ -> {:ok, String.duplicate("a", 501)} end, "written", nil, "line_too_long"},
          {fn _ -> {:ok, "a\nb"} end, "written", nil, "line_break"},
          {fn _ -> {:ok, <<"a", 255>>} end, "written", nil, "not_text"},
          {fn _ -> {:unknown, <<"a", 255>>} end, "unwritten", nil, "not_text"},
          {fn _ -> {:unknown, "disk\nfull"} end, "unwritten", nil, "disk full"},
          {fn _ -> {:unknown, {:enoent, "/x"}} end, "unwritten", nil, "enoent"},
          {fn _ -> :done end, "unwritten", nil, "bad_answer"},
          {fn _ -> raise "no" end, "unwritten", nil, "raised"},
          {nil, "unwritten", nil, "no_callback"}
        ] do
      row = settle(c, answer, dir: test_dir())
      assert %{results: ^results, results_text: ^text, results_why: ^why} = row
    end
  end

  test "a log that cannot be read is said to the app, which is still called", c do
    me = self()
    follow = follow(c)
    sent(follow)
    :ok = Follow.mark_cut(follow, [@caller])
    :ok = ended(follow)
    answer = fn run -> with({:run, _} <- send(me, {:run, run}), do: :ok) end
    results(c, follow, answer, log: fn _job, _offset -> {:unknown, :unreachable} end)
    assert_receive {:run, %{log: {:unknown, :unreachable}, exit: 2}}, scaled(10_000)
    assert %{results: "written"} = settled(follow)
  end

  test "a log over its bound is not kept, and the app is still called", c do
    me = self()
    follow = follow(c)
    sent(follow)
    :ok = Follow.mark_cut(follow, [@caller])
    :ok = ended(follow)
    dir = Path.join(c.dir, "results")

    answer = fn run ->
      send(me, {:run, run.log, File.ls!(dir)})
      :ok
    end

    # Its first piece has 4 bytes, and the second goes over.
    results(c, follow, answer, log_max: 7)
    assert_receive {:run, {:unknown, :too_large}, []}, scaled(10_000)
    assert %{results: "written"} = settled(follow)
  end

  # The deadline runs from the run's end, so it must leave the time to start the part.
  test "an answer that does not come by the deadline is ended", c do
    me = self()

    hang = fn _ ->
      send(me, {:hangs, self()})
      Process.sleep(:infinity)
    end

    row = settle(c, hang, owes: scaled(2_000))
    assert %{results: "unwritten", results_why: "timeout"} = row
    assert_received {:hangs, pid}
    refute Process.alive?(pid)
  end

  test "a restart calls again until the same deadline, and ends the call of before", c do
    me = self()
    follow = follow(c)
    sent(follow)
    :ok = Follow.mark_cut(follow, [@caller])
    :ok = ended(follow)
    %{results_by: by} = row(follow)

    hang = fn _ ->
      send(me, {:hangs, self()})
      Process.sleep(:infinity)
    end

    opts = [follow: follow, dir: Path.join(c.dir, "results"), results: hang, log: &log/2]
    start_supervised!({Results, opts}, id: :first)
    assert_receive {:hangs, pid}, scaled(10_000)
    watch = Process.monitor(pid)
    :ok = stop_supervised(:first)
    assert_receive {:DOWN, ^watch, :process, _, _}, scaled(10_000)
    assert %{results: "owed", results_by: ^by} = row(follow)

    results(c, follow, fn _ -> :ok end)
    assert %{results: "written", results_by: ^by} = settled(follow)
  end

  test "a deadline passed while the framework was down calls nothing", c do
    me = self()
    follow = follow(c, owes: 1)
    sent(follow)
    :ok = Follow.mark_cut(follow, [@caller])
    :ok = ended(follow)
    %{results_by: by} = row(follow)
    {:ok, _} = await(fn -> passed(by) end, scaled(5_000))
    results(c, follow, fn _ -> send(me, :called) end)
    assert %{results: "unwritten", results_why: "timeout"} = settled(follow)
    refute_received :called
  end

  defp passed(by) do
    now = System.os_time(:millisecond)
    if now > by, do: {:ok, now}, else: {:waiting, now}
  end
end
