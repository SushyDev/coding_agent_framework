defmodule CodingAgentFramework.Holder.ProcessTest do
  @moduledoc """
  `Holder.Process` on real dtach sockets in this test's own directory: the record its wrapper
  writes, one reading of several names, a signal only by pid and start time, and an end by TERM,
  then KILL.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Holder

  @subject_read_wait 1_500

  doctest Holder.Process

  setup do
    dir = test_dir()
    {:ok, holder} = Holder.new(programs(), dir, timeout: scaled(5_000))
    {:ok, p} = Holder.Process.new(programs(), holder)
    on_exit(fn -> end_recorded(dir) end)
    {:ok, dir: dir, p: p}
  end

  # F-246 and F-252: Linux's start time, field 22 of a stat line, counted from after the line's
  # last `)`, since the program's name in field 2 may hold spaces and ") (".
  test "a start in ticks is live only when both stat reads hold it around the ps" do
    stat = fn pid, comm, start ->
      "#{pid} stat #{pid} (#{comm}) S 1 #{pid} #{pid} 0 -1 0 7 0 0 0 3 1 0 0 20 0 9 0 #{start} 8 9\n"
    end

    first =
      Enum.join([
        stat.(41, "claude) (x", 90),
        stat.(42, ") (", 90),
        "43 gone\n",
        stat.(44, "c", 90),
        stat.(45, "c", 90),
        "46 failed\n"
      ])

    again =
      Enum.join([
        stat.(41, "claude) (x", 90),
        stat.(42, ") (", 91),
        "43 gone\n",
        "44 gone\n",
        stat.(45, "c", 90),
        stat.(46, "c", 90)
      ])

    listed = for pid <- [41, 42, 46], do: "  #{pid} Tue Nov 24 09:00:00 2026\n"
    ps = "ps\n#{listed}status 0\n"
    procs = for pid <- 41..47, do: {pid, "90"}
    judge = &Holder.Process.judge_ticks({:ok, %{status: 0, output: &1}}, procs)

    assert {"5", judged} = judge.("5\n" <> first <> ps <> again <> "5")

    assert judged == %{
             {41, "90"} => {:live, "Tue Nov 24 09:00:00 2026"},
             {42, "90"} => :replaced,
             {43, "90"} => :gone,
             {44, "90"} => :gone,
             {45, "90"} => :gone,
             {46, "90"} => :unknown,
             {47, "90"} => :unknown
           }

    # A clock step while the ps ran, or a boot time that could not be read, names none.
    assert {nil, ^judged} = judge.("5\n" <> first <> ps <> again <> "6")
    assert {nil, ^judged} = judge.("\n" <> first <> ps <> again)

    # A ps that failed says nothing of a process that runs, and hides no reused pid.
    failed = "ps\nps: cannot read\nstatus 1\n"
    assert {"5", by_failed} = judge.("5\n" <> first <> failed <> again <> "5")
    assert %{{41, "90"} => :unknown, {42, "90"} => :replaced} = by_failed

    out = "5\n" <> first <> ps <> again <> "5"

    for outcome <- [{:ok, %{status: 2, output: out}}, {:unknown, :timeout}] do
      assert Holder.Process.judge_ticks(outcome, [{41, "90"}]) == {nil, %{{41, "90"} => :unknown}}
    end
  end

  # The stat files are read from the directory named, so a host with no `/proc` reads its own.
  # F-427b: a start's confirm takes a file by its name only from the record's child.
  # The pid that does not run is a finished shell's own, a real pid that every `ps` accepts and
  # reports gone, where a made-up one past BSD's limit makes BSD `ps` fail (F-457's new-1).
  test "parents names the parent of each pid that runs, and leaves out one that does not" do
    {:ok, paths} = CodingAgentFramework.Programs.take(programs(), [:env, :ps, :sh])
    me = String.to_integer(System.pid())
    {out, 0} = System.cmd(paths.ps, ["-o", "ppid=", "-p", "#{me}"])
    parent = out |> String.trim() |> String.to_integer()
    {gone, 0} = System.cmd(paths.sh, ["-c", "echo $$"])
    gone = gone |> String.trim() |> String.to_integer()
    opts = [env: paths.env, ps: paths.ps, timeout: scaled(10_000)]

    assert Holder.Process.parents(host(), [me, gone], opts) == {:ok, %{me => parent}}
    assert Holder.Process.parents(host(), [gone], opts) == {:ok, %{}}
  end

  test "from_ticks reads a stat directory of its own and the pid's ps start", %{dir: dir} do
    proc = Path.join(dir, "proc")
    me = System.pid()
    File.mkdir_p!(Path.join(proc, me))
    line = "#{me} (beam) S 1 1 1 0 -1 0 1 0 0 0 0 0 0 0 20 0 1 0 777 1\n"
    File.write!(Path.join([proc, me, "stat"]), line)
    {:ok, paths} = CodingAgentFramework.Programs.take(programs(), [:sh, :ps])
    opts = [sh: paths.sh, ps: paths.ps, proc: proc, timeout: scaled(10_000)]

    {out, 0} =
      System.cmd(program!(:env), ["LC_ALL=C", "TZ=UTC", paths.ps, "-o", "lstart=", "-p", me])

    me = String.to_integer(me)

    # The last pid is past what any `ps` takes; asked for it, `ps` fails for the others too.
    procs = [{me, "777"}, {me, "778"}, {99_999_999_999, "1"}]
    assert {nil, judged} = Holder.Process.from_ticks(host(), procs, opts)

    assert judged == %{
             {me, "777"} => {:live, Holder.Process.normal(out)},
             {me, "778"} => :replaced,
             {99_999_999_999, "1"} => :gone
           }

    # The boot time is the one the directory's own `stat` names.
    File.write!(Path.join(proc, "stat"), "cpu  1 2\nbtime 1798000000\nprocesses 9\n")
    assert {"1798000000", ^judged} = Holder.Process.from_ticks(host(), procs, opts)
  end

  test "a hold writes the program's record; a reading names it live, and it is not dead",
       %{p: p} = ctx do
    pid = hold!(ctx, "alpha", echo_tail!(ctx.dir))
    assert {:ok, %{"alpha" => r}} = Holder.Process.read(p, ["alpha"], wait: scaled(2_000))
    assert %{socket: :live, process: :live, record: %{pid: ^pid, start: start}} = r
    assert start == own_start(pid)
    refute Holder.Process.dead?(r)
  end

  # F-312: the program starts at the niceness asked for, and the record is still its pid.
  @tag :linux_proc
  test "a hold with nice: runs the program at that niceness under the recorded pid",
       %{p: p} = ctx do
    vm = niceness(System.pid())
    pid = hold!(ctx, "alpha", echo_tail!(ctx.dir), nice: 7)
    assert niceness(pid) == launched_nice(7)

    assert {:ok, %{"alpha" => %{record: %{pid: ^pid, start: start}}}} =
             Holder.Process.read(p, ["alpha"])

    assert start == own_start(pid)
    assert niceness(System.pid()) == vm

    assert Holder.Process.hold(p, "beta", [program!(:sh)], nice: 20) == {:refused, {:bad, :nice}}
    assert Holder.Process.hold(p, "beta", [program!(:sh)], nice: -1) == {:refused, {:bad, :nice}}
    p = %{p | nice: nil}

    assert Holder.Process.hold(p, "beta", [program!(:sh)], nice: 7) ==
             {:refused, {:no_program, :nice}}
  end

  test "one reading of several names: absent with no record, and a held one",
       %{p: p} = ctx do
    hold!(ctx, "alpha", echo_tail!(ctx.dir))

    assert {:ok, %{"alpha" => %{process: :live}, "nobody" => nobody}} =
             Holder.Process.read(p, ["alpha", "nobody"], wait: scaled(2_000))

    assert %{socket: :absent, process: :none, record: nil} = nobody
    assert Holder.Process.dead?(nobody)
  end

  test "a record whose pid another process has now reads replaced, and is never signaled",
       %{p: p} = ctx do
    pid = hold!(ctx, "alpha", echo_tail!(ctx.dir))
    record = %{pid: pid, start: "Thu Jan 1 00:00:00 1970"}
    assert {:ok, :gone} = Holder.Process.signal(p, record, "TERM")
    assert alive?(pid)
    File.write!(Holder.Process.record_path(p, "alpha"), "#{pid} Thu Jan 1 00:00:00 1970\n")
    assert {:ok, %{"alpha" => %{process: :replaced}}} = Holder.Process.read(p, ["alpha"])
  end

  test "a hold never clears a live program's record", %{p: p} = ctx do
    pid = hold!(ctx, "alpha", echo_tail!(ctx.dir))
    assert {:refused, {:live, "alpha"}} = Holder.Process.hold(p, "alpha", [program!(:cat)])
    assert {:ok, %{"alpha" => %{record: %{pid: ^pid}}}} = Holder.Process.read(p, ["alpha"])
  end

  test "an end sends TERM, and the program is dead once its socket goes", %{p: p} = ctx do
    pid = hold!(ctx, "alpha", echo_tail!(ctx.dir))
    {:ok, %{"alpha" => %{record: record}}} = Holder.Process.read(p, ["alpha"])
    assert {:ok, :ended} = Holder.Process.end_held(p, "alpha", record, scaled(5_000))
    refute alive?(pid)
    assert {:ok, %{"alpha" => r}} = Holder.Process.read(p, ["alpha"])
    assert Holder.Process.dead?(r)
  end

  test "a program that ignores TERM is sent KILL at the end's deadline", %{p: p} = ctx do
    script = ~s(trap '' TERM; ) <> echo_tail!(ctx.dir)
    pid = hold!(ctx, "deaf", script)
    {:ok, %{"deaf" => %{record: record}}} = Holder.Process.read(p, ["deaf"])
    assert {:ok, :ended} = Holder.Process.end_held(p, "deaf", record, 300)
    refute alive?(pid)
  end

  # How long one `ps` takes on the slow host, in seconds: the four of an end take longer than the
  # 3 s that one shell has (F-1042).
  @subject_slow_ps "1.2"

  test "an end gets to its KILL on a host whose ps is slow: each step has its own bound", ctx do
    ps = Path.join(ctx.dir, "slow-ps")
    slow = Path.join(ctx.dir, "slow")

    File.write!(ps, """
    #!#{program!(:sh)}
    [ ! -e "#{slow}" ] || #{program!(:sleep)} #{@subject_slow_ps}
    exec #{program!(:ps)} "$@"
    """)

    File.chmod!(ps, 0o755)
    programs = programs(host(), %{ps: ps})
    {:ok, holder} = Holder.new(programs, ctx.dir, timeout: scaled(3_000))
    {:ok, p} = Holder.Process.new(programs, holder)
    pid = hold!(%{ctx | p: p}, "deaf", ~s(trap '' TERM; ) <> echo_tail!(ctx.dir))
    {:ok, %{"deaf" => %{record: record}}} = Holder.Process.read(p, ["deaf"])
    File.write!(slow, "")
    assert {:ok, :ended} = Holder.Process.end_held(p, "deaf", record, 300)
    refute alive?(pid)
  end

  test "a wait on the host answers once the program is dead, or the last reading at its end",
       %{p: p} = ctx do
    pid = hold!(ctx, "waited", echo_tail!(ctx.dir))
    assert {:ok, %{process: :live} = r} = Holder.Process.await_dead(p, "waited", 300)
    refute Holder.Process.dead?(r)
    waiter = Task.async(fn -> Holder.Process.await_dead(p, "waited", scaled(5_000)) end)
    kill(pid)
    assert {:ok, r} = Task.await(waiter, scaled(10_000))
    assert Holder.Process.dead?(r)
  end

  # A wait on the host ends by its clock (F-217): within one round of reads (0.1 s apart) after
  # its bound, never before. Each round runs `dtach` and `ps`, and every sleep wakes late under
  # load, so the slack is stated wide.
  @slack 1_000

  test "a wait on the host ends by the clock, one deadline for every name, never before it",
       %{p: p} = ctx do
    hold!(ctx, "waited", echo_tail!(ctx.dir))
    {waited, answer} = timed(fn -> Holder.Process.await_dead(p, "waited", 1_500) end)
    assert {:ok, %{process: :live}} = answer
    assert waited in 1_500..(1_500 + @slack)

    # Two live sockets whose records never come: both wait out the one bound, not one each.
    for name <- ["bare1", "bare2"] do
      argv = [program!(:sh), "-c", echo_tail!(ctx.dir), Path.join(ctx.dir, name)]
      assert {:ok, _} = Holder.hold(p.holder, name, argv)
    end

    {waited, answer} =
      timed(fn -> Holder.Process.read(p, ["bare1", "bare2"], wait: @subject_read_wait) end)

    assert {:ok, %{"bare1" => %{record: nil}, "bare2" => %{record: nil}}} = answer
    assert waited in @subject_read_wait..(@subject_read_wait + @slack)
  end

  # A deadline that lives in one call is on the monotonic clock (F-218): `dead_by/3` reads a
  # live program until its monotonic deadline, and no sooner. Read as OS time, a monotonic
  # reading (small, or negative) has long passed, and the wait would end at its first read.
  test "dead_by waits for a deadline on the monotonic clock, and no sooner", %{p: p} = ctx do
    hold!(ctx, "waited", echo_tail!(ctx.dir))
    deadline = System.monotonic_time(:millisecond) + 1_000
    {waited, answer} = timed(fn -> Holder.Process.dead_by(p, "waited", deadline) end)
    assert {:unknown, {:not_dead, %{process: :live}}} = answer
    assert waited in 1_000..(1_000 + @slack)
  end

  test "input reaches the program only while its record is the held one", %{p: p} = ctx do
    out = Path.join(ctx.dir, "said")
    script = ~s(read -r l; echo "$l" > "#{out}"; ) <> echo_tail!(ctx.dir)
    hold!(ctx, "ears", script)
    {:ok, %{"ears" => %{record: record}}} = Holder.Process.read(p, ["ears"])
    stale = %{record | start: "Thu Jan 1 00:00:00 1970"}
    assert {:ok, :gone} = Holder.Process.push(p, "ears", stale, "no\n")
    assert {:ok, :sent} = Holder.Process.push(p, "ears", record, "yes\n")
    assert {:ok, "yes\n"} = read_when(out, "yes\n")
  end

  test "a group signal reaches the program's children", %{p: p} = ctx do
    child = Path.join(ctx.dir, "child")
    script = ~s(#{program!(:sleep)} 30 & echo $! > "#{child}"; ) <> echo_tail!(ctx.dir)
    hold!(ctx, "group", script)
    {:ok, text} = read_when(child, ~r/\A\d+\n/)
    sleeper = text |> String.trim() |> String.to_integer()
    {:ok, %{"group" => %{record: record}}} = Holder.Process.read(p, ["group"])
    assert {:ok, :ended} = Holder.Process.end_held(p, "group", record, scaled(5_000), group: true)
    assert {:ok, :gone} = await(fn -> if alive?(sleeper), do: :alive, else: {:ok, :gone} end)
  end

  test "a process is stopped and goes on only by its pid and its start time", %{p: p} = ctx do
    pid = hold!(ctx, "still", echo_tail!(ctx.dir))
    {:ok, %{"still" => %{record: record}}} = Holder.Process.read(p, ["still"])
    stale = %{record | start: "Thu Jan 1 00:00:00 1970"}
    assert {:ok, :gone} = Holder.Process.signal(p, stale, "STOP")
    refute state(pid) =~ "T"

    assert {:ok, :sent} = Holder.Process.signal(p, record, "STOP")
    assert {:ok, _} = await(fn -> state_when(pid, &(&1 =~ "T")) end)
    assert {:ok, :gone} = Holder.Process.signal(p, stale, "CONT")
    assert state(pid) =~ "T"
    assert {:ok, :sent} = Holder.Process.signal(p, record, "CONT")
    assert {:ok, _} = await(fn -> state_when(pid, &(not (&1 =~ "T"))) end)
  end

  defp state(pid) do
    {out, _} = System.cmd(program!(:ps), ["-o", "stat=", "-p", "#{pid}"])
    String.trim(out)
  end

  defp state_when(pid, right) do
    state = state(pid)
    if right.(state), do: {:ok, state}, else: {:waiting, state}
  end

  test "a group whose members are all zombies not yet reaped is never unknown to a group signal",
       %{p: p} = ctx do
    zombie = zombie_leader!(ctx)
    record = %{pid: zombie, start: own_start(zombie)}
    # macOS answers EPERM for this group, so it is gone. Linux sends the signal to the zombies
    # and kill succeeds, so it is sent, to nothing that runs.
    for signal <- ["TERM", "KILL"] do
      assert {:ok, answer} = Holder.Process.signal(p, record, signal, group: true)
      assert answer == if(:os.type() == {:unix, :linux}, do: :sent, else: :gone)
    end
  end

  test "a group signal that fails while a member lives stays unknown", ctx do
    kill = Path.join(ctx.dir, "kill-eperm")
    File.write!(kill, "#!/bin/sh\necho \"kill: ($3) - Operation not permitted\" >&2\nexit 1\n")
    File.chmod!(kill, 0o755)
    {:ok, holder} = Holder.new(programs(host(), %{kill: kill}), ctx.dir, timeout: scaled(5_000))
    {:ok, p} = Holder.Process.new(programs(host(), %{kill: kill}), holder)

    pid = hold!(ctx, "alive", echo_tail!(ctx.dir))
    {:ok, %{"alive" => %{record: record}}} = Holder.Process.read(p, ["alive"])

    assert {:unknown, {:signal, {:ok, %{status: 1, output: out}}}} =
             Holder.Process.signal(p, record, "TERM", group: true)

    assert out =~ "Operation not permitted"
    assert alive?(pid)

    # The same failure of a lone pid is never read from its group.
    assert {:unknown, {:signal, _}} = Holder.Process.signal(p, record, "TERM")

    zombie = zombie_leader!(ctx)
    zombie_record = %{pid: zombie, start: own_start(zombie)}
    assert {:ok, :gone} = Holder.Process.signal(p, zombie_record, "TERM", group: true)
  end

  # F-1048, GroupEnd.tla's `GoneIsGone`: only a `ps` that ran says that a pid is gone.
  test "a ps that was killed says of no pid that it is gone", ctx do
    ps = Path.join(ctx.dir, "ps-killed")
    File.write!(ps, "#!/bin/sh\nkill -KILL $$\n")
    File.chmod!(ps, 0o755)
    pid = hold!(ctx, "alpha", echo_tail!(ctx.dir))
    {:ok, %{"alpha" => %{record: record}}} = Holder.Process.read(ctx.p, ["alpha"])
    programs = programs(host(), %{ps: ps})
    {:ok, holder} = Holder.new(programs, ctx.dir, timeout: scaled(5_000))
    {:ok, p} = Holder.Process.new(programs, holder)

    for opts <- [[], [group: true]] do
      assert {:unknown, {:signal, {:ok, %{status: 1, output: out}}}} =
               Holder.Process.signal(p, record, "TERM", opts)

      assert out =~ "ps ended with 137"
    end

    assert {:ok, %{"alpha" => %{process: :unknown}}} = Holder.Process.read(p, ["alpha"])

    assert {:unknown, {:push, _}} = Holder.Process.push(p, "alpha", record, "hello\n")
    assert alive?(pid)
  end

  # F-921, LostJob.tla's `Orphan`: the terminal's hang-up does not reach a child that ignores it.
  test "a program killed alone is dead by itself, and not while its group lives",
       %{p: p} = ctx do
    {leader, child} = left_child!(ctx, "alpha")
    assert %{process: :gone, group: :unread} = alone = reading(p, "alpha", [])
    assert Holder.Process.dead?(alone)

    assert %{socket: :absent, process: :gone, group: :live} = r = reading(p, "alpha", group: true)
    refute Holder.Process.dead?(r)
    assert r.record.pid == leader

    assert {:ok, %{group: :live}} = Holder.Process.await_dead(p, "alpha", 300, group: true)

    waiter =
      Task.async(fn -> Holder.Process.await_dead(p, "alpha", scaled(5_000), group: true) end)

    kill(child, "-KILL")
    assert {:ok, %{group: :gone} = r} = Task.await(waiter, scaled(10_000))
    assert Holder.Process.dead?(r)
  end

  # F-1039: a pipe holds 64 KiB, so the list's writer still writes when its reader has the answer.
  test "a group that lives reads so from a list of processes longer than a pipe holds",
       %{p: p, dir: dir} = ctx do
    {_leader, child} = left_child!(ctx, "alpha")
    ps = Path.join(dir, "long-ps")

    File.write!(ps, """
    #!#{program!(:sh)}
    "#{p.ps}" "$@" || exit
    case "$*" in *pgid=,stat=*) i=0; while [ $i -lt 20000 ]; do echo "999999999 S"; i=$((i+1)); done ;; esac
    """)

    File.chmod!(ps, 0o755)
    assert %{group: :live} = reading(%{p | ps: ps}, "alpha", group: true)
    kill(child, "-KILL")
    gone = fn -> {:ok, reading(%{p | ps: ps}, "alpha", group: true).group} end
    assert {:ok, :gone} = await(gone, &(&1 == :gone))
  end

  test "what a program left in its group is found by the program's pid and start",
       %{p: p} = ctx do
    {leader, child} = left_child!(ctx, "alpha")
    %{record: %{pid: ^leader, start: start}} = reading(p, "alpha", [])
    left = fn -> Holder.Process.left(programs(), [{leader, start}], timeout: scaled(5_000)) end
    assert {:ok, [%{pid: ^child, name: name}]} = left.()
    assert name != ""
    kill(child, "-KILL")
    assert {:ok, []} = await(left, &(&1 == []))
  end

  test "a group counts as the record's own only in the boot the record names", %{p: p} = ctx do
    {_leader, child} = left_child!(ctx, "alpha")
    path = Holder.Process.record_path(p, "alpha")
    assert [first, boot] = path |> File.read!() |> String.split("\n", trim: true)
    assert boot != ""

    File.write!(path, "#{first}\nanother boot\n")
    assert %{group: :gone} = r = reading(p, "alpha", group: true)
    assert Holder.Process.dead?(r)

    # An older hold's record has no second line: its program is read alone, as it was.
    File.write!(path, "#{first}\n")
    assert %{group: :unrecorded} = r = reading(p, "alpha", group: true)
    assert Holder.Process.dead?(r)
    assert alive?(child)
  end

  test "a group that cannot be read is not dead", %{p: p} = ctx do
    left_child!(ctx, "alpha")

    # The list of every process fails, or misses a member that `kill` finds.
    for listed <- ["exit 1", "exit 0"] do
      ps = Path.join(ctx.dir, "ps-#{String.replace(listed, " ", "-")}")
      File.write!(ps, ~s(#!/bin/sh\n[ "$1" != -A ] || #{listed}\nexec #{program!(:ps)} "$@"\n))
      File.chmod!(ps, 0o755)
      assert %{group: :unknown} = r = reading(%{p | ps: ps}, "alpha", group: true)
      refute Holder.Process.dead?(r)
    end
  end

  # On Linux `kill` finds a group of zombies, on macOS it answers EPERM: `ps` decides on both.
  test "a group of zombies not yet reaped runs nothing", ctx do
    pid = hold!(ctx, "alive", echo_tail!(ctx.dir))
    zombie = zombie_leader!(ctx)
    record = Holder.Process.record_path(ctx.p, "alive")
    script = Holder.Process.group_sh() <> ~s(caf_group "$@")
    group = fn of -> ["-c", script, "sh", program!(:ps), program!(:kill), "#{of}", record] end

    assert {"gone\n", 0} = System.cmd(program!(:sh), group.(zombie))
    assert {"live\n", 0} = System.cmd(program!(:sh), group.(pid))
  end

  # Holds a program whose child ignores the hang-up, kills the program alone, and waits until its
  # socket is gone. Answers both pids.
  defp left_child!(%{p: p, dir: dir} = ctx, name) do
    {_, 0} = System.cmd(program!(:mkfifo), [Path.join(dir, "fifo")])
    child = Path.join(dir, "child.sh")
    File.write!(child, echo_tail!(dir) <> "\n")
    sh = program!(:sh)

    script =
      ~s(trap '' HUP; #{sh} "#{child}" <> "#{dir}/fifo" >/dev/null 2>&1 & echo $! > "#{dir}/left"; wait)

    leader = hold!(ctx, name, script)
    {:ok, text} = read_when(Path.join(dir, "left"), ~r/\A\d+\n/)
    child = text |> String.trim() |> String.to_integer()
    {:ok, _} = await(fn -> if File.exists?(Path.join(dir, "pids/#{child}")), do: {:ok, :up} end)

    kill(leader, "-KILL")
    {:ok, :absent} = await(fn -> Holder.state(p.holder, name) end, &(&1 == :absent))
    {leader, child}
  end

  defp reading(p, name, opts) do
    assert {:ok, %{^name => r}} = Holder.Process.read(p, [name], opts)
    r
  end

  # Holds a program that starts a child in its own group, and then never reaps it: once the
  # child exits it is a zombie that leads a group of zombies. Answers the child's pid.
  defp zombie_leader!(ctx) do
    file = Path.join(ctx.dir, "zombie")
    sleep = program!(:sleep)
    script = ~s(set -m; #{sleep} 0.2 & echo $! > "#{file}"; exec #{sleep} 30)
    hold!(ctx, "parent", script)
    {:ok, text} = read_when(file, ~r/\A\d+\n/)
    zombie = text |> String.trim() |> String.to_integer()
    assert {:ok, :zombie} = await(fn -> zombie_state(zombie) end)
    zombie
  end

  defp zombie_state(pid) do
    {out, _} = System.cmd(program!(:ps), ["-o", "stat=", "-p", "#{pid}"])
    if String.starts_with?(String.trim(out), "Z"), do: {:ok, :zombie}, else: {:waiting, out}
  end

  # What `fun` answered and how long it took, in ms by the monotonic clock.
  defp timed(fun) do
    from = System.monotonic_time(:millisecond)
    answer = fun.()
    {System.monotonic_time(:millisecond) - from, answer}
  end

  # Holds `sh -c script` as `name` and answers the pid its record names.
  defp hold!(%{p: p, dir: dir}, name, script, opts \\ []) do
    argv = [program!(:sh), "-c", script, Path.join(dir, name)]
    assert {:ok, _} = Holder.Process.hold(p, name, argv, opts)

    assert {:ok, %{record: %{pid: pid}}} =
             await(fn ->
               case Holder.Process.read(p, [name]) do
                 {:ok, %{^name => %{record: %{}} = r}} -> {:ok, r}
                 other -> {:waiting, other}
               end
             end)

    pid
  end

  defp own_start(pid) do
    {out, 0} =
      System.cmd(program!(:env), [
        "LC_ALL=C",
        "TZ=UTC",
        program!(:ps),
        "-o",
        "lstart=",
        "-p",
        "#{pid}"
      ])

    Holder.Process.normal(out)
  end

  # F-442: a process of this machine read from /proc, with no program run. A start 100 ticks
  # after a boot at 1_762_505_999 is 1_762_506_000, Fri Nov 7 09:00:00 2025 in UTC.
  test "proc_liveness: gone, live by its start, and anything else left to ps", ctx do
    proc = Path.join(ctx.dir, "proc")
    File.mkdir_p!(Path.join(proc, "7"))
    File.write!(Path.join(proc, "stat"), "cpu  1 2 3\nbtime 1762505999\nprocesses 9\n")
    stat = "7 (a) (b c) S 1 7 7 0 -1 0 1 0 0 0 0 0 0 0 20 0 1 0 100 1 2 3\n"
    File.write!(Path.join([proc, "7", "stat"]), stat)

    assert Holder.Process.proc_liveness(proc, 7, "Fri Nov  7 09:00:00 2025") == :live
    # ps's own sum, or an NTP step since boot, may put the start a second off: still live.
    assert Holder.Process.proc_liveness(proc, 7, "Fri Nov  7 09:00:01 2025") == :live
    assert Holder.Process.proc_liveness(proc, 7, "Fri Nov  7 08:59:59 2025") == :live
    # A reused pid's start, or a start this sum does not give as ps does: ps judges it.
    assert Holder.Process.proc_liveness(proc, 7, "Fri Nov  7 09:00:02 2025") == :unknown
    assert Holder.Process.proc_liveness(proc, 8, "Fri Nov  7 09:00:00 2025") == :gone
    # No boot time (no /proc, as on macOS): nothing is read gone.
    assert Holder.Process.proc_liveness(Path.join(ctx.dir, "none"), 8, "x") == :unknown
  end

  # F-888: a pid is waited on by the start time read at the ask.
  test "a pid's start is read, and tells that process from a later one of the pid" do
    programs = programs()
    {:ok, paths} = CodingAgentFramework.Programs.take(programs, [:env, :ps])
    opts = Map.to_list(paths) ++ [timeout: scaled(10_000)]
    pid = String.to_integer(System.pid())
    assert {:ok, start} = Holder.Process.started(programs.host, pid, opts)
    # A shell that has ended.
    {out, 0} = System.cmd(program!(:sh), ["-c", "echo $$"])
    none = out |> String.trim() |> String.to_integer()
    assert Holder.Process.started(programs.host, none, opts) == :gone
    assert Holder.Process.started(programs.host, pid, [ps: "/none"] ++ opts) == :unknown

    other = "Sat Nov 7 09:00:00 2015"
    procs = [{pid, start}, {pid, other}, {none, start}]
    read = %{{pid, start} => :live, {pid, other} => :replaced, {none, start} => :gone}
    # With this host's `/proc`, and as on a host that has none.
    for proc <- ["/proc", "/none"],
        do: assert(Holder.Process.running(programs.host, procs, [proc: proc] ++ opts) == read)
  end
end
