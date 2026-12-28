defmodule CodingAgentFramework.Runs.RemoteFollowQuietTest do
  # F-715: a followed run whose host or `Jobs` gives no answer, mostly with a stand-in for `Jobs`.
  use ExUnit.Case, async: true

  import CodingAgentFramework.RemoteFollowSetup
  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Jobs, Programs, Runs, TestSshd}

  alias CodingAgentFramework.RemoteFollowSetup.StandIn

  setup {CodingAgentFramework.RemoteFollowSetup, :follow}

  # F-715: the follow reads again through the quiet, asks the cancel through the kill, and then
  # names what a person must stop.
  test "a host that never answers again ends the run unknown, naming its job, host and lease",
       c do
    sshd = TestSshd.start(Path.join(c.dir, "sshd-away"))
    {:ok, remote} = Programs.new(sshd.host, programs().paths)
    hosts = %{"box" => %{programs: remote, dir: Path.join(c.dir, "box-away")}}
    c = %{c | hosts: hosts, follow: c.follow ++ [floor: 300, quiet: 300]}
    c = Map.put(c, :plug, away: 500)
    first_tree(c)
    gate = gate(c)
    err = Path.join(c.dir, "f8.err")
    command = ~s(: mix test; echo held > '#{gate}.ran'; read -r x < '#{gate}'; exit 0)
    run = Task.async(fn -> wrapped(c, "toolu_f8", command, err) end)
    {:ok, _} = read_when(gate <> ".ran", "held\n", scaled(30_000))
    {:ok, _} = read_when(err, started("toolu_f8"), scaled(10_000))
    TestSshd.stop(sshd)

    assert {:ok, %{status: 69, output: ""}} = Task.await(run, scaled(60_000))
    assert_receive {:told, %{run: "run-toolu_f8", what: :unknown, line: line}}
    assert {:ok, %{lease: lease}} = Jobs.row(part(c.tab, :jobs), "run-toolu_f8")
    assert line =~ ~r/^ended unknown not_stopped \w+ job run-toolu_f8 host box lease #{lease}$/
    assert File.read!(err) =~ "(not_stopped "
    assert {:ok, %{cancel: "asked"}} = Jobs.row(part(c.tab, :jobs), "run-toolu_f8")

    assert {:ok, %{state: "unknown"}} = Runs.Follow.row(part(c.tab, :follow), "run-toolu_f8")
    File.write!(gate, "go\n")
  end

  test "a followed run its Jobs leaves unanswered past the deadline is stopped and ends killed",
       c do
    # No read of the run is answered until the follow asks its cancel of the real `Jobs`.
    answer = fn
      {:cancel, _}, _ -> {:forward, :asked}
      {kind, _}, :start when kind in [:of_run, :result] -> {:reply, {:unknown, :stand_in}, :start}
      _, at -> {:forward, at}
    end

    # F-728: the kill's cancel is settled by `Jobs`' host work, a host round trip.
    c = Map.put(%{c | follow: c.follow ++ [floor: 300, quiet: scaled(3_000)]}, :stand_in, answer)
    port = first_tree(c)
    :ok = through_proxy(c, port, "followed\n")
    gate = gate(c)
    err = Path.join(c.dir, "f11.err")
    command = ~s(: mix test; read -r x < '#{gate}'; echo after > '#{gate}.after')
    run = Task.async(fn -> wrapped(c, "toolu_f11", command, err) end)
    assert_receive {:marked, relay}, scaled(30_000)
    cut(c, relay)

    assert {:ok, %{status: 137, output: ""}} = Task.await(run, scaled(60_000))

    assert File.read!(err) ==
             started("toolu_f11") <>
               following("toolu_f11") <>
               "caf-run: the run on box gave no answer past its deadline; its job was stopped there\n" <>
               "caf-run: fetch not_fetched\n"

    assert {:ok, %{state: "canceled"}} = Jobs.row(part(c.tab, :jobs), "run-toolu_f11")

    assert {:ok, %{line: "ended killed no_answer"}} =
             Runs.Follow.row(part(c.tab, :follow), "run-toolu_f11")

    refute File.exists?(gate <> ".after")
  end

  # F-715: the follow alone, before a stand-in `Jobs`, for a run already past its deadline.
  defp quiet_follow(c, id, answer) do
    {:ok, jobs} = StandIn.start(nil, answer, self())
    opts = [dir: Path.join(c.dir, "follow"), jobs: jobs, floor: 300, quiet: 300] ++ c.follow
    follow = start_supervised!({Runs.Follow, opts})
    run = %{id: id, agent: "fix-1", key: nil, class: :heavy, command: "mix test", first: 0}
    {:ok, _} = Runs.Follow.ask(follow, run)
    spec = %{where: %{host: "box"}, worktree: c.wt, argv: ["mix", "test"], opts: []}
    :ok = Runs.Follow.job(follow, id, id, spec)
    :ok = Runs.Follow.sent(follow, id, id, 7)
    follow
  end

  test "a Jobs read that does not answer once, then answers the end, gives that end", c do
    ended = %{id: "run-t1", state: "exited", code: 0, lease: 7, host: "box", stale: nil}

    answer = fn
      {:of_run, _}, :start -> {:silent, :answered}
      {:of_run, _}, at -> {:reply, [ended], at}
      {:result, _}, at -> {:reply, {:ok, ended}, at}
      _get, at -> {:reply, nil, at}
    end

    quiet_follow(c, "run-t1", answer)
    assert_receive {:told, %{run: "run-t1", what: what, line: line}}, scaled(15_000)
    assert {what, line} == {:ended, "ended exit 0 fetch not_fetched unknown"}
  end

  test "a run whose Jobs never answers is canceled once the quiet passed, and ends killed", c do
    canceled = %{id: "run-t2", state: "canceled", code: nil, lease: 7, host: "box", stale: nil}

    answer = fn
      {:cancel, _}, _ -> {:reply, {:ok, :asked}, :canceled}
      {:of_run, _}, :canceled -> {:reply, [canceled], :canceled}
      {:result, _}, :canceled -> {:reply, {:ok, canceled}, :canceled}
      _, at -> {:reply, {:unknown, {:jobs, :timeout}}, at}
    end

    quiet_follow(c, "run-t2", answer)

    assert_receive {:told, %{run: "run-t2", what: :ended, line: "ended killed no_answer"}},
                   scaled(10_000)

    assert_received {:asked, {:of_run, _}, first}
    assert_received {:asked, {:cancel, "run-t2"}, asked}
    # The quiet, then the kill: never a cancel at the first unanswered read.
    assert asked - first >= 300
  end

  # F-913, `LostJob.tla`'s `Adopt`: the row names a request that was withdrawn, or cut with its
  # stream, before the row was written again.
  test "AdoptRequest: the follow reads the last job sent, not the request its row names", c do
    job = %{lease: 7, host: "box", stale: nil, code: nil}
    sent = Map.merge(job, %{id: "run-t4-1", state: "running", began: 1})
    asked = Map.merge(job, %{id: "run-t4-2", state: "refused", began: nil})

    answer = fn
      {:of_run, _}, at -> {:reply, [sent, asked], at}
      {:result, id}, at -> {:reply, {:refused, {:no_result, id}}, at}
      _get, at -> {:reply, {:unknown, :stand_in}, at}
    end

    follow = quiet_follow(c, "run-t4", answer)
    spec = %{where: %{host: "box"}, worktree: c.wt, argv: ["mix", "test"], opts: []}
    :ok = Runs.Follow.job(follow, "run-t4", "run-t4-2", spec)
    assert {:ok, %{job: "run-t4-2", unsent: 1}} = Runs.Follow.row(follow, "run-t4")

    assert_receive {:asked, {:get, "run-t4-1"}, _}, scaled(10_000)
    refute_received {:asked, {:get, "run-t4-2"}, _}
  end

  # F-920: the older job was lost, and the newer one was sent before the restart.
  test "LostIsGiven: the follow reads the newer job of a run whose older job was lost", c do
    job = %{lease: 7, host: "box", stale: nil, code: nil, began: 1}
    lost = Map.merge(job, %{id: "run-t5-1", state: "lost", stale: 8, late: "stale"})
    sent = Map.merge(job, %{id: "run-t5-2", state: "running", lease: 8})

    answer = fn
      {:of_run, _}, at -> {:reply, [lost, sent], at}
      {:result, _}, at -> {:reply, {:ok, :none}, at}
      _get, at -> {:reply, {:unknown, :stand_in}, at}
    end

    quiet_follow(c, "run-t5", answer)
    assert_receive {:asked, {:get, "run-t5-2"}, _}, scaled(10_000)
    refute_received {:asked, {:get, "run-t5-1"}, _}
    refute_received {:told, _}
  end

  # F-933, `RunFollow.tla`'s StartingIsSent: read as sent, such a run ended lost.
  test "LostRan: a run whose start never landed is refused, also when read past its deadline",
       c do
    first_tree(c)
    job = %{id: "run-t6", lease: 7, host: "box", project: "p", name: "fix-1", began: 1}
    job = Map.merge(job, %{stale: nil, code: nil})
    never = Map.put(job, :state, "refused")

    # `starting` while the stream follows the run, and the host's proof once it is cut.
    answer = fn
      {:get, _}, :start -> {:reply, Map.put(job, :state, "starting"), :start}
      {:get, _}, :cut -> {:reply, never, :cut}
      {:of_run, _}, _ -> {:reply, [never], :cut}
      {:result, id}, at -> {:reply, {:refused, {:no_result, id}}, at}
      _config, at -> {:forward, at}
    end

    {:ok, jobs} = StandIn.start(part(c.tab, :jobs), answer, self())
    # Its own table: the tree's follow reads every open row of its own, and would end this run.
    opts = [dir: Path.join(c.dir, "follow-t6"), jobs: jobs, floor: 300, quiet: 300] ++ c.follow
    follow = start_supervised!({Runs.Follow, opts})
    run = %{id: "run-t6", agent: "fix-1", key: nil, class: :heavy, command: "mix test", first: 0}
    {:ok, _} = Runs.Follow.ask(follow, run)
    :ok = Runs.Follow.attach(follow, "run-t6", self())
    spec = %{where: %{host: "box"}, worktree: c.wt, argv: ["mix", "test"], opts: []}
    :ok = Runs.Follow.job(follow, "run-t6", "run-t6", spec)

    # Only a run past its deadline is read while its stream follows it. The second read says
    # that the first one was taken.
    assert_receive {:asked, {:get, "run-t6"}, _}, scaled(10_000)
    assert_receive {:asked, {:get, "run-t6"}, _}, scaled(10_000)
    assert {:ok, %{state: "queued"}} = Runs.Follow.row(follow, "run-t6")

    :ok = Runs.Follow.detach(follow, "run-t6")
    assert_receive {:told, %{run: "run-t6", what: what, line: line}}, scaled(10_000)
    assert {what, line} == {:refused, "refused deadline -"}
  end

  test "a job whose cancel is never answered ends unknown, naming its job, host and lease", c do
    answer = fn _, at -> {:reply, {:unknown, {:jobs, :timeout}}, at} end
    follow = quiet_follow(c, "run-t3", answer)
    line = "ended unknown not_stopped jobs job run-t3 host box lease 7"
    assert_receive {:told, %{run: "run-t3", what: :unknown, line: ^line}}, scaled(10_000)
    assert_received {:asked, {:cancel, "run-t3"}, _}
    assert {:ok, %{state: "unknown", kill_at: at}} = Runs.Follow.row(follow, "run-t3")
    assert is_integer(at)
  end
end
