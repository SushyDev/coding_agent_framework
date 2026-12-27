defmodule CodingAgentFramework.Deploy.SwitchTest do
  # F-891, unit 6a: a switch of a node, on a "host" that is this machine behind a stand-in ssh. `uname`,
  # `systemctl` and `launchctl` are stand-ins too, so both systems' scripts run on each. The test plays the
  # keeper and the link: each wait runs the next step of a list.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Deploy.Switch
  alias CodingAgentFramework.Host

  doctest CodingAgentFramework.Deploy.Switch

  @a String.duplicate("a", 40)
  @b String.duplicate("b", 40)
  @c String.duplicate("c", 40)

  setup do
    dir = test_dir()
    on_exit(fn -> end_recorded(dir) end)
    bin = Path.join(dir, "bin")
    for path <- [bin, "#{dir}/pids", "#{dir}/node/releases"], do: File.mkdir_p!(path)
    {_, 0} = System.cmd(program!(:mkfifo), [Path.join(dir, "quiet")])

    script(Path.join(dir, "ssh"), """
    [ ! -e "#{dir}/away" ] || exit 255
    for word; do last=$word; done
    echo "a line of the host's own"
    PATH="#{bin}:$PATH" exec "#{program!(:sh)}" -c "$last"
    """)

    script(Path.join(bin, "uname"), ~s(cat "#{dir}/os"))

    # It says so when it was given a copy of the lock.
    script(Path.join(bin, "systemctl"), """
    case "$*" in
      *is-active*) cat "#{dir}/active" ;;
      *show*) cat "#{dir}/loaded"; [ ! -e "#{dir}/no-systemd" ] ;;
      *)
        echo "$*" >> "#{dir}/asked"
        if { : >&9; } 2>/dev/null; then echo "has the lock" >> "#{dir}/asked"; fi
        [ ! -e "#{dir}/no-start" ] || { echo "no such job"; exit 1; } ;;
    esac
    """)

    script(Path.join(bin, "launchctl"), ~s(cat "#{dir}/job" 2>/dev/null))

    {:ok, link} = Agent.start_link(fn -> down() end)
    host = Host.ssh("box", Path.join(dir, "ssh"), "box", program!(:kill))
    c = %{dir: dir, bin: bin, link: link, programs: programs(host)}
    for {name, text} <- [os: "Linux", loaded: "loaded", active: "active"], do: put(c, name, text)
    for commit <- [@a, @b], do: File.mkdir_p!(node(c, "releases/#{commit}"))
    c
  end

  describe "the script" do
    test "names a first release, and starts a service that has ended", c do
      put(c, :active, "failed")
      assert switch(c, @b, [hello(c, @b)]) == {:ok, :running}
      assert %{current: @b, previous: nil, began: []} = read(c)
      assert asked(c) == ["--user --no-block restart caf-node.service"]
    end

    test "keeps a good release as the way back, and sets the count to zero", c do
      runs(c, @a, good: true, count: 1)
      File.write!(node(c, "failed"), @b <> "\n")
      assert switch(c, @b, [hello(c, @b)]) == {:ok, :running}

      assert read(c) == %{
               current: @b,
               previous: @a,
               failed: nil,
               began: [@a, "boot-1", "0", "s1"]
             }
    end

    test "never makes a release that is not good the way back", c do
      runs(c, @a)
      link(c, "previous", @c)
      File.write!(node(c, "failed"), @c <> "\n")
      assert switch(c, @b, [hello(c, @b)]) == {:ok, :running}
      assert %{current: @b, previous: @c, failed: @c} = read(c)
    end

    test "asks nothing of a service that runs this release", c do
      runs(c, @b)
      hello(c, @b).()
      assert switch(c, @b, []) == {:ok, :running}
      assert asked(c) == []
    end

    test "starts this release again when somebody stopped it", c do
      for {name, change} <- [
            stopped: fn -> put(c, :active, "inactive") end,
            leaving: fn -> File.write!(node(c, "clean"), "s1\n") end,
            not_open: fn -> File.rm!(node(c, "open")) end
          ] do
        File.rm(Path.join(c.dir, "asked"))
        File.rm(node(c, "clean"))
        put(c, :active, "active")
        runs(c, @b)
        hello(c, @b).()
        change.()
        # The hello of before is of the node that left.
        assert {name, switch(c, @b, [], hello: 50)} == {name, {:unknown, {:no_hello, @b}}}
        assert {name, asked(c)} == {name, ["--user --no-block start caf-node.service"]}
        assert {name, switch(c, @b, [hello(c, @b)])} == {name, {:ok, :running}}
      end
    end

    test "finishes a switch that was cut after its rename", c do
      runs(c, @a, good: true)
      link(c, "current", @b)
      assert switch(c, @b, [hello(c, @b)]) == {:ok, :running}
      assert %{current: @b, previous: nil} = read(c)
      assert asked(c) == ["--user --no-block restart caf-node.service"]
    end

    test "changes nothing when it refuses", c do
      runs(c, @a, good: true)
      before = read(c)

      refuses = fn answer, change, undo ->
        change.()
        assert switch(c, @b, []) == answer
        undo.()
        assert {read(c), asked(c)} == {before, []}
      end

      loaded = fn -> put(c, :loaded, "loaded") end
      systemd = Path.join(c.dir, "no-systemd")
      lock = node(c, "lock")
      flock = Path.join(c.bin, "flock")
      away = Path.join(c.dir, "away")

      put(c, :loaded, "not-found")
      refuses.({:refused, {:no_service, "caf-node.service"}}, fn -> :ok end, loaded)

      no_bus = fn ->
        put(c, :loaded, "no bus")
        File.touch!(systemd)
      end

      refuses.({:refused, {:no_systemd, "no bus"}}, no_bus, fn ->
        loaded.()
        File.rm!(systemd)
      end)

      refuses.({:refused, :no_lock}, fn -> File.mkdir!(lock) end, fn -> File.rmdir!(lock) end)

      held = fn -> script(flock, ~s([ "$*" = "-w 30 9" ] && exit 1)) end
      refuses.({:refused, {:lock_held, 30_000}}, held, fn -> File.rm!(flock) end)
      refuses.({:unknown, :no_answer}, fn -> File.touch!(away) end, fn -> File.rm!(away) end)

      assert switch(c, @c, []) == {:refused, {:not_built, @c}}
      assert switch(c, "../x", []) == {:refused, {:bad, :commit}}
      assert {read(c), asked(c)} == {before, []}
    end

    test "says what systemd said when it takes no start", c do
      File.touch!(Path.join(c.dir, "no-start"))
      assert switch(c, @b, []) == {:unknown, {:not_asked, "no such job"}}
      assert %{current: @b} = read(c)
    end
  end

  describe "on macOS" do
    setup c do
      put(c, :os, "Darwin")
      runs(c, @a, good: true)
      c
    end

    test "ends the keeper of this home, which launchd starts again", c do
      {port, pid} = process(c, "caf-node-keeper", c.dir)
      job(c, "running", pid)
      assert switch(c, @b, [hello(c, @b)]) == {:ok, :running}
      assert_receive {^port, {:data, "asked to stop\n"}}, scaled(10_000)
      assert %{current: @b, previous: @a} = read(c)
    end

    test "sends no signal to another process, nor to the keeper of another home", c do
      for {name, home} <- [{"other", c.dir}, {"caf-node-keeper", c.dir <> "2"}] do
        {port, pid} = process(c, name, home)
        job(c, "running", pid)
        assert switch(c, @b, []) == {:unknown, :no_keeper}
        assert Port.info(port)
        refute_received {^port, {:data, _}}
        link(c, "current", @a)
      end
    end

    test "leaves a job that runs nothing to launchd", c do
      job(c, "not running", nil)
      assert switch(c, @b, [hello(c, @b)]) == {:ok, :running}
    end

    test "refuses by name with no job, and with no pid of one that runs", c do
      before = read(c)
      assert switch(c, @b, []) == {:refused, {:no_service, "org.caf.node"}}
      job(c, "running", nil)
      assert switch(c, @b, []) == {:refused, :no_pid}
      assert read(c) == before
    end
  end

  describe "the wait" do
    test "OldHello: a hello of before the call is no yes, though it names the release", c do
      runs(c, @a, good: true)
      hello(c, @b).()
      assert switch(c, @b, [], hello: 50) == {:unknown, {:no_hello, @b}}
      assert switch(c, @b, [hello(c, @b)]) == {:ok, :running}
    end

    test "goes on after a hello of another release while the folder names ours", c do
      runs(c, @a, good: true)
      assert switch(c, @b, [hello(c, @a), hello(c, @b)]) == {:ok, :running}
    end

    test "ends when a later switch named another, unless that one was switched back", c do
      named = fn commit ->
        fn ->
          link(c, "current", commit)
          hello(c, @c).()
        end
      end

      assert switch(c, @b, [named.(@c)]) == {:refused, {:replaced_by, @c}}
      assert switch(c, @b, [named.(@b), hello(c, @b)]) == {:ok, :running}
    end

    test "says where a release that failed went back to, or that there is nothing before it", c do
      gave_up = fn current ->
        fn ->
          link(c, "current", current)
          File.write!(node(c, "failed"), @b <> "\n")
          hello(c, @a).()
        end
      end

      assert switch(c, @b, [gave_up.(@a)]) == {:refused, {:went_back, @a}}
      assert switch(c, @b, [gave_up.(@b)]) == {:refused, {:keeps_failing, @b}}
    end

    test "reads the folder at its end too, when no hello came", c do
      gave_up = fn ->
        link(c, "current", @a)
        File.write!(node(c, "failed"), @b <> "\n")
      end

      assert switch(c, @b, [gave_up], hello: 50) == {:refused, {:went_back, @a}}
    end

    test "says so when the release answers and the link does not work", c do
      old = fn -> say(c, %{state: {:old, 1, @b}, commit: @b, hello: make_ref()}) end
      assert switch(c, @b, [old], hello: 50) == {:unknown, {:link, {:old, 1, @b}}}
    end

    test "ends with the caller's own answer when there is nothing to wait for", c do
      assert switch(c, @b, [fn -> {:unknown, :no_instance} end]) == {:unknown, :no_instance}
    end

    test "a link that is not to be read refuses the switch before it changes anything", c do
      opts = [programs: c.programs, home: c.dir, commit: @b, wait: fn _ -> flunk("it waits") end]
      assert Switch.run([link: fn -> {:refused, :ended} end] ++ opts) == {:refused, :ended}
      assert %{current: nil} = read(c)
    end
  end

  # Each wait takes the next of `steps`; with none left it lasts as long as it may.
  defp switch(c, commit, steps, opts \\ []) do
    {:ok, left} = Agent.start_link(fn -> steps end)

    wait = fn ms ->
      case Agent.get_and_update(left, &Enum.split(&1, 1)) do
        [step] ->
          with {:unknown, _} = answer <- step.(), do: answer, else: (_ -> :ok)

        [] ->
          receive do
          after
            ms -> :ok
          end
      end
    end

    link = fn -> {:ok, Agent.get(c.link, & &1)} end
    base = [programs: c.programs, home: c.dir, commit: commit, link: link, wait: wait]
    Switch.run(Keyword.merge([hello: 20_000] ++ base, opts))
  end

  defp down, do: %{state: :down, commit: nil, hello: nil}
  defp say(c, link), do: Agent.update(c.link, fn _ -> link end)

  defp hello(c, commit),
    do: fn -> say(c, %{state: :up, commit: commit, hello: make_ref()}) end

  # As the keeper and the node leave the folder while `commit` runs.
  defp runs(c, commit, opts \\ []) do
    link(c, "current", commit)
    File.write!(node(c, "began"), "#{commit} boot-1 #{opts[:count] || 0} s1\n")
    File.write!(node(c, "open"), "")
    if opts[:good], do: File.write!(node(c, "releases/#{commit}/good"), "")
  end

  # What `launchctl print` says of a job: the lines of its parts have the same names, and one tab more.
  defp job(c, state, pid) do
    pid = if pid, do: "\tpid = #{pid}\n", else: ""

    put(c, :job, """
    system/org.caf.node = {
    \tactive count = 1
    \tpart = {
    \t\tstate = running
    \t\tpid = 1
    \t}
    \tstate = #{state}
    #{pid}\tspawn type = daemon (3)
    \tresource coalition = {
    \t\tID = 7
    \t\tstate = active
    \t}
    }\
    """)
  end

  # A process with this name and home on its command line, which says when it is asked to stop.
  defp process(c, name, home) do
    path = Path.join(c.dir, name)

    script(path, """
    : 2>/dev/null > "#{c.dir}/pids/$$" || exit 0
    trap 'echo asked to stop; exit 0' TERM
    echo ready
    read -r -t #{stand_in_idle()} _ <> "#{c.dir}/quiet"
    """)

    opts = [:binary, :exit_status, args: [path, home, "bin/app"]]
    port = Port.open({:spawn_executable, program!(:bash)}, opts)
    assert_receive {^port, {:data, "ready\n"}}, scaled(10_000)
    {:os_pid, pid} = Port.info(port, :os_pid)
    {port, pid}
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

  defp asked(c) do
    case File.read(Path.join(c.dir, "asked")) do
      {:ok, text} -> String.split(text, "\n", trim: true)
      {:error, :enoent} -> []
    end
  end

  defp link(c, name, commit) do
    File.rm(node(c, name))
    File.ln_s!("releases/#{commit}", node(c, name))
  end

  defp put(c, name, text), do: File.write!(Path.join(c.dir, Atom.to_string(name)), text <> "\n")
  defp node(c, path), do: Path.join([c.dir, "node", path])

  defp script(path, text) do
    File.write!(path, "#!#{program!(:bash)}\n" <> text)
    File.chmod!(path, 0o755)
  end
end
