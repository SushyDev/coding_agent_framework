defmodule CodingAgentFramework.JobsCopiesTest do
  # The copy a job runs in, and the numbered copy a run holds.
  # `CodingAgentFramework.JobsSetup` says what is real and what a stand-in,
  # and how a test is named.
  use ExUnit.Case, async: true

  import CodingAgentFramework.JobsSetup
  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Copies, Jobs}

  @subject_cut_timeout 300

  setup {CodingAgentFramework.JobsSetup, :hosts}

  # The place of the numbered copies in these tests (F-923).
  @box %{host: "box", project: "p"}

  test "EndsWritten: an end read late has its copy compared before the row holds it", c do
    task = Task.async(fn -> run(c, "jl", "box", ~w(writewait a.txt job), alone: true) end)
    {:ok, _} = pid(c, 1)
    {:ok, _} = await(fn -> if row(c, "jl").state == "running", do: {:ok, 1} end, scaled(5_000))
    assert %{changed: "owed"} = row(c, "jl")

    stop_supervised!(Jobs)
    Task.shutdown(task, :brutal_kill)
    File.write!(Path.join(c.dir, "fifo"), "4\n")
    {:ok, _} = read_when(Path.join(c.dir, "box/jobs/jl.exit"), "4\n", scaled(5_000))
    jobs = start_supervised!({Jobs, c.opts})

    assert {:ok, %{job: "jl", end: {:exit, 4}}} = late(jobs)
    assert {:ok, %{state: "exited"} = row} = settled_as(jobs, "jl", "exited")
    assert Jobs.changed(row) == {:ok, %{count: 1, paths: ["a.txt"]}}
  end

  test "a job runs in the copy its row names, and its late end is compared and fetched there",
       c do
    opts = [run: "r", alone: true, copy: "+copy-1", fetch: ["n.txt"]]
    assert {:ok, "+copy-1"} = Jobs.hold(c.jobs, "r", @box, [])
    copy = Path.join(c.dir, "box/copies/p/+copy-1/app_alpha")
    task = Task.async(fn -> run(c, "jc", "box", ~w(writewait a.txt job), opts) end)
    {:ok, _} = pid(c, 1)
    {:ok, _} = await(fn -> if row(c, "jc").state == "running", do: {:ok, 1} end, scaled(5_000))
    assert %{name: "w", copy: "+copy-1"} = row(c, "jc")
    # Another job of the worktree, alone, does not find the first one in its own copy.
    assert {:refused, {:copy_busy, "jc"}} = run(c, "jd", "box", ~w(exit 0), opts)
    assert {:ok, %{exit: 0}} = run(c, "je", "box", ~w(exit 0), alone: true)

    stop_supervised!(Jobs)
    Task.shutdown(task, :brutal_kill)
    # What the job is to fetch; the compare leaves it out.
    File.write!(Path.join(copy, "n.txt"), "job\n")
    File.write!(Path.join(c.dir, "fifo"), "0\n")
    {:ok, _} = read_when(Path.join(c.dir, "box/jobs/jc.exit"), "0\n", scaled(5_000))
    jobs = start_supervised!({Jobs, c.opts})

    assert {:ok, %{job: "jc", end: {:exit, 0}}} = late(jobs)
    assert {:ok, %{state: "exited"} = row} = settled_as(jobs, "jc", "exited")
    assert Jobs.changed(row) == {:ok, %{count: 1, paths: ["a.txt"]}}
    assert {:ok, :done} = Jobs.fetch(jobs, "jc", sync_timeout: scaled(5_000))
    assert File.read!(Path.join(c.wt, "n.txt")) == "job\n"
    refute File.exists?(Path.join(c.dir, "box/copies/p/w/app_alpha/n.txt"))
  end

  # F-923, CopyPick.tla. A run `r` of box holds a numbered copy.
  describe "a run holds its numbered copy" do
    defp held(jobs, run), do: Jobs.Holds.get(state_of(jobs).db, run, "box")

    # Waits until the hold of `run` reads `state`, at each settle a cue asks for.
    defp held_as(jobs, run, state) do
      read = fn -> with %{state: ^state} = hold <- held(jobs, run), do: {:ok, hold} end
      await_cued(jobs, fn -> Jobs.cue(jobs, %{topic: :host}) end, read, scaled(10_000))
    end

    test "two runs never get one copy, and a run gets the same one again", c do
      assert {:ok, "+copy-2"} = Jobs.hold(c.jobs, "r", @box, ["+copy-2", "+copy-1"])
      assert {:ok, "+copy-2"} = Jobs.hold(c.jobs, "r", @box, ["+copy-1"])
      assert {:ok, "+copy-1"} = Jobs.hold(c.jobs, "q", @box, ["+copy-2", "+copy-1"])
      assert {:ok, "+copy-3"} = Jobs.hold(c.jobs, "s", @box, ["+copy-2", "+copy-1"])
      assert {:refused, {:not_numbered, "w"}} = Jobs.hold(c.jobs, "t", @box, ["w"])
      assert {:refused, :no_hold} = run(c, "q-1", "box", ~w(exit 0), run: "q", copy: "+copy-2")
      assert %{state: "refused"} = row(c, "q-1")
    end

    test "the store itself refuses a second run in a copy", c do
      {:ok, db} = Jobs.Table.open(Path.join(c.dir, "rule.db"))
      {:ok, "+copy-1"} = Jobs.Holds.take(db, Map.put(@box, :run, "r"), [])

      again =
        "INSERT INTO holds (run, host, project, copy, state, over) " <>
          "VALUES ('q', 'box', 'p', '+copy-1', 'held', 0)"

      assert {:badmatch, {:error, "UNIQUE" <> _}} =
               catch_error(CodingAgentFramework.Store.query(db, again, []))
    end

    test "a released copy is free, once no other process works for its run", c do
      assert {:ok, "+copy-1"} = Jobs.hold(c.jobs, "r", @box, [])
      Task.await(Task.async(fn -> Jobs.release(c.jobs, "r") end), scaled(5_000))
      # This process still works for the run.
      assert {:ok, "+copy-2"} = Jobs.hold(c.jobs, "q", @box, ["+copy-1"])
      :ok = Jobs.release(c.jobs, "r")
      assert {:ok, "+copy-1"} = Jobs.hold(c.jobs, "s", @box, ["+copy-1"])
      assert {:refused, {:hold_ended, "done"}} = Jobs.hold(c.jobs, "r", @box, [])
    end

    test "an end whose caller died is fetched within the bound, from its own copy", c do
      jobs = bounded(c, scaled(60_000))
      c = %{c | jobs: jobs}
      dead_caller(c, ~w(writewait a.txt job))
      assert {:ok, %{state: "exited"}} = settled_as(jobs, "r-1", "exited")
      # The first settle starts the bound, and the second reads it.
      for _ <- 1..2, do: Jobs.cue(jobs, %{topic: :host})
      assert %{state: "held", until: until} = held(jobs, "r")
      assert is_integer(until)

      # Another run gets another copy, and its files are its own.
      assert {:ok, "+copy-2"} = Jobs.hold(jobs, "q", @box, ["+copy-1"])
      other = [run: "q", copy: "+copy-2"]
      assert {:ok, %{exit: 0}} = run(c, "q-1", "box", ~w(write a.txt other), other)

      assert {:ok, :done} = Jobs.fetch(jobs, "r-1", sync_timeout: scaled(5_000))
      assert File.read!(Path.join(c.wt, "a.txt")) == "job\n"
    end

    test "an end not fetched within the bound gives the copy up, and its fetch is refused", c do
      jobs = bounded(c, 1)
      c = %{c | jobs: jobs}
      dead_caller(c, ~w(writewait a.txt job))
      assert {:ok, %{state: "exited"}} = settled_as(jobs, "r-1", "exited")
      assert {:ok, _} = held_as(jobs, "r", "unfetched")

      assert {:ok, "+copy-1"} = Jobs.hold(jobs, "q", @box, ["+copy-1"])
      other = [run: "q", copy: "+copy-1"]
      assert {:ok, %{exit: 0}} = run(c, "q-1", "box", ~w(write a.txt other), other)

      before = File.read!(Path.join(c.wt, "a.txt"))
      assert {:refused, {:hold_ended, "unfetched"}} = Jobs.fetch(jobs, "r-1", [])
      assert File.read!(Path.join(c.wt, "a.txt")) == before
    end

    test "a run that ends with a job on a host not heard keeps its copy until that job's end",
         c do
      jobs = bounded(c, 1)
      c = %{c | jobs: jobs}
      under_way(c, ["wait"])
      File.write!(Path.join(c.dir, "down"), "")
      # The stop reaches no host, so its end is not known: the job is lost, not ended.
      assert {:ok, :asked} = Jobs.cancel(jobs, "r-1")
      :ok = Jobs.release(jobs, "r")
      assert {:ok, _} = held_as(jobs, "r", "lost")
      assert {:ok, "+copy-2"} = Jobs.hold(jobs, "q", @box, ["+copy-1"])

      File.rm!(Path.join(c.dir, "down"))
      assert {:ok, _} = held_as(jobs, "r", "ended")
      assert %{state: "canceled"} = row(c, "r-1")
      assert {:ok, "+copy-1"} = Jobs.hold(jobs, "s", @box, ["+copy-1"])
    end

    test "a run syncs nothing into its copy while an older job of it is open there", c do
      jobs = bounded(c, scaled(60_000))
      c = %{c | jobs: jobs}
      under_way(c, ["wait"])
      again = [run: "r", copy: "+copy-1"]
      File.write!(Path.join(c.wt, "later.txt"), "later\n")
      assert {:refused, {:copy_busy, "r-1"}} = run(c, "r-2", "box", ~w(exit 0), again)
      refute File.exists?(Path.join(c.dir, "box/copies/p/+copy-1/app_alpha/later.txt"))

      File.write!(Path.join(c.dir, "fifo"), "0\n")
      {:ok, _} = read_when(Path.join(c.dir, "box/jobs/r-1.exit"), "0\n", scaled(5_000))
      assert {:ok, %{state: "exited"}} = settled_as(jobs, "r-1", "exited")
      assert {:ok, %{id: "r-1", stale: nil}} = Jobs.result(jobs, "r")
    end

    test "a job that was stopped marks its copy, and one that exits does not", c do
      assert {:ok, "+copy-1"} = Jobs.hold(c.jobs, "r", @box, [])
      assert {:ok, "+copy-2"} = Jobs.hold(c.jobs, "q", @box, ["+copy-1"])
      copies = state_of(c.opts[:copies]).db
      cut = fn copy -> Copies.Table.get(copies, {"box", "p", copy}).trees =~ ~s("cut":true) end
      assert {:ok, %{exit: 3}} = run(c, "q-1", "box", ~w(exit 3), run: "q", copy: "+copy-2")
      refute cut.("+copy-2")

      opts = [run: "r", copy: "+copy-1", timeout: @subject_cut_timeout]
      assert {:unknown, {:timeout, _}} = run(c, "r-1", "box", ["wait"], opts)
      assert cut.("+copy-1")
    end

    test "two runs of one worktree go side by side in two copies, and each keeps its own", c do
      both = [numbered: true, alone: true]
      # Run `q` has its copy already, so it takes no other one, though `+copy-1` is free.
      assert {:ok, "+copy-2"} = Jobs.hold(c.jobs, "q", @box, ["+copy-2"])
      first = Task.async(fn -> run(c, "r-1", "box", ["wait"], [run: "r"] ++ both) end)
      pid(c, 1)
      assert {:ok, %{exit: 0}} = run(c, "s-1", "box", ~w(exit 0), [run: "s"] ++ both)
      assert {:ok, %{exit: 0}} = run(c, "q-1", "box", ~w(exit 0), [run: "q"] ++ both)

      assert [%{copy: "+copy-1"}, %{copy: "+copy-3"}, %{copy: "+copy-2"}] =
               for(id <- ~w(r-1 s-1 q-1), do: row(c, id))

      assert {:ok, :asked} = Jobs.cancel(c.jobs, "r-1")
      Task.await(first, scaled(20_000))
    end

    test "a run takes the free copy that holds its worktree, and none whose turn is not free",
         c do
      other = Path.join(c.dir, "other")
      File.cp_r!(c.wt, other)

      in_copy = fn id, wt ->
        assert {:ok, %{exit: 0}} = run(%{c | wt: wt}, id, "box", ~w(exit 0), numbered: true)
        row(c, id).copy
      end

      ended = fn id ->
        :ok = Jobs.release(c.jobs, id)
        assert {:ok, _} = held_as(c.jobs, id, "done")
      end

      assert "+copy-1" = in_copy.("r-1", c.wt)
      assert "+copy-2" = in_copy.("q-1", other)
      Enum.each(~w(r-1 q-1), ended)

      # Both are free, and the second holds this worktree.
      assert "+copy-2" = in_copy.("q-2", other)
      ended.("q-2")

      for name <- ~w(+copy-1 +copy-2) do
        box = Map.merge(c.opts[:hosts]["box"], %{project: "p", name: name, tree: "app_alpha"})
        assert {:ok, :taken} = Copies.take(c.opts[:copies], box, "somebody")
      end

      assert "+copy-3" = in_copy.("q-3", other)
    end

    test "a run whose hold on the host ended gets no copy there, and nothing is sent", c do
      assert {:ok, "+copy-1"} = Jobs.hold(c.jobs, "r-1", @box, [])
      :ok = Jobs.release(c.jobs, "r-1")
      assert {:ok, _} = held_as(c.jobs, "r-1", "done")

      assert {:refused, {:hold_ended, "done"} = why} =
               run(c, "r-1", "box", ~w(exit 0), numbered: true)

      assert Jobs.refusal_class(why) == :final
      assert %{state: "refused", began: nil} = row(c, "r-1")
      refute File.exists?(Path.join(c.dir, "box/copies/p"))
    end

    # Each reason a placement gives: `Hosts`' find, `Copies`' names, the grant's write and a hold.
    test "every refusal of a placement ends the run, marks its host, or bars the run from it" do
      run = [{:no_checkout, "p"}, {:bad_checkout, "p"}, {:bad_name, "p", ".."}, {:bad_tree, ".."}]

      pair = [
        {:no_facts, "a", ["/etc/caf"]},
        {:no_program, "a", [:dtach]},
        {:no_locale, "a", "C.UTF-8", "ANSI"},
        {:other_locale, "a"},
        {:old_rsync, "a"},
        {:old_git, "a"},
        {:other_netcat, "a"},
        {:no_host, "a"},
        :copy_busy,
        :held
      ]

      unknown = [{:unknown, {:timeout, 5_000}}, {:made_up, "/a/path"}, :made_up, {}, "text"]

      name = &if(is_tuple(&1), do: elem(&1, 0), else: &1)

      for why <- run do
        assert Jobs.refused_by({:placement, why}) == {:run, name.(why)}
        assert Jobs.refusal_class({:placement, why}) == :final
      end

      for why <- pair, do: assert(Jobs.refused_by({:placement, why}) == {:pair, name.(why)})
      for why <- unknown, do: assert(Jobs.refused_by({:placement, why}) == {:pair, :unknown})
      assert Jobs.refused_by({:placement, :host_away}) == {:host, :host_away}
      assert Jobs.refused_by({:start, :not_held}) == {:host, :not_held}

      for why <- [:host_away | pair ++ unknown],
          do: assert(Jobs.refusal_class({:placement, why}) == :wait)
    end

    test "the holds that ended go with the job history", c do
      stop_supervised!(Jobs)
      c = %{c | jobs: start_supervised!({Jobs, c.opts ++ [history_keep: 1]})}

      for n <- 1..3 do
        opts = [numbered: true, history: "k"]
        assert {:ok, %{exit: 0}} = run(c, "r-#{n}", "box", ~w(exit 0), opts)
        :ok = Jobs.release(c.jobs, "r-#{n}")
      end

      assert [nil, %{state: "done"}, %{state: "done"}] =
               for(n <- 1..3, do: held(c.jobs, "r-#{n}"))
    end

    defp bounded(c, bound) do
      stop_supervised!(Jobs)
      start_supervised!({Jobs, c.opts ++ [hold_bound: bound]})
    end

    # Job `r-1` of run `r`, running in its copy, its caller killed.
    defp under_way(c, argv) do
      opts = [run: "r", copy: "+copy-1", fetch: ["a.txt"]]

      {pid, ref} =
        spawn_monitor(fn ->
          {:ok, "+copy-1"} = Jobs.hold(c.jobs, "r", @box, [])
          run(c, "r-1", "box", argv, opts)
        end)

      {:ok, _} = pid(c, 1)
      {:ok, _} = await(fn -> if row(c, "r-1").state == "running", do: {:ok, 1} end, scaled(5_000))
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, _, _, :killed}
    end

    # The same, with the job ended since.
    defp dead_caller(c, argv) do
      under_way(c, argv)
      File.write!(Path.join(c.dir, "fifo"), "0\n")
      {:ok, _} = read_when(Path.join(c.dir, "box/jobs/r-1.exit"), "0\n", scaled(5_000))
    end
  end
end
