defmodule CodingAgentFramework.Deploy.KeeperTest do
  # F-891, unit 6a: the keeper's script of the host module (nix/host/node), run as a service runs it:
  # one start after the other. A release is a folder with a stand-in node. The stand-ins for `mv` and
  # `flock` on the keeper's PATH cut it before one write, and say when it asks for the lock.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Deploy.Folder

  @keeper Path.expand("../../../nix/host/node/caf-node-keeper.sh", __DIR__)
  @a String.duplicate("a", 40)
  @b String.duplicate("b", 40)

  setup do
    dir = test_dir()
    on_exit(fn -> end_recorded(dir) end)
    bin = Path.join(dir, "bin")
    for path <- [bin, Path.join(dir, "pids")], do: File.mkdir_p!(path)
    {_, 0} = System.cmd(program!(:mkfifo), [Path.join(dir, "quiet")])

    script(Path.join(bin, "mv"), """
    #!#{program!(:sh)}
    echo x >> "#{dir}/writes"
    if [ "$(grep -c x "#{dir}/writes")" = "$CUT_AT" ]; then kill -KILL $PPID; exit 1; fi
    exec "#{program!(:mv)}" "$@"
    """)

    script(Path.join(bin, "flock"), """
    #!#{program!(:sh)}
    echo "locking $*"
    exec "#{program!(:flock)}" "$@"
    """)

    # It ends by its record when its keeper was killed. `sleep opened` lasts until the node is open, and
    # says whose sleep it was.
    script(Path.join(bin, "sleep"), """
    #!#{program!(:bash)}
    : 2>/dev/null > "#{dir}/pids/$$" || exit 0
    echo "$1" > "#{dir}/sleeps"
    [ "$1" = opened ] || { read -r -t "$1" _ <> "#{dir}/quiet"; exit 0; }
    for _ in {1..600}; do
      [ ! -e "#{dir}/node/open" ] || break
      read -r -t 0.1 _ <> "#{dir}/quiet"
    done
    echo $PPID > "#{dir}/timer.new"
    "#{program!(:mv)}" "#{dir}/timer.new" "#{dir}/timer"
    """)

    %{dir: dir, home: dir, bin: bin}
  end

  describe "a keeper killed between two of its writes" do
    test "before `began`, the link renamed: the next one starts the release before, at zero", c do
      failing(c, @b, previous: @a)
      assert %{code: 137} = keep(c, cut: 3)
      assert %{current: @a, failed: @b, began: [@b, "boot-1", "1", "s0"]} = read(c)

      assert %{code: 0, out: out} = keep(c)
      assert out =~ "up #{@a}"
      assert %{current: @a, failed: @b, began: [@a, "boot-1", "0", _]} = read(c)
    end

    test "before `began`, with no release before: the next one says the same again", c do
      failing(c, @b)
      assert %{code: 137} = keep(c, cut: 2)
      assert %{current: @b, failed: @b, began: [@b, "boot-1", "1", "s0"]} = read(c)

      assert %{code: 1, out: out} = keep(c)
      assert out =~ "there is none before it"
      assert %{current: @b, failed: @b, began: [@b, "boot-1", "2", _]} = read(c)
    end

    test "before the link: the next one goes back", c do
      failing(c, @b, previous: @a)
      assert %{code: 137} = keep(c, cut: 2)
      assert %{current: @b, failed: @b, began: [@b, "boot-1", "1", "s0"]} = read(c)
      assert %{code: 0} = keep(c)
      assert %{current: @a, failed: @b, began: [@a, "boot-1", "0", _]} = read(c)
    end

    test "before `failed`: nothing changed, and the next one goes back", c do
      failing(c, @b, previous: @a)
      before = read(c)
      assert %{code: 137} = keep(c, cut: 1)
      assert read(c) == before
      assert %{code: 0} = keep(c)
      assert %{current: @a, failed: @b} = read(c)
    end
  end

  test "a release that fails two starts is given up, and the one before runs", c do
    release(c, @a, :once, good: true)
    release(c, @b, :dies)
    link(c, "previous", @a)
    link(c, "current", @b)

    assert %{code: 1} = keep(c)
    assert %{current: @b, failed: nil, began: [@b, _, "0", _]} = read(c)
    assert %{code: 1} = keep(c)
    assert %{current: @b, failed: nil, began: [@b, _, "1", _]} = read(c)
    assert %{code: 0, out: out} = keep(c)
    assert out =~ "#{@b} failed 2 times: back to #{@a}"
    assert %{current: @a, previous: @a, failed: @b, began: [@a, _, "0", _]} = read(c)
  end

  test "what is no failed start is not counted", c do
    release(c, @b, :dies)
    link(c, "current", @b)

    for {began, clean, count} <- [
          {"#{@b} boot-1 1 s0", nil, "2"},
          {"#{@b} boot-0 1 s0", nil, "1"},
          {"#{@b} boot-1 1 s0", "s0", "1"},
          {"#{@b} boot-1 1 s0", "older", "2"},
          {"#{@a} boot-1 1 s0", nil, "0"},
          {"#{@b} boot-1", nil, "0"},
          {"", nil, "0"}
        ] do
      File.write!(node(c, "began"), began <> "\n")
      File.rm(node(c, "clean"))
      if clean, do: File.write!(node(c, "clean"), clean <> "\n")
      keep(c)
      assert {^began, ^clean, %{began: [@b, "boot-1", ^count, _]}} = {began, clean, read(c)}
    end
  end

  test "a release that failed and is good later has no count: one more end does not give it up",
       c do
    failing(c, @b, previous: @a)
    assert Folder.heard(c.home, @b) == :ok
    assert %{code: 1} = keep(c)
    assert %{current: @b, failed: nil, began: [@b, _, "0", _]} = read(c)
  end

  test "with none before it the wait grows to its longest, and a stop ends it at once", c do
    release(c, @b, :dies)
    link(c, "current", @b)

    for {count, wait} <- [{1, 600}, {2, 1200}, {3, 2000}, {40, 2000}] do
      File.write!(node(c, "began"), "#{@b} boot-1 #{count} s0\n")
      port = start(c, env: [{"CAF_KEEPER_WAIT", "600"}, {"CAF_KEEPER_LONGEST", "2000"}])
      said(port, "next start in #{wait} s")
      # The wait holds no lock, so a switch can name another release meanwhile.
      next = "#{count + 1}"
      await(fn -> with %{began: [_, _, ^next, _]} <- read(c), do: {:ok, next} end)
      await(fn -> if free?(c), do: {:ok, :free} end)
      kill(os_pid(port))
      assert %{code: 0, out: out} = ended(port)
      refute out =~ "up "
    end
  end

  test "a node that goes on running does not hold the lock, so a switch gets it", c do
    release(c, @a, :runs)
    link(c, "current", @a)
    port = start(c)
    said(port, "up #{@a}")
    assert free?(c)
    kill(os_pid(port))
    assert %{code: 143} = ended(port)
  end

  test "it decides by what it reads once it has the lock, and a killed holder frees it", c do
    release(c, @a, :once)
    release(c, @b, :once)
    link(c, "current", @a)
    holder = holder(c)
    port = start(c)
    out = said(port, "locking -w 60 9")
    link(c, "current", @b)
    kill(os_pid(holder), "-KILL")
    assert %{code: 0, out: out} = ended(port, out)
    assert out =~ "up #{@b}"
    refute out =~ "up #{@a}"
  end

  test "a stop is passed on and counts nothing, also when the node must be killed", c do
    for {kind, code, env} <- [{:runs, 143, []}, {:hangs, 137, [{"CAF_KEEPER_STOPS", "1"}]}] do
      release(c, @b, kind)
      link(c, "current", @b)
      File.write!(node(c, "began"), "#{@b} boot-1 1 s0\n")
      port = start(c, env: env)
      said(port, "up #{@b}")
      kill(os_pid(port))
      assert %{code: ^code} = ended(port)
      # The start of `s0` failed, and the one that was asked to stop did not.
      release(c, @b, :dies)
      assert %{began: [_, _, "2", _]} = read(c)
      # It starts at once: the agent that the node left holds no lock of the keeper's.
      assert %{code: 1} = keep(c, env: [{"CAF_KEEPER_WAIT", "0"}])
      assert %{began: [_, _, "2", _]} = read(c)
      File.rm!(node(c, "failed"))
    end
  end

  test "a node that does not open in its time is killed, and that start failed", c do
    release(c, @b, :silent)
    link(c, "current", @b)
    assert %{code: 137, out: out} = keep(c, env: [{"CAF_KEEPER_OPENS", "1"}])
    assert out =~ "the node did not open in 1 s"
    release(c, @b, :dies)
    keep(c)
    assert %{began: [_, _, "1", _]} = read(c)
  end

  test "a node that opened is not killed after that time, and its word goes with it", c do
    release(c, @b, :past_its_time)
    link(c, "current", @b)
    assert %{code: 7} = keep(c, env: [{"CAF_KEEPER_OPENS", "opened"}])
    refute File.exists?(node(c, "open"))
  end

  describe "a keeper that is killed alone" do
    test "takes its node with it, and leaves the agent; the next one starts the same release",
         c do
      release(c, @a, :once, good: true)
      release(c, @b, :runs)
      link(c, "previous", @a)
      link(c, "current", @b)
      port = start(c)
      said(port, "up #{@b}")
      agent = c.dir |> Path.join("agent") |> File.read!() |> String.trim() |> String.to_integer()

      {files, _} =
        System.cmd(program!(:lsof), ["-n", "-P", "-p", "#{agent}"], stderr_to_stdout: true)

      # The agent may not have opened its own `quiet` yet. The keeper's pipe has no name by now.
      assert files =~ ~r/ #{agent} .*bash/
      for own <- ["node/running", "node/.pipe", "node/lock"], do: refute(files =~ own)
      for line <- String.split(files, "\n"), line =~ "FIFO", do: assert(line =~ "quiet")
      assert File.exists?(node(c, "open"))
      kill(os_pid(port), "-KILL")
      # Before the next start, which removes it too.
      open? = fn -> File.exists?(node(c, "open")) end
      assert await(fn -> if open?.(), do: :open, else: {:ok, :gone} end) == {:ok, :gone}

      # The stand-in is refused its home while another one runs, as a node is.
      port = start(c)
      out = said(port, "up #{@b}")
      refute out =~ "refused"
      assert %{current: @b, failed: nil, began: [@b, _, "1", _]} = read(c)
      assert {_, 0} = System.cmd(program!(:kill), ["-0", "#{agent}"])
      kill(os_pid(port))
      assert %{code: 143} = ended(port)
    end

    test "in its wait holds up no other: what it waited with has no lock", c do
      release(c, @b, :dies)
      link(c, "current", @b)
      File.write!(node(c, "began"), "#{@b} boot-1 1 s0\n")

      for next <- ["2", "3"] do
        port = start(c, env: [{"CAF_KEEPER_WAIT", "600"}, {"CAF_KEEPER_LONGEST", "600"}])
        await(fn -> with %{began: [_, _, ^next, _]} <- read(c), do: {:ok, next} end)
        sleeps = Path.join(c.dir, "sleeps")
        await(fn -> if File.read(sleeps) == {:ok, "600\n"}, do: {:ok, :sleeps} end)
        kill(os_pid(port), "-KILL")
        File.rm!(sleeps)
      end
    end
  end

  test "with no release named it ends with 3 and starts nothing", c do
    assert %{code: 3} = keep(c)
    release(c, @a, :once)
    assert %{code: 3} = keep(c)
    link(c, "current", @b)
    assert %{code: 3, out: out} = keep(c)
    refute out =~ "up "
  end

  # `commit` is current, and one of its starts failed.
  defp failing(c, commit, opts \\ []) do
    release(c, commit, :dies)
    link(c, "current", commit)

    if previous = opts[:previous] do
      release(c, previous, :once, good: true)
      link(c, "previous", previous)
    end

    File.write!(node(c, "began"), "#{commit} boot-1 1 s0\n")
  end

  # The stand-in node waits on a fifo nobody writes to, for a bounded time.
  defp release(c, commit, kind, opts \\ []) do
    path = node(c, "releases/#{commit}")
    File.mkdir_p!(Path.join(path, "bin"))
    if opts[:good], do: File.write!(Path.join(path, "good"), "")
    open = ~s(: > "#{node(c, "open")}")

    # A node holds its home alone, and what it starts holds nothing of it but may run on.
    home = ~s(exec 7>"#{c.dir}/held"; "#{program!(:flock)}" -n 7 || { echo refused; exit 1; })
    agent = Path.join(c.dir, "agent.sh")

    script(agent, """
    #!#{program!(:bash)}
    : 2>/dev/null > "#{c.dir}/pids/$$" || exit 0
    read -r -t #{stand_in_idle()} _ <> "#{c.dir}/quiet"
    """)

    agent = ~s("#{agent}" 7>&- > /dev/null 2>&1 & echo $! > "#{c.dir}/agent")
    wait = ~s(read -r -t #{stand_in_idle()} _ <> "#{c.dir}/quiet")

    # Until the one that would kill it has decided, and is gone.
    past = fn ->
      """
      for _ in {1..600}; do
        if [ -e "#{c.dir}/timer" ]; then kill -0 "$(< "#{c.dir}/timer")" 2>/dev/null || break; fi
        read -r -t 0.1 _ <> "#{c.dir}/quiet"
      done
      """
    end

    does =
      case kind do
        :dies -> "exit 1"
        :once -> "#{open}; exit 0"
        :runs -> "#{home}; #{agent}; #{open}; echo up #{commit}; #{wait}"
        :hangs -> "#{open}; trap '' TERM; echo up #{commit}; #{wait}"
        :silent -> wait
        :past_its_time -> "#{open}; #{past.()}\nexit 7"
      end

    up = if kind == :once, do: "echo up #{commit}", else: ":"

    script(Path.join(path, "bin/app"), """
    #!#{program!(:bash)}
    : 2>/dev/null > "#{c.dir}/pids/$$" || exit 0
    #{up}
    #{does}
    """)
  end

  defp link(c, name, commit) do
    File.rm(node(c, name))
    File.ln_s!("releases/#{commit}", node(c, name))
  end

  defp read(c) do
    link = fn name ->
      with {:ok, to} <- File.read_link(node(c, name)), do: Path.basename(to), else: (_ -> nil)
    end

    text = fn name ->
      with {:ok, text} <- File.read(node(c, name)), do: String.split(text), else: (_ -> [])
    end

    %{
      current: link.("current"),
      previous: link.("previous"),
      failed: List.first(text.("failed")),
      began: text.("began")
    }
  end

  defp keep(c, opts \\ []), do: c |> start(opts) |> ended()

  defp start(c, opts \\ []) do
    File.rm(Path.join(c.dir, "writes"))

    env =
      [
        {"PATH", c.bin <> ":" <> System.get_env("PATH")},
        {"CUT_AT", to_string(opts[:cut])},
        {"CAF_KEEPER_BOOT", "boot-1"},
        {"CAF_KEEPER_WAIT", "0"}
      ] ++ Keyword.get(opts, :env, [])

    open([@keeper, c.home, "bin/app"], Map.new(env))
  end

  # Holds the lock as a switch does, until it is killed.
  defp holder(c) do
    script(Path.join(c.dir, "holder"), """
    #!#{program!(:bash)}
    : 2>/dev/null > "#{c.dir}/pids/$$" || exit 0
    exec 9>"#{node(c, "lock")}"
    "#{program!(:flock)}" 9
    echo held
    read -r -t #{stand_in_idle()} _ <> "#{c.dir}/quiet"
    """)

    port = open([Path.join(c.dir, "holder")], %{})
    said(port, "held")
    port
  end

  defp open(args, env) do
    env = for {name, value} <- env, do: {to_charlist(name), to_charlist(value)}
    opts = [:binary, :exit_status, :stderr_to_stdout, args: args, env: env]
    Port.open({:spawn_executable, program!(:bash)}, opts)
  end

  defp free?(c) do
    args = ["-n", node(c, "lock"), program!(true)]
    match?({_, 0}, System.cmd(program!(:flock), args))
  end

  # Waits until a port said `text`, and answers all it said.
  defp said(port, text, out \\ "") do
    if out =~ text do
      out
    else
      assert_receive {^port, {:data, more}}, scaled(20_000)
      said(port, text, out <> more)
    end
  end

  defp ended(port, out \\ "") do
    receive do
      {^port, {:data, more}} -> ended(port, out <> more)
      {^port, {:exit_status, code}} -> %{code: code, out: out}
    after
      scaled(20_000) -> flunk("the keeper did not end; it said: #{out}")
    end
  end

  defp os_pid(port), do: port |> Port.info(:os_pid) |> elem(1)
  defp node(c, path), do: Path.join([c.home, "node", path])

  defp script(path, text) do
    File.write!(path, text)
    File.chmod!(path, 0o755)
  end
end
