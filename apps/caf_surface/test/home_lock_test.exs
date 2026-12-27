defmodule CodingAgentFramework.HomeLockTest do
  # F-215: a home belongs to one tree at a time. Each test has homes of its own, and trees
  # without agents on them (no tmux server, no ports), each with an instance name of its own.
  # A tree here is started by the test and unlinked from it, so a test can kill it.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Config, Home}

  setup do
    %{dir: test_dir()}
  end

  # A tree without agents: no gh, ssh or ssh-keygen, which it makes no tool home for (F-201).
  defp config(home) do
    programs = Map.drop(programs().paths, [:gh, :ssh, :ssh_keygen])
    name = "lock-#{System.unique_integer([:positive])}"

    fields = [
      home: home,
      instance: name,
      programs: programs,
      env: %{path: "/nonexistent"},
      user: user()
    ]

    {:ok, c} =
      Config.new(
        fields ++ [agents: false, interval: 200, pressure: calm_pressure(Path.dirname(home))]
      )

    c
  end

  defp start(c) do
    {:ok, sup} = CodingAgentFramework.start_link(c)
    Process.unlink(sup)
    on_exit(fn -> stop(sup) end)
    sup
  end

  defp stop(sup) do
    Supervisor.stop(sup)
  catch
    :exit, _ -> :ok
  end

  defp holder(sup), do: CodingAgentFramework.parts(sup).home

  # The files under the home but SQLite's own journal files, which the running tree changes.
  defp files(home) do
    home
    |> Path.join("**")
    |> Path.wildcard(match_dot: true)
    |> Enum.reject(&String.ends_with?(&1, ["-wal", "-shm"]))
  end

  defp record(c), do: File.read!(Path.join(c.home, "home.holder"))

  test "a second start on a held home is refused at once, names the holder, touches nothing",
       ctx do
    home = Path.join(ctx.dir, "home")
    {a, b} = {config(home), config(home)}
    start(a)
    {before, record} = {files(home), record(a)}

    started = System.monotonic_time(:millisecond)
    assert {:refused, {:home_held, holder}} = CodingAgentFramework.start_link(b)
    # One try, no wait: `restart_wait` (5 s) is for an instance of the same name only.
    assert System.monotonic_time(:millisecond) - started < b.restart_wait

    assert %{instance: instance, os_pid: os_pid, node: node, taken_at: at} = holder
    assert {instance, os_pid, node} == {a.instance, System.pid(), Atom.to_string(node())}
    assert is_integer(at)

    # Nothing of b's started, and nothing under the home changed.
    assert files(home) == before
    assert record(a) == record
    assert CodingAgentFramework.agent_rows(b.instance) == {:refused, :no_instance}
    assert Home.Lock.whereis(b.instance) == []

    # The kind is read with no lock, while the home is held.
    assert CodingAgentFramework.home_kind(b) == {:ok, :agentless}
  end

  test "a normal stop gives the home back, and removes the holder's record", ctx do
    home = Path.join(ctx.dir, "home")
    {a, b} = {config(home), config(home)}
    a |> start() |> stop()

    refute File.exists?(Path.join(home, "home.holder"))
    # The lock's file stays, and holds nothing.
    assert File.exists?(Path.join(home, "home.lock"))
    start(b)
    assert record(b) =~ "instance #{b.instance}\n"
  end

  @tag :capture_log
  test "a tree killed whole is started again at once on its home, by its own name", ctx do
    a = config(Path.join(ctx.dir, "home"))
    sup = start(a)
    old = holder(sup)
    Process.exit(sup, :kill)

    # The start of its name waits for the old holder to end, and takes the home.
    again = start(a)
    refute Process.alive?(old)
    assert holder(again) != old
  end

  test "a holder's death ends its tree, and another start then takes the home", ctx do
    home = Path.join(ctx.dir, "home")
    {a, b} = {config(home), config(home)}
    sup = start(a)
    lock = holder(sup)
    {tree, held} = {Process.monitor(sup), Process.monitor(lock)}

    # A death with no cleanup. The tree's whole stop is work a loaded host lengthens.
    Process.exit(lock, :kill)
    assert_receive {:DOWN, ^held, :process, _, :killed}, scaled(5_000)
    assert_receive {:DOWN, ^tree, :process, _, :shutdown}, scaled(10_000)

    # The keeper closed the lock's connection before the tree ended, so b's one try, made at
    # once, takes the home (F-423). Its record stays behind, and blocks nothing.
    assert record(a) =~ "instance #{a.instance}\n"
    start(b)
    assert record(b) =~ "instance #{b.instance}\n"
  end

  # F-420's new-1: a killed holder's connection was closed only when its memory was freed, which
  # can come after its tree's `:DOWN`, so a start right then could be refused `home_held`. Each
  # round kills the holder or its keeper, then starts at once on the tree's `:DOWN`; a second
  # start while that one lives is still refused.
  @tag :capture_log
  test "a start made as a killed tree's end is announced takes its home, 20 times", ctx do
    home = Path.join(ctx.dir, "home")
    sup = start(config(home))

    Enum.reduce(1..20, sup, fn n, sup ->
      key = if rem(n, 2) == 0, do: :home, else: :home_keeper
      victim = CodingAgentFramework.parts(sup)[key]
      tree = Process.monitor(sup)
      Process.exit(victim, :kill)
      assert_receive {:DOWN, ^tree, :process, _, _}, scaled(10_000)

      next = config(home)

      again =
        case CodingAgentFramework.start_link(next) do
          {:ok, again} -> again
          other -> flunk("round #{n}: #{inspect(other)}")
        end

      Process.unlink(again)
      on_exit(fn -> stop(again) end)

      assert {:refused, {:home_held, %{instance: instance}}} =
               CodingAgentFramework.start_link(config(home))

      assert instance == next.instance
      again
    end)
  end

  @tag :capture_log
  test "a start of the same name made as its holder is killed waits for it and its keeper",
       ctx do
    a = config(Path.join(ctx.dir, "home"))
    sup = start(a)
    [holder, keeper] = Home.Lock.whereis(a.instance)
    assert {holder, keeper} == {holder(sup), CodingAgentFramework.parts(sup).home_keeper}
    Process.exit(holder, :kill)

    again = start(a)
    refute Process.alive?(keeper)

    assert Home.Lock.whereis(a.instance) == [
             holder(again),
             CodingAgentFramework.parts(again).home_keeper
           ]
  end

  # A second VM on this host holds the home by the same take as a start's first step, then dies
  # with no cleanup. A cold VM's boot and its first eval are work a loaded host lengthens, so
  # their bounds are scaled by the load the suite read (F-238).
  @tag timeout: scaled(90_000)
  test "a home held by another VM refuses a start, and is taken once that VM dies", ctx do
    home = Path.join(ctx.dir, "home")
    {a, b} = {config(home), config(home)}
    paths = Enum.flat_map(:code.get_path(), &[~c"-pa", &1])

    {:ok, peer, _node} =
      :peer.start(%{connection: :standard_io, args: paths, wait_boot: scaled(45_000)})

    on_exit(fn ->
      try do
        :peer.stop(peer)
      catch
        :exit, _ -> :ok
      end
    end)

    vm = List.to_string(:peer.call(peer, :os, :getpid, [], scaled(10_000)))

    # The holder is spawned in the peer and lives on; the call answers once it holds the home,
    # so the test waits on that answer, not on a file it polls for 5 s (F-238).
    code = """
    me = self()

    spawn(fn ->
      send(me, {:taken, CodingAgentFramework.Home.Lock.take(config)})
      receive do: (:never -> :ok)
    end)

    receive do
      {:taken, taken} -> taken
    after
      bound -> :late
    end
    """

    bound = scaled(10_000)
    args = [code, [config: a, bound: bound]]
    assert {{:ok, _}, _} = :peer.call(peer, Code, :eval_string, args, bound + 5_000)

    assert {:refused, {:home_held, %{instance: instance, os_pid: ^vm}}} =
             CodingAgentFramework.start_link(b)

    assert instance == a.instance

    # A hard death: the operating system gives the lock back as the VM goes.
    kill(vm, "-KILL")

    assert {:ok, :gone} =
             await(fn -> if alive?(vm), do: :alive, else: {:ok, :gone} end, scaled(5_000))

    start(b)
    assert record(b) =~ "os_pid #{System.pid()}\n"
  end

  # Two starts at the same instant on a home no tree has started on: one takes the home, and the
  # other is refused by the lock before it opens the home's database (F-214's new-2).
  # Up to 25 rounds. A loaded host starts a tree in seconds, so past 30 s the third round or a
  # later one is the last.
  test "two starts at once on a new home give one tree and one refusal", ctx do
    started = System.monotonic_time(:millisecond)

    Enum.reduce_while(1..25, :ok, fn n, :ok ->
      race(Path.join(ctx.dir, "race-#{n}"))
      long? = System.monotonic_time(:millisecond) - started > 30_000
      {if(n >= 3 and long?, do: :halt, else: :cont), :ok}
    end)
  end

  defp race(home) do
    tasks =
      for c <- [config(home), config(home)] do
        Task.async(fn ->
          receive do
            :go ->
              with {:ok, sup} <- CodingAgentFramework.start_link(c) do
                Process.unlink(sup)
                {:ok, sup}
              end
          end
        end)
      end

    Enum.each(tasks, &send(&1.pid, :go))

    case Task.await_many(tasks, scaled(10_000)) do
      [{:ok, sup}, {:refused, {:home_held, _}}] -> stop(sup)
      [{:refused, {:home_held, _}}, {:ok, sup}] -> stop(sup)
      other -> flunk("one tree and one refusal on #{home}, got #{inspect(other)}")
    end
  end
end
