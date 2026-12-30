defmodule CodingAgentFramework.Runs.ElsewhereTest do
  # The log and the end of a run that the pool gave another host than its wrapper's. The rules are
  # those of `HostLog.tla`'s header.
  use ExUnit.Case, async: true

  # A run that is asked for again is logged.
  @moduletag :capture_log

  import CodingAgentFramework.ElsewhereSetup
  import CodingAgentFramework.TestHost
  import CodingAgentFramework.TestLog

  alias CodingAgentFramework.{Jobs, Scheduler}
  alias CodingAgentFramework.Runs.{Follow, HostAsker, HostRuns, RunLog}

  @subject_late late()

  setup {CodingAgentFramework.ElsewhereSetup, :elsewhere}

  test "a run works on the agent's own files on another host, and its log and its end come back",
       c do
    ask(c, "r1", "cat a.txt; echo two; exit 3")
    asker!(c)
    job = started(c, "r1")
    body = ended(c, "r1")
    assert %{"job" => ^job, "host" => "a", "gap" => nil, "size" => 12} = body
    assert body["line"] =~ "3"
    assert log(c, "r1", job) == "changed\ntwo\n"
    assert git(c.repo, ["status", "--porcelain"]) == ""
  end

  @subject_timeout 2_000

  test "a run has the timeout and the data that its caller gave, and each order names them", c do
    # Its end never comes by itself.
    ask(c, "r1", held(c), %{"timeout" => @subject_timeout, "data" => "suite 7"})
    asker!(c)
    assert %{"line" => "ended timeout 2 " <> _, "keeps" => ["timeout", "data"]} = ended(c, "r1")
    assert {:ok, %{data: "suite 7"}} = Follow.row(c.follow, "run-r1")
  end

  # Rule 2.
  test "an instance that starts again copies on from the file's length, and the job ran once",
       c do
    ask(c, "r1", held(c))
    asker!(c)
    job = started(c, "r1")
    logged(c, "r1", job, "changed\n")

    stop_supervised!(:asker)
    go(c)
    asker!(c)
    assert %{"job" => ^job, "size" => 12, "gap" => nil} = ended(c, "r1")
    assert log(c, "r1", job) == "changed\ntwo\n"
  end

  # Rule 5, and OnlyOver.
  test "a link that is down ends neither the job nor the run, however long", c do
    ask(c, "r1", held(c))
    asker!(c)
    job = started(c, "r1")
    logged(c, "r1", job, "changed\n")
    set(c, :link, false)
    go(c)
    assert {:ok, %{state: "ended"}} = Follow.wait(c.follow, "run-r1", scaled(30_000))
    refute_receive {:order, %{"line" => "ended" <> _}}, 3 * @subject_late

    set(c, :link, true)
    assert %{"size" => 12, "gap" => nil} = body = ended(c, "r1")
    assert body["line"] =~ "3"
    assert log(c, "r1", job) == "changed\ntwo\n"
  end

  # Rule 3.
  test "a file that is gone ends the run with a word of the gap", c do
    ask(c, "r1", held(c))
    asker!(c)
    job = started(c, "r1")
    logged(c, "r1", job, "changed\n")
    :ok = RunLog.remove(c.logs, "r1")
    go(c)
    assert %{"gap" => "cut", "size" => 0} = ended(c, "r1")
  end

  test "a host that refuses the log ends the run with a word of the gap, and why is logged once",
       c do
    {:ok, log} = c.asker[:away].log.("mac")
    {_, log} = pop_in(log.programs.paths[:cat])
    away = %{c.asker[:away] | log: fn "mac" -> {:ok, log} end}

    said =
      capture_log(fn ->
        ask(c, "refuses", "cat a.txt")
        start_supervised!({HostAsker, Keyword.put(c.asker, :away, away)}, id: :asker)
        assert %{"gap" => "cut", "size" => 0} = ended(c, "refuses")
      end)

    assert [line] = for(l <- String.split(said, "\n"), l =~ "the log of run refuses", do: l)
    assert line =~ "mac refuses"
    assert line =~ "{:no_program, [:cat]}"
  end

  # Rule 8, with JobGoes.
  test "the job of a wrapper that is gone is ended, also when the instance was down then", c do
    ask(c, "r1", held(c))
    asker!(c)
    started(c, "r1")
    stop_supervised!(:asker)
    fact(c, "run_over", "r1")
    asker!(c)

    assert {:ok, %{state: "ended"}} = Follow.wait(c.follow, "run-r1", scaled(45_000))
    refute File.exists?(Path.join(c.dir, "go"))
    refute_received {:order, %{"line" => "ended" <> _}}
    over(c, "r1")

    # The other host's lease goes once the job reads ended there.
    assert {:ok, _} =
             await(fn ->
               if open(c) == [], do: {:ok, :free}, else: :not_yet
             end)
  end

  # RunOwner.tla. The third is of a node of an older build.
  test "only a name that the node proved owns its run here", c do
    for {run, said} <- [
          {"r1", %{"owner" => "proven"}},
          {"r2", %{"owner" => "typed"}},
          {"r3", %{}}
        ],
        do: ask(c, run, held(c), said)

    asker!(c)

    all? = fn ->
      {:ok, %{open: rows}} = Follow.open_runs(c.follow)
      if length(rows) == 3, do: {:ok, Map.new(rows, &{&1.id, &1.owner})}, else: {:not_yet, rows}
    end

    assert {:ok, owners} = await(all?)
    assert owners == %{"run-r1" => "app-fix", "run-r2" => "-", "run-r3" => "-"}
  end

  # HostLog.tla's CancelFirst: the ask ends before the cancel, so no job starts after it.
  test "a stop while the run waits for the pool ends its ask, and no job comes later", c do
    set(c, :on, [])
    ask(c, "r1", held(c))
    asker = asker!(c)

    waits? = fn ->
      {:ok, view} = Scheduler.view(c.scheduler)
      if view.waiting == [], do: :not_yet, else: {:ok, :waits}
    end

    assert {:ok, _} = await(waits?)
    fact(c, "run_over", "r1")
    HostAsker.cue(asker)
    over(c, "r1")
    set(c, :on, ["mac", "a"])
    # The next run starts, so the pool gave what it had to give.
    ask(c, "r2", held(c))
    HostAsker.cue(asker)
    started(c, "r2")
    assert Enum.all?(Jobs.of_run(c.jobs, "run-r1"), &(&1.state in ~w(interrupted refused)))
    # Only an order that names a job has the key.
    refute_received {:order, %{"run" => "r1", "job" => _}}
  end

  test "a host that a person removed has its runs' jobs ended", c do
    ask(c, "r1", held(c))
    asker = asker!(c)
    started(c, "r1")
    Agent.get(c.link, &HostRuns.removed(&1, "mac"))
    HostAsker.cue(asker)
    assert {:ok, %{state: "ended"}} = Follow.wait(c.follow, "run-r1", scaled(45_000))
  end

  test "the start removes what an append left, and no other file", c do
    File.mkdir_p!(c.out)
    left = Path.join(c.out, String.duplicate("0A", 32))
    others = [Path.join(c.out, "notes"), Path.join(c.out, String.duplicate("0A", 33))]
    for path <- [left | others], do: File.write!(path, "text")
    asker!(c)
    refute File.exists?(left)
    assert Enum.all?(others, &File.exists?/1)
  end
end
