defmodule CodingAgentFramework.TestHostTest do
  # F-326: a wait ends only on the state it waits for. A part's read answers `{:ok, state}` for
  # every state, so a check that passes it through answers `{:ok, :wrong}` before the wanted one.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  # A bound that is to pass: nothing the test waits for comes.
  @subject_passes 50

  # A check that answers each of `answers` in turn, then the last one again.
  defp answering(answers) do
    {:ok, agent} = Agent.start_link(fn -> answers end)

    check = fn ->
      Agent.get_and_update(agent, fn
        [last] -> {last, [last]}
        [next | rest] -> {next, rest}
      end)
    end

    {check, agent}
  end

  defp left(agent), do: Agent.get(agent, & &1)

  test "a check that answers {:ok, :wrong} then {:ok, :wanted} ends on :wanted only" do
    {check, agent} = answering([{:ok, :wrong}, {:ok, :wrong}, {:ok, :wanted}])
    assert {:ok, :wanted} = await(check, &(&1 == :wanted))
    assert left(agent) == [{:ok, :wanted}]

    {check, _} = answering([{:ok, :wrong}, {:ok, :wanted}])
    assert {:ok, :wanted} = await(check, &(&1 == :wanted), scaled(5_000))
  end

  # F-769: a wait that passes its bound fails the test, so an answer the caller drops never
  # passes a test with nothing checked.
  test "a wanted state never answered fails the test with the bound and the last answer" do
    {check, _} = answering([{:ok, :wrong}])

    assert_raise ExUnit.AssertionError, ~r/not done within 50 ms.*\{:ok, :wrong\}/, fn ->
      await(check, &(&1 == :wanted), @subject_passes)
    end

    {check, _} = answering([{:ok, :wrong}, nil])

    assert_raise ExUnit.AssertionError, ~r/\{:ok, :wrong\}/, fn ->
      await(check, &(&1 == :wanted), @subject_passes)
    end
  end

  test "await_or_timeout answers the last answer at its bound, for what may not come" do
    {check, _} = answering([{:ok, :wrong}])
    assert {:timeout, {:ok, :wrong}} = await_or_timeout(check, &(&1 == :wanted), @subject_passes)
    assert {:timeout, :not_yet} = await_or_timeout(fn -> :not_yet end, @subject_passes)
    {check, _} = answering([:not_yet, {:ok, :came}])
    assert {:ok, :came} = await_or_timeout(check, scaled(5_000))
  end

  # F-769: `true` is never done, so a check answering it could only pass its bound.
  test "a check that answers a bare true raises at once, and says what to answer" do
    for wait <- [&await(&1, scaled(5_000)), &await_or_timeout(&1, scaled(5_000))] do
      assert_raise ArgumentError, ~r/answer \{:ok, value\} when done/, fn ->
        wait.(fn -> true end)
      end
    end
  end

  test "with no wanted, the first {:ok, _} ends the wait, as the check's own contract" do
    {check, _} = answering([:not_yet, {:ok, :first}, {:ok, :second}])
    assert {:ok, :first} = await(check)
    {check, _} = answering([{:ok, :first}, {:ok, :second}])
    assert {:ok, :first} = await(check, scaled(5_000))
  end

  # F-955: a part busy past `:sys.get_state/1`'s own bound is not seen here, only that the state
  # is read after what this process sent before.
  test "state_of answers the part's state after the messages sent before it" do
    {:ok, server} = Agent.start_link(fn -> 0 end)
    Agent.cast(server, &(&1 + 1))
    assert state_of(server) == 1
  end

  test "a cued wait ends on the wanted state only, read after each cue was handled" do
    {:ok, server} = Agent.start_link(fn -> 0 end)
    cue = fn -> Agent.cast(server, &(&1 + 1)) end

    check = fn ->
      case Agent.get(server, & &1) do
        cues when cues < 3 -> {:ok, {:wrong, cues}}
        cues -> {:ok, {:wanted, cues}}
      end
    end

    assert {:ok, {:wanted, 3}} = await_cued(server, cue, check, &match?({:wanted, _}, &1))

    assert {:ok, {:wrong, 4}} =
             await_cued(server, cue, fn -> {:ok, {:wrong, 4}} end, scaled(1_000))

    assert_raise ExUnit.AssertionError, ~r/not done within 50 ms/, fn ->
      await_cued(server, cue, fn -> {:ok, :wrong} end, &(&1 == :wanted), @subject_passes)
    end
  end

  # F-342: the suite's timeout is ExUnit's 60 s grown by the factor the suite read, never less.
  test "the per-test timeout is 60 s at no load, never less, and never :infinity" do
    assert test_timeout(1) == 60_000

    # `:infinity` is an atom, and an atom sorts above every number, so `>=` alone would pass it.
    timeouts = Enum.map(1..20, &test_timeout/1)
    assert Enum.all?(timeouts, &(is_integer(&1) and &1 >= 60_000))

    # The one this suite runs with is the factor's it read.
    timeout = ExUnit.configuration()[:timeout]
    assert timeout == test_timeout() and timeout == scaled(60_000)
    assert is_integer(timeout) and timeout >= 60_000
  end

  # F-980: a stand-in that ends while its test still waits reads as an agent that ended.
  test "a stand-in's idle time outlasts the per-test timeout at every load" do
    for scale <- 1..20, do: assert(stand_in_idle(scale) * 1_000 > test_timeout(scale))

    # What the stand-ins of this suite are written with is the factor's it read.
    assert stand_in_idle() * 1_000 > ExUnit.configuration()[:timeout]
    assert echo_tail!(test_dir()) =~ "read -r -t #{stand_in_idle()} l"
  end

  # F-984: a stand-in's shell text goes on at the test's word, and by itself only when no test waits.
  test "a shell wait ends at the test's word, with its directory, or at its bound" do
    sub = Path.join(test_dir(), "sub")
    [began, go] = for name <- ~w(began go), do: Path.join(sub, name)

    # Starts `wait`, does `act` once the script is at it, and answers whether `go` was there after.
    ended = fn wait, act ->
      File.mkdir_p!(sub)
      File.rm(began)
      script = ~s(: > "#{began}"; #{wait}; [ -e "#{go}" ] && echo there || echo absent)
      run = Task.async(fn -> System.cmd(program!(:sh), ["-c", script]) end)
      {:ok, _} = await(fn -> if File.exists?(began), do: {:ok, :began} end, scaled(10_000))
      act.()
      Task.await(run, scaled(20_000))
    end

    assert ended.(shell_until_file(go), fn -> File.write!(go, "") end) == {"there\n", 0}
    assert ended.(shell_while_file(go), fn -> File.rm!(go) end) == {"absent\n", 0}
    assert ended.(shell_until_file(go), fn -> File.rm_rf!(sub) end) == {"absent\n", 0}
    assert ended.(shell_until_file(go, 1), fn -> :ok end) == {"absent\n", 0}

    # With no bound given it is the stand-ins' own.
    for wait <- [shell_until_file(go), shell_while_file(go)],
        do: assert(wait =~ "-lt #{stand_in_idle() * 20} ]")
  end

  # F-457: a host without `/proc` (BSD `ps`) skips the tests tagged `:linux_proc`; Linux runs them.
  test "the :linux_proc tag is excluded only where the stat file is absent" do
    stat = Path.join(test_dir(), "stat")
    assert linux_proc_excludes(stat) == [:linux_proc]

    File.write!(stat, "1 (init) S 0\n")
    assert linux_proc_excludes(stat) == []

    assert linux_proc_excludes() ==
             if(File.exists?("/proc/self/stat"), do: [], else: [:linux_proc])
  end

  # F-1017: another test VM took a port while nothing listened on it, between a service's stop
  # and its next start. A process of its own stands for that VM: the kernel tells neither apart.
  test "a port is its process's until that ends, and a listener's is never given" do
    ip = {127, 0, 0, 1}
    port = free_port()
    ask = fn -> Task.await(Task.async(fn -> keep_port(port) end), scaled(5_000)) end
    assert ask.() == :taken

    # The one who keeps it can listen on it, and stop, and it stays kept.
    assert {:ok, socket} = :gen_tcp.listen(port, ip: ip)
    :ok = :gen_tcp.close(socket)
    assert ask.() == :taken

    {pid, ref} = spawn_monitor(fn -> exit({:port, free_port()}) end)
    assert_receive {:DOWN, ^ref, :process, ^pid, {:port, ended}}, scaled(5_000)

    # A program listens on it and never asked: the port is not given, and not kept either.
    assert {:ok, socket} = :gen_tcp.listen(ended, ip: ip)
    assert keep_port(ended) == :taken
    :ok = :gen_tcp.close(socket)
    assert keep_port(ended) == :kept
  end
end
