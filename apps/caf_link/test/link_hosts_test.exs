defmodule CodingAgentFramework.LinkHostsTest do
  # One host's failures and the others. No host is dialed: ssh is a script that ends at once.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestLog

  import CodingAgentFramework.LinkPair, only: [row: 1]

  alias CodingAgentFramework.{Host, Link, TestHost}
  alias CodingAgentFramework.Link.Hosts

  setup do
    dir = TestHost.test_dir()
    ssh = Path.join(dir, "ssh")
    File.write!(ssh, "#!#{TestHost.program!(:sh)}\nexit 255\n")
    File.chmod!(ssh, 0o755)
    %{dir: dir, ssh: Host.ssh("box", ssh, "box", TestHost.program!(:kill), options: [])}
  end

  defp host(c, name, more \\ []) do
    none = fn _, _ -> {:ok, [], []} end

    Keyword.merge(
      [
        host: name,
        link: [
          path: Path.join(c.dir, "#{name}.db"),
          commit: "c1",
          apply: none,
          lost: none,
          passed: none
        ],
        # It dials once: a wait ends only when the test says so.
        carrier: [host: c.ssh, nc: "/nc", socket: "/s", reaper: nil, timer: fn _, _ -> :ok end]
      ],
      more
    )
  end

  # Two restarts in a minute, so the third end spends the budget however slow the host is.
  defp hosts(hosts, seconds \\ 60) do
    me = self()

    start_supervised!(
      {Hosts,
       hosts: hosts,
       restarts: %{max_restarts: 2, max_seconds: seconds},
       clock: fn -> 7 end,
       notify: &send(me, {:hosts, &1})}
    )
  end

  defp parts(hosts, host) do
    for part <- [:heard, :link, :reads, :carrier] do
      {:ok, pid} = TestHost.await(fn -> Hosts.part(hosts, host, part) end)
      pid
    end
  end

  defp up(name), do: assert_receive({:hosts, {^name, :running}}, TestHost.scaled(5_000))

  # Ends a host's Link and waits until the next one is there, or the host is down.
  defp crash(hosts, host, reason) do
    [_, link, _, _] = parts(hosts, host)
    Process.exit(link, reason)

    TestHost.await(fn ->
      case Hosts.part(hosts, host, :link) do
        {:ok, ^link} -> :not_yet
        {:ok, next} -> {:ok, next}
        {:refused, {:ended, _, _} = ended} -> {:ok, ended}
        refused -> refused
      end
    end)
  end

  test "a host that a person takes back is dialed at once", c do
    me = self()
    timer = fn message, _ms -> send(me, {:timer, message}) end
    ssh = [host: c.ssh, nc: "/nc", socket: "/s", reaper: nil, timer: timer]
    links = hosts([host(c, "mac", carrier: ssh)])
    [_, link, _, carrier] = parts(links, "mac")
    wait = TestHost.scaled(5_000)
    assert_receive {:timer, {:dial, _} = dial}, wait
    {:ok, []} = Link.remove(link, fn _db, orders -> {:ok, orders, []} end)
    send(carrier, dial)

    removed = fn ->
      if TestHost.state_of(carrier).dial == :removed, do: {:ok, 1}, else: :not_yet
    end

    {:ok, 1} = TestHost.await(removed)
    refute_received {:timer, {:dial, _}}

    instead = %{kind: "end", body: %{}}
    {:ok, 1} = Link.take_back(link, instead, fn _db, first -> {:ok, [], first, []} end)
    # It dialed, and waits for the next time.
    assert_receive {:timer, {:dial, _}}, wait
  end

  test "a host that spends its budget stays down, and no other sees it", c do
    links = hosts([host(c, "mac"), host(c, "linux")])
    up("linux")
    up("mac")
    others = parts(links, "linux")
    {:ok, link} = Hosts.part(links, "mac", :link)
    {:ok, [1]} = Link.write(link, [row("start")])

    log =
      capture_log(fn ->
        for _ <- 1..2 do
          assert {:ok, pid} = crash(links, "mac", :kill)
          assert is_pid(pid)
        end

        # What a reason holds may be a person's text.
        assert {:ok, {:ended, {:link, :boom}, 7}} = crash(links, "mac", {:boom, "a text"})
        assert_receive {:hosts, {"mac", :ended}}, TestHost.scaled(5_000)
      end)

    [line] = for line <- String.split(log, "\n"), line =~ "link: mac is down", do: line
    assert line =~ "its parts ended more than 2 times in 60 s; last: link, :boom."
    refute line =~ "a text"

    assert {:ok, %{"mac" => {:ended, {:link, :boom}, 7}, "linux" => :running}} = Hosts.read(links)
    assert Process.alive?(links)
    # Only the other host's group runs: no supervisor started this one again.
    assert %{active: 1} = DynamicSupervisor.count_children(TestHost.state_of(links).sup)
    assert parts(links, "linux") == others
    assert Enum.all?(others, &Process.alive?/1)

    # Only a request starts it again, and what was written waits for the node.
    assert Hosts.start(links, "box", 7) == {:refused, :unknown_host}
    assert Hosts.start(links, "linux", 7) == {:refused, :running}
    assert Hosts.start(links, "mac", 7) == :ok
    [_, link, _, _] = parts(links, "mac")
    assert {:ok, %{waiting: %{rows: 1}}} = Link.status(link)

    # Each start of a part is told, also those of the supervisor's own restarts.
    for _ <- 1..4,
        do: assert_receive({:hosts, {"mac", {:link, :started}}}, TestHost.scaled(5_000))

    refute_received {:hosts, {"mac", {:link, :started}}}
  end

  test "a host whose store does not open is down from the start, and comes up once it does", c do
    file = Path.join(c.dir, "mac.db")
    File.write!(file, String.duplicate("no database ", 100))

    log =
      capture_log(fn ->
        links = hosts([host(c, "mac"), host(c, "linux")])
        up("linux")
        send(self(), {:links, links})
      end)

    assert_received {:links, links}
    # "linux" is started first, by its name; the read comes behind the start of "mac".
    assert_receive {:hosts, {"mac", :ended}}, TestHost.scaled(5_000)

    assert {:ok, %{"mac" => {:ended, {:link, :sqlite}, 7}, "linux" => :running}} =
             Hosts.read(links)

    assert Hosts.part(links, "mac", :link) == {:refused, {:ended, {:link, :sqlite}, 7}}
    assert is_binary(log)

    capture_log(fn ->
      # The clock stands still, and yet this is another end (HostDown.tla).
      assert Hosts.start(links, "mac", 7) == {:refused, {:ended, {:link, :sqlite}, 8}}
    end)

    # It would start now, but not for one who read the first end.
    File.rm!(file)
    assert Hosts.start(links, "mac", 7) == {:refused, {:ended, {:link, :sqlite}, 8}}
    assert {:ok, %{"mac" => {:ended, _, 8}}} = Hosts.read(links)
    assert Hosts.start(links, "mac", 8) == :ok
    assert {:ok, %{"mac" => :running}} = Hosts.read(links)
  end

  # A host that is off is no host that is down (F-958): a dial that fails ends none of the three
  # processes that the budget counts.
  test "a host that refuses every connection for longer than the budget's window stays up", c do
    me = self()
    again = fn dial, _ms -> send(me, {:again, self(), dial}) end
    host = host(c, "mac")
    host = Keyword.update!(host, :carrier, &Keyword.put(&1, :timer, again))
    links = hosts([host], 1)
    up("mac")
    before = parts(links, "mac")

    # Each failed dial asks for the next one, which is let go at once.
    began = System.monotonic_time(:millisecond)

    dials =
      Enum.reduce_while(Stream.iterate(1, &(&1 + 1)), 0, fn n, _ ->
        assert_receive {:again, carrier, dial}, TestHost.scaled(5_000)
        send(carrier, dial)
        over = System.monotonic_time(:millisecond) - began > 2_000 and n > 10
        if over, do: {:halt, n}, else: {:cont, n}
      end)

    assert dials > 10
    assert parts(links, "mac") == before
    assert {:ok, %{"mac" => :running}} = Hosts.read(links)
    refute_received {:hosts, {"mac", :ended}}
  end

  test "its own start waits for no host", c do
    me = self()

    # `Heard` asks for its first timer as it starts, and this one holds that start up.
    held = fn _, _ ->
      send(me, {:starting, self()})
      receive do: (:go -> :ok)
    end

    links = hosts([host(c, "mac", heard: [timer: held])])
    assert_receive {:starting, heard}, TestHost.scaled(5_000)
    refute_received {:hosts, {"mac", :running}}
    send(heard, :go)
    up("mac")
    assert {:ok, %{"mac" => :running}} = Hosts.read(links)
  end

  test "a group that was gone before it was watched is down, with its reason not known", c do
    links = hosts([host(c, "mac")])
    up("mac")
    parts(links, "mac")
    [mon] = for {mon, {"mac", :group}} <- TestHost.state_of(links).mons, do: mon
    # What a monitor on a process that is gone gives.
    capture_log(fn ->
      send(links, {:DOWN, mon, :process, self(), :noproc})
      assert {:ok, %{"mac" => {:ended, :not_known, 7}}} = Hosts.read(links)
    end)
  end

  # The messages of an end, in the order the test gives. The real ones come from two processes, so
  # no test can order them. The host's processes run on.
  defp ends(links, order) do
    mons = Map.new(TestHost.state_of(links).mons, fn {mon, watched} -> {watched, mon} end)
    [_, link, _, _] = parts(links, "mac")
    of = %{group: {"mac", :group}, link: {"mac", :link, link}}
    # So all of them are there before it reads the first.
    :sys.suspend(links)
    for {who, why} <- order, do: send(links, {:DOWN, mons[of[who]], :process, link, why})
    :sys.resume(links)
  end

  test "the reason is the last part's, also when the group's end is read before it", c do
    links = hosts([host(c, "mac")])
    up("mac")
    {:ok, _} = crash(links, "mac", :kill)

    log =
      capture_log(fn ->
        ends(links, group: :shutdown, link: {:boom, "a text"})
        assert Hosts.read(links) == {:ok, %{"mac" => {:ended, {:link, :boom}, 7}}}
      end)

    assert log =~ "last: link, :boom."
    refute log =~ "a text"
  end

  test "a part whose end does not come leaves the reason before it, and holds up nothing", c do
    links = hosts([host(c, "mac")])
    up("mac")
    {:ok, _} = crash(links, "mac", :kill)

    capture_log(fn ->
      ends(links, group: :shutdown)
      assert Hosts.read(links) == {:ok, %{"mac" => {:ended, {:link, :killed}, 7}}}
    end)
  end

  test "a stop ends every part before it returns", c do
    links = hosts([host(c, "mac"), host(c, "linux")])
    up("linux")
    up("mac")
    pids = parts(links, "mac") ++ parts(links, "linux")
    :ok = stop_supervised!(Hosts)
    refute Enum.any?(pids, &Process.alive?/1)
  end
end
