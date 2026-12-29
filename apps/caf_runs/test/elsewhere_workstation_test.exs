defmodule CodingAgentFramework.Runs.ElsewhereWorkstationTest do
  # A run that an agent on another host asked for, on the workstation, when its entry says yes
  # (F-891), and a restart there.
  use ExUnit.Case, async: true

  # A run that is asked for again is logged.
  @moduletag :capture_log

  import CodingAgentFramework.ElsewhereSetup
  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Jobs, Scheduler}
  alias CodingAgentFramework.Runs.{Follow, HostAsker}

  @subject_late late()

  setup {CodingAgentFramework.ElsewhereSetup, :elsewhere}

  # What the workstation granted to runs of other hosts, released or not.
  defp on_ws(c), do: for(%{host: "ws"} = l <- Scheduler.leases(c.scheduler), do: l)

  # The command says which process group it is, which its wrapper leads.
  defp grouped(c), do: "ps -o pgid= -p $$ >" <> c.dir <> "/group; " <> held(c)

  # What a restart of the machine does to a job: its processes are gone, with no exit file.
  defp cut_off(c) do
    group = c.dir |> Path.join("group") |> File.read!() |> String.trim()
    {_, 0} = System.cmd(program!(:kill), ["-KILL", "--", "-" <> group])
  end

  # The run has one end, `unknown`, and it is told once, also by the next instance.
  defp unknown_once(c, run) do
    assert %{"line" => "ended unknown lost" <> _} = ended(c, run)
    c = restart(c)
    refute_receive {:order, %{"run" => ^run}}, 3 * @subject_late
    assert [%{released_at: at}] = on_ws(c)
    assert at != nil
  end

  @tag other_hosts: true
  test "the workstation takes a run that no other host can, as a job in a copy of its own", c do
    set(c, :on, [])
    ask(c, "r1", ~s(cat a.txt; echo new >b.txt; echo "$PATH"; exit 3))
    asker!(c)
    job = started(c, "r1", "ws")
    assert %{"host" => "ws", "gap" => nil, "line" => "ended exit 3" <> _} = ended(c, "r1")
    # Its `PATH` is the one that the workstation's entry gives.
    assert log(c, "r1", job) == "changed\n" <> c.bin <> "\n"
    refute File.exists?(Path.join(c.tree, "b.txt"))
    assert [%{holder: {"job", ^job}}] = on_ws(c)
  end

  @tag other_hosts: false, say: 200
  test "without the yes such a run waits, and the queue says why", c do
    set(c, :on, [])
    ask(c, "r1", "echo one")
    asker!(c)
    assert_receive {:order, %{"run" => "r1", "line" => "note " <> _}}, scaled(45_000)

    assert {:ok, _} =
             await(fn ->
               case Scheduler.said(c.scheduler, "job:run-r1-1") do
                 {:ok, {:members, whys}} -> {"ws", {:lacks, [:local]}} in whys && {:ok, whys}
                 _ -> :not_yet
               end
             end)

    assert on_ws(c) == []
    set(c, :on, ["a"])
    started(c, "r1")
  end

  # A heavy run takes a numbered copy of its own, there as elsewhere, so none waits for the other's.
  @tag other_hosts: true
  test "two runs of one agent on the workstation have a copy and one grant each", c do
    set(c, :on, [])
    ask(c, "r1", held(c))
    asker = asker!(c)
    job = started(c, "r1", "ws")
    ask(c, "r2", "echo three")
    HostAsker.cue(asker)
    other = started(c, "r2", "ws")
    ended(c, "r2")

    copies = for id <- [job, other], {:ok, %{copy: copy}} = Jobs.row(c.jobs, id), do: copy
    assert [one, two] = copies
    assert one != two
    go(c)
    assert %{"line" => "ended exit 3" <> _} = ended(c, "r1")
    assert [_, _] = on_ws(c)
  end

  # Its copy can't be made on either host: a file is where the folder of the copies goes.
  @tag other_hosts: true
  test "a refusal that stays ends the run after one grant, on the workstation as elsewhere", c do
    asker = asker!(c)

    for {host, on, run} <- [{"ws", [], "r1"}, {"a", ["a"], "r2"}] do
      File.mkdir_p!(Path.join(c.dir, host))
      File.write!(Path.join([c.dir, host, "copies"]), "")
      set(c, :on, on)
      ask(c, run, "echo one")
      HostAsker.cue(asker)
      assert_receive {:order, %{"run" => ^run, "line" => "refused sync:" <> _}}, scaled(45_000)
      assert [%{}] = for(%{host: ^host} = l <- Scheduler.leases(c.scheduler), do: l)
    end
  end

  @tag other_hosts: true
  test "a restart of the instance ends no job on the workstation, and tells no end", c do
    set(c, :on, [])
    ask(c, "r1", held(c))
    asker!(c)
    job = started(c, "r1", "ws")
    logged(c, "r1", job, "changed\n")
    c = restart(c)
    refute_receive {:order, %{"line" => "ended" <> _}}, 3 * @subject_late
    assert [%{released_at: nil}] = on_ws(c)
    go(c)
    assert %{"job" => ^job, "line" => "ended exit 3" <> _} = ended(c, "r1")
    assert log(c, "r1", job) == "changed\ntwo\n"
  end

  @tag other_hosts: true, grace: 1_000
  test "WsRestartIsEnd: a restart of the workstation ends its job as unknown, told once", c do
    set(c, :on, [])
    ask(c, "r1", grouped(c))
    asker!(c)
    logged(c, "r1", started(c, "r1", "ws"), "changed\n")
    c = restart(c, fn -> cut_off(c) end)
    unknown_once(c, "r1")
  end

  @tag other_hosts: true, grace: 1_000
  test "that end waits for a link that was down, and is then told once", c do
    set(c, :on, [])
    ask(c, "r1", grouped(c))
    asker!(c)
    logged(c, "r1", started(c, "r1", "ws"), "changed\n")
    set(c, :link, false)
    c = restart(c, fn -> cut_off(c) end)
    assert {:ok, %{state: "lost"}} = Follow.wait(c.follow, "run-r1", scaled(45_000))
    refute_receive {:order, %{"line" => "ended" <> _}}, 3 * @subject_late
    set(c, :link, true)
    unknown_once(c, "r1")
  end
end
