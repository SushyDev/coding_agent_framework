defmodule CodingAgentFramework.Runs.RemotePoolTest do
  # Where the pool sends a run, heavy or light, and what a run of it holds.
  # The setup is `RemotePoolSetup`'s. Each test is named for the step or rule of
  # `RemotePlace.tla`'s `PoolSpec` it checks, or of the model it names.
  use ExUnit.Case, async: true

  import CodingAgentFramework.RemotePoolSetup
  import CodingAgentFramework.TestHost, except: [await: 1, await: 2, await: 3]

  alias CodingAgentFramework.{Jobs, Runs, Scheduler, Shell}

  setup {CodingAgentFramework.RemotePoolSetup, :pool}

  # F-894: a light run, asked for by its entry's name as a caller types it.
  defp light(c, id, options, command) do
    line = "'#{Runs.wrapper(c.runs)}' #{options} light #{id} fix-1 -- '#{command}'"

    {:ok, r} =
      Shell.run(host(), program!(:sh), ["-c", "cd '#{c.wt}' && #{line}"], timeout: scaled(90_000))

    {r.status, r.output}
  end

  test "a light run goes to a pool host, and its entry's history keeps its time", c do
    beat(c, "b", free_cores: 8)
    {status, out} = light(c, "toolu_s1", "--as light --pool", ~s(: light; echo "on $PWD"; exit 3))
    assert status == 3
    assert out =~ "caf-run: started on b (job run-toolu_s1-1)\n"
    assert out =~ "on #{c.dir}/b/"
    assert [%{host: "b"}] = Jobs.history(c.jobs, "light")
  end

  test "LightSaysChange: a light run that writes a synced file exits 73, the worktree's as it was",
       c do
    {status, out} =
      light(c, "toolu_s2", "--as light --pool", ": light; echo x > migrations/001.sql")

    assert status == 73
    assert out =~ "migrations/001.sql"
    assert out =~ "the command ended 0; a light run may change no file"
    assert File.read!(Path.join(c.wt, "migrations/001.sql")) =~ "CREATE TABLE"
  end

  test "Here: with no host free a light run says why, runs in the worktree and holds no lease",
       c do
    no_beat(c, "a")
    beat(c, "b", free_cores: 0)
    {status, out} = light(c, "toolu_s3", "--as light --pool", ~s(: light; echo "on $PWD"))
    assert status == 0
    assert out =~ "caf-run: no host takes it now: a no beat; b full; running here\n"
    assert out =~ "on #{c.wt}\n"
    assert %{state: "refused"} = row(c, "run-toolu_s3-1")
    assert %{outcome: "refused"} = lease(c, "job:run-toolu_s3-1")
  end

  test "a light run without --pool runs here, with no job and no lease", c do
    {status, out} = light(c, "toolu_s4", "--as local", ~s(: local; echo "on $PWD"))
    assert {status, out} == {0, "on #{c.wt}\n"}
    assert Jobs.rows(c.jobs) == []
  end

  test "a light run with no --timeout ends at its entry's, on the host", c do
    {status, out} = light(c, "toolu_s9", "--as short --pool", ": short; #{program!(:sleep)} 60")
    assert {status, out =~ "started on"} == {124, true}
  end

  test "a light run its entry does not allow is not run", c do
    for {id, options, command, why} <- [
          {"toolu_s5", "--as nothing --pool", ": light", "unlisted"},
          {"toolu_s6", "--as light --pool", "touch ran; : light", "unlisted"},
          {"toolu_s7", "--as local --pool", ": local; touch ran", "bad_pool"},
          {"toolu_s8", "--as light --pool --timeout 61", ": light; touch ran", "bad_timeout"}
        ] do
      {status, out} = light(c, id, options, command)
      assert {status, out =~ why} == {75, true}, "#{id}: #{status} #{out}"
    end

    refute File.exists?(Path.join(c.wt, "ran"))
    assert Jobs.rows(c.jobs) == []
  end

  # F-623, `Pool.tla`'s `WsUnitsOwn`: the plug asks with the app's `pool_units:`, not its
  # `units:` (the workstation's one slot here), so a run granted host a holds no unit of the
  # workstation's, and a local heavy run takes its one slot while the pool run runs.
  test "WsUnitsOwn: a pool run granted a remote member leaves the workstation's slot free", c do
    beat(c, "a", free_cores: 8)
    t = Task.async(fn -> wrapped(c, "toolu_u1", waits_on_a(c, "suite")) end)

    assert {:ok, _} = await_row(c, "run-toolu_u1-1", &(&1.state == "running"))
    assert %{host: "a", lease: fence} = row(c, "run-toolu_u1-1")

    assert %{host: "a", units: units} =
             Enum.find(Scheduler.leases(c.scheduler), &(&1.id == fence))

    assert units == %{}

    local = %{id: "l1", class: :heavy, module: "m", units: %{"slot" => 1}, holder: {"job", "l1"}}
    assert {:ok, %{units: %{"slot" => 1}}} = Scheduler.request(c.scheduler, local)

    File.write!(Path.join(c.dir, "go"), "")
    assert {:ok, %{status: 0, output: out}} = Task.await(t, scaled(60_000))
    assert out =~ "on #{c.dir}/a/"
  end

  test "PoolGrant, Place: an unpinned run goes to the host the ranking puts first, and the wrapper gets its end",
       c do
    beat(c, "b", free_cores: 8)

    assert {:ok, %{status: 0, output: out}} = wrapped(c, "toolu_p1", ": suite; echo \"on $PWD\"")
    assert out =~ "caf-run: started on b (job run-toolu_p1-1)\n"
    assert out =~ "on #{c.dir}/b/"
    assert %{host: "b", state: "exited", run: "run-toolu_p1"} = row(c, "run-toolu_p1-1")
    assert {:ok, %{id: "run-toolu_p1-1"}} = Jobs.result(c.jobs, "run-toolu_p1")
    # F-369's new-1: a pool run is a job wherever it goes, so its time is kept.
    assert [%{host: "b", job: "run-toolu_p1-1", ended: "exited"}] = Jobs.history(c.jobs, "suite")
  end

  # F-923: the runs' asks name no copy, so the grant looks at the host's room alone.
  test "two pool runs of one worktree and commit run on one host at once, in two copies", c do
    no_beat(c, "b")
    beat(c, "a", free_cores: 8)

    runs =
      for id <- ~w(toolu_w1 toolu_w2),
          do: Task.async(fn -> wrapped(c, id, waits_on_a(c, "suite")) end)

    for id <- ~w(run-toolu_w1-1 run-toolu_w2-1),
        do: assert({:ok, _} = await_row(c, id, &(&1.state == "running")))

    assert ["+copy-1", "+copy-2"] =
             for(id <- ~w(run-toolu_w1-1 run-toolu_w2-1), do: row(c, id).copy) |> Enum.sort()

    File.write!(Path.join(c.dir, "go"), "")
    for run <- runs, do: assert({:ok, %{status: 0}} = Task.await(run, scaled(60_000)))
  end

  test "an entry with a host keeps its path; the pool's entry rules", c do
    pre = Runs.pre_tool_use(c.runs, nil)
    event = %{agent: "fix-1", tool_name: "Bash", tool_use_id: "toolu_h1"}
    line = &pre.(Map.put(event, :tool_input, %{"command" => &1}))
    assert {:allow, updated_input: %{"command" => pinned}} = line.(": pinned")
    assert pinned =~ "--host 'a' heavy"
    refute pinned =~ "--pool"
    assert {:allow, updated_input: %{"command" => pooled}} = line.(": suite")
    assert pooled =~ "--pool heavy"

    # A wrapper's `--pool` for a command the list does not send to the pool is refused.
    wrapper = Runs.wrapper(c.runs)
    sh = "cd '#{c.wt}' && '#{wrapper}' --pool heavy toolu_h2 fix-1 -- ': pinned'"

    assert {:ok, %{status: 75, output: out}} =
             Shell.run(host(), program!(:sh), ["-c", sh], timeout: scaled(30_000))

    assert out =~ "caf-run: not run (bad_pool)\n"

    for {entry, reason} <- [
          {%{pool: true, host: "a"}, :pool_and_host},
          {%{pool: "yes"}, :pool},
          {%{db: %{template: ["m"], migrate: ["/bin/true"]}}, :db},
          {%{pool: true, db: %{template: ["/abs"], migrate: ["/bin/true"]}}, :db}
        ] do
      e = Map.merge(%{match: "^x", class: :heavy}, entry)
      assert {:refused, {:bad, :heavy, {^reason, 0}}} = Runs.heavy([e])
    end

    fields = %{"class" => "heavy", "id" => "t", "agent" => "fix-1", "pid" => "1"}
    fields = Map.merge(fields, %{"start" => "x", "cmd" => ": x", "cwd" => "/w"})

    assert {:refused, {:bad, :pool}} =
             Runs.ask(Map.merge(fields, %{"host" => "a", "pool" => "1"}))

    assert {:ok, %{pool: true, host: nil}} = Runs.ask(Map.put(fields, "pool", "1"))
  end
end
