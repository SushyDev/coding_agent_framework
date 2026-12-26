defmodule CodingAgentFramework.BackgroundsTreeTest do
  @moduledoc """
  Which processes are a command's, from a list of them (F-888). The Linux list has the columns `ps`
  printed on Linux. The macOS list is written by hand after its manual, but for one part. The pids,
  parents, groups and start times of 11696 and 11705 were recorded there, as both had just ended
  and `ps` gave `(bash)` and `(curl)` for their arguments. Their state was not recorded.
  """
  use ExUnit.Case, async: true

  alias CodingAgentFramework.Backgrounds.{Processes, Tree}

  doctest Tree

  @boot "Sun Dec 20 06:00:00 2026"
  @start "Fri Dec 25 07:00:00 2026"
  @root %{pid: 10, start: @start}

  @linux """
  proc
        1       0       1       1 Ss   Sun Dec 20 06:00:00 2026
  4156161     893 4156158 4156157 SNl  Sun Dec 20 06:25:07 2026
  4161357 4156161 4161357 4161357 SNs  Sun Dec 20 06:25:13 2026
  4176532       2       0       0 Z    Fri Dec 25 00:17:27 2026
  --
  client 4161357
  dtach 4156161
  tmux 893
  out 1 4161357
  """

  @macos """
  no-proc
      1     0     1 Ss   Sun Dec 20 06:00:00 2026
    812     1   812 S+   Fri Dec  4 09:05:01 2026
    813   812   812 Z+   Fri Dec  4 09:05:02 2026
    900   812   900 Ss   Fri Dec 25 07:00:00 2026
    901   900   901 S    Fri Dec 25 07:00:01 2026
  11696 10724 11696 S    Fri Dec 25 11:06:36 2026
  11705 11696 11696 S    Fri Dec 25 11:06:36 2026
  --
  tmux 812
  ended 11696
  ended 11705
  out 1 900
  out 1 901
  """

  test "a Linux and a macOS list give each command's leader, and only Linux sessions" do
    assert {:ok, linux} = Processes.parse(@linux, ["/t/b1.output"])
    assert linux.form == :proc
    assert Processes.boot(linux) == @boot

    assert linux.procs[4_156_161] == %{
             pid: 4_156_161,
             ppid: 893,
             pgid: 4_156_158,
             sid: 4_156_157,
             ended: false,
             stopped: false,
             start: "Sun Dec 20 06:25:07 2026"
           }

    assert linux.procs[4_176_532].ended
    assert {linux.clients, linux.servers} == {[4_161_357], %{4_156_161 => :dtach, 893 => :tmux}}
    assert %{"/t/b1.output" => {:ok, %{pid: 4_161_357}}} = linux.leaders

    assert {:ok, macos} = Processes.parse(@macos, ["/t/b1.output"])
    assert macos.form == :no_proc
    assert macos.procs[812] |> Map.take([:ppid, :pgid, :sid]) == %{ppid: 1, pgid: 812, sid: nil}
    assert macos.procs[813].ended

    assert Processes.runs?(macos, 812, "Fri Dec 4 09:05:01 2026")
    # 901 made a group of its own and kept the file: its parent is the command.
    assert macos.leaders == %{"/t/b1.output" => {:ok, %{pid: 900, start: @start}}}
    assert macos.servers == %{812 => :tmux}

    bare = String.replace(@macos, ~r/^out .*\n/m, "") <> "no-lsof\n"
    assert {:ok, %{leaders: leaders}} = Processes.parse(bare, ["/t/b1.output"])
    assert leaders == %{"/t/b1.output" => {:none, "no_lsof"}}
  end

  # Pids, parents, groups and starts recorded on macOS: `ps` still listed the two in their old
  # group, with `(bash)` and `(curl)` for their arguments. Their state was not recorded.
  test "processes that have just ended leave nothing to stop, but hide no live member" do
    start = "Fri Dec 25 11:06:36 2026"
    root = %{pid: 11_696, start: start}
    {:ok, read} = Processes.parse(@macos, [])
    assert %{ended: true, pgid: 11_696} = read.procs[11_705]
    refute Processes.runs?(read, 11_696, start)
    assert %{found: [], targets: []} = Tree.find(read, [root], Processes.boot(read), [])

    # One more in their group, and a child of the ended 11705 in a group of its own.
    more = "11710 1 11696 S #{start}\n11711 11705 11711 S #{start}\n--\n"
    {:ok, read} = @macos |> String.replace("--\n", more) |> Processes.parse([])
    tree = Tree.find(read, [root], Processes.boot(read), [])
    assert tree.found == [11_710, 11_711]

    assert tree.targets ==
             [one: %{pid: 11_710, start: start}, group: %{pid: 11_711, start: start}]
  end

  test "a process that a signal holds still reads as stopped, with or without a terminal" do
    lines = "  900   812   900 T    #{@start}\n  901   900   901 T+   #{@start}\n"
    {:ok, read} = Processes.parse("no-proc\n" <> lines <> "--\n", [])
    assert [%{stopped: true, ended: false}, %{stopped: true}] = Map.values(read.procs)
    {:ok, read} = Processes.parse(@macos, [])
    refute Enum.any?(Map.values(read.procs), & &1.stopped)
  end

  test "a list with no process is unreadable" do
    assert {:unknown, {:unreadable, _}} = Processes.parse("proc\n--\n", [])
    assert {:unknown, {:unreadable, _}} = Processes.parse("ps: bad option\n", [])
  end

  # `{pid, parent, group, session}`, and what differs from a plain live process.
  defp host(procs, more \\ %{}) do
    procs =
      for {pid, ppid, pgid, sid} <- [{1, 0, 1, 1} | procs], into: %{} do
        start = if pid == 1, do: @boot, else: @start
        {pid, %{pid: pid, ppid: ppid, pgid: pgid, sid: sid, ended: false, start: start}}
      end

    Map.merge(%{procs: procs, clients: [], servers: %{}}, more)
  end

  defp found(read, known \\ [@root], boot \\ @boot, guards \\ []),
    do: Tree.find(read, known, boot, guards).found

  # A pipeline in a group of its own whose first command, 20, has ended: 21 is the shell's child
  # and 22 has lost its parent. No session is given.
  test "a found member's group is followed though its leader ended" do
    read = host([{10, 5, 10, nil}, {21, 10, 20, nil}, {22, 1, 20, nil}, {30, 1, 30, nil}])
    tree = Tree.find(read, [@root], @boot, [])
    assert tree.found == [10, 21, 22]

    assert tree.targets ==
             [group: @root, one: %{pid: 21, start: @start}, one: %{pid: 22, start: @start}]
  end

  test "`down` has each process by itself, a parent before its children, whatever their pids" do
    read = host([{10, 5, 10, 10}, {8, 10, 10, 10}, {7, 8, 7, 10}, {30, 10, 30, 10}])
    tree = Tree.find(read, [@root], @boot, [])
    assert for(%{pid: pid} <- tree.down, do: pid) == [10, 8, 30, 7]
  end

  test "a found member's group is not followed while another program leads it" do
    read = host([{10, 5, 10, 10}, {21, 10, 20, 20}, {20, 1, 20, 20}, {22, 20, 20, 20}])
    assert found(read) == [10, 21]
  end

  test "the session the command was started in is not its own" do
    read = host([{10, 5, 10, 5}, {11, 10, 10, 5}, {12, 1, 12, 5}])
    assert found(read) == [10, 11]
  end

  test "a known number counts until its pid is another's, or the host started again" do
    read = host([{11, 1, 10, 10}, {12, 1, 12, 10}])
    assert found(read) == [11, 12]
    assert found(read, [@root], "Mon Dec 14 06:00:00 2026") == []
    assert found(read, [@root], nil) == []

    reused = host([{10, 1, 10, 10}, {11, 10, 10, 10}])
    assert found(reused, [%{@root | start: "Fri Dec 25 06:59:59 2026"}]) == []
  end

  test "a stored process whose parent ended is found, with its own children" do
    read = host([{40, 1, 40, 40}, {41, 40, 40, 40}, {50, 1, 50, 50}])
    assert found(read, [@root, %{pid: 40, start: @start}]) == [40, 41]
  end

  test "a zombie is not found, and does not hold its group" do
    read = host([{10, 5, 10, 10}, {11, 10, 10, 10}])
    read = put_in(read.procs[11].ended, true)
    assert %{found: [10], targets: [group: @root]} = Tree.find(read, [@root], @boot, [])
  end

  test "a guard counts only with its start time, and hides what runs below it" do
    read = host([{10, 5, 10, 10}, {11, 10, 10, 10}, {12, 11, 10, 10}, {13, 10, 10, 10}])
    guard = %{pid: 11, start: @start, what: :agent, agent: "app-main"}
    tree = Tree.find(read, [@root], @boot, [guard])
    assert tree.found == [10, 13]
    assert tree.spared == [%{pid: 11, what: :agent, agent: "app-main"}]
    assert tree.targets == [one: @root, one: %{pid: 13, start: @start}]

    assert found(read, [@root], @boot, [%{guard | start: "Fri Dec 25 06:59:59 2026"}]) ==
             [10, 11, 12, 13]
  end
end
