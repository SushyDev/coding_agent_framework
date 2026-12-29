defmodule CodingAgentFramework.Hosts.BeatTest do
  # F-368: a pool host's beat, pulled over a real ssh connection to the test's own sshd
  # (`TestSshd`), whose "host" is this machine. What the beat reads there is the test's: a proc
  # directory of its own files, a `uname` and a `sysctl` that print what the test says, and a
  # revision file. Each test waits on the beat's announced `{:beat, name, outcome}`.
  use ExUnit.Case, async: true

  doctest CodingAgentFramework.Hosts.Measure
  doctest CodingAgentFramework.Hosts.Beats

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Hosts, Hosts.Beat, Hosts.Beats, Store, TestSshd}

  @subject_timeout 10_000

  @revision "0123456789abcdef"

  setup do
    dir = test_dir()
    sshd = TestSshd.start(Path.join(dir, "sshd"))
    bin = Path.join(dir, "bin")
    proc = Path.join(dir, "proc")
    File.mkdir_p!(bin)
    File.mkdir_p!(Path.join(proc, "pressure"))
    File.ln_s!(program!(:cat), Path.join(bin, "cat"))

    script(bin, "uname", ~s(cat "#{dir}/os"))
    # macOS's `sysctl -n <name>`: each name's value from a file of the test's.
    script(bin, "sysctl", ~s(cat "#{dir}/sysctl/$2"))

    File.write!(Path.join(dir, "os"), "Linux\n")
    cpuinfo = for i <- 0..3, do: "processor\t: #{i}\nmodel name\t: test\n\n"
    File.write!(Path.join(proc, "cpuinfo"), cpuinfo)
    File.write!(Path.join(proc, "loadavg"), "1.50 1.20 0.90 3/400 1234\n")

    File.write!(Path.join(proc, "meminfo"), """
    MemTotal:        8000000 kB
    MemFree:         1000000 kB
    MemAvailable:    6000000 kB
    """)

    psi(proc, "cpu", 12.5)
    psi(proc, "memory", 0.2)
    File.write!(Path.join(dir, "revision"), @revision <> "\n")

    %{dir: dir, sshd: sshd, bin: bin, proc: proc}
  end

  defp script(bin, name, body) do
    path = Path.join(bin, name)
    File.write!(path, "#!#{program!(:sh)}\n#{body}\n")
    File.chmod!(path, 0o755)
  end

  defp psi(proc, file, avg60) do
    File.write!(Path.join([proc, "pressure", file]), """
    some avg10=0.00 avg60=#{:erlang.float_to_binary(avg60, decimals: 2)} avg300=0.00 total=1
    full avg10=0.00 avg60=0.00 avg300=0.00 total=0
    """)
  end

  defp hosts(c, decl \\ %{pool: true}, pool \\ %{}) do
    entry = Map.merge(%{host: c.sshd.host, dir: "/caf", env: [{"PATH", c.bin}]}, decl)

    pool =
      Map.merge(
        %{revision: @revision, interval: 200, timeout: @subject_timeout, expiry: 20_000},
        pool
      )

    opts = [hosts: %{"box" => entry}, dir: Path.join(c.dir, "hosts"), pool: pool]
    start_supervised!({Hosts, opts})
  end

  defp beat(c, hosts, more \\ []) do
    me = self()

    opts = [
      hosts: hosts,
      name: "box",
      proc: c.proc,
      revision: Path.join(c.dir, "revision"),
      notify: &send(me, &1)
    ]

    start_supervised!({Beat, opts ++ more})
  end

  test "a beat writes the measured row, and the next beat moves its times", c do
    hosts = hosts(c)
    beat(c, hosts)

    assert_receive {:beat, "box", {:ok, row}}, scaled(15_000)

    assert %{
             host: "box",
             os: :linux,
             cores: 4,
             memory: 8_192_000_000,
             load: 1.5,
             free_cores: 2,
             free_memory: 6_144_000_000,
             pressure: %{cpu: 12.5, memory: 0.2},
             veto: [],
             revision: @revision
           } = row

    assert row.late_at == row.beat_at + 200 + @subject_timeout
    assert row.expires_at == row.beat_at + 20_000

    assert %{"box" => %{pool: pool}} = Hosts.states(hosts, row.beat_at)
    assert %{beat: ^row, state: :fresh, late: false, expired: false, revision: :expected} = pool

    # A beat on the same millisecond would not show the move, so wait for one that does.
    second = await_later(row.beat_at)
    assert second.expires_at - row.expires_at == second.beat_at - row.beat_at
    assert second.late_at > row.late_at
  end

  defp await_later(at) do
    assert_receive {:beat, "box", {:ok, row}}, scaled(15_000)
    if row.beat_at > at, do: row, else: await_later(at)
  end

  test "a Linux host's cpu or memory pressure over its bound vetoes it, with the reason", c do
    psi(c.proc, "cpu", 61.25)
    psi(c.proc, "memory", 11.5)
    hosts = hosts(c, %{pool: true}, %{cpu: 50.0, memory: 10.0})
    beat(c, hosts)

    assert_receive {:beat, "box", {:ok, row}}, scaled(15_000)
    assert row.veto == [{:cpu, 61.25, 50.0}, {:memory, 11.5, 10.0}]
  end

  test "a Linux host's free memory is no more than its capping cgroups' room", c do
    # The shell's cgroup sits in a slice capped at 4 GB with 1 GB used, under one that is not.
    File.mkdir_p!(Path.join(c.proc, "self"))
    File.write!(Path.join([c.proc, "self", "cgroup"]), "0::/user.slice/user-9.slice/s.scope\n")
    root = Path.join(c.dir, "cgroup")
    caps = [{"user.slice", "max", "5"}, {"user.slice/user-9.slice", "4000000000", "1000000000"}]

    for {dir, max, current} <- caps ++ [{"user.slice/user-9.slice/s.scope", "max", "7"}] do
      File.mkdir_p!(Path.join(root, dir))
      File.write!(Path.join([root, dir, "memory.max"]), max <> "\n")
      File.write!(Path.join([root, dir, "memory.current"]), current <> "\n")
    end

    beat(c, hosts(c), cgroup: root)
    assert_receive {:beat, "box", {:ok, row}}, scaled(15_000)
    assert row.free_memory == 3_000_000_000
  end

  # F-875: a slice full of the file cache of ended jobs read as a host with no memory free.
  test "a capping cgroup's inactive file cache is room, its other cache is used", c do
    File.mkdir_p!(Path.join(c.proc, "self"))
    File.write!(Path.join([c.proc, "self", "cgroup"]), "0::/user.slice\n")
    root = Path.join(c.dir, "cgroup")
    slice = Path.join(root, "user.slice")
    File.mkdir_p!(slice)
    File.write!(Path.join(slice, "memory.max"), "4000000000\n")
    File.write!(Path.join(slice, "memory.current"), "3900000000\n")
    stat = "anon 900000000\nfile 3000000000\ninactive_file 2100000000\nactive_file 900000000\n"
    File.write!(Path.join(slice, "memory.stat"), stat)

    beat(c, hosts(c), cgroup: root)
    assert_receive {:beat, "box", {:ok, row}}, scaled(15_000)
    assert row.free_memory == 2_200_000_000
  end

  test "a Linux host whose pressure cannot be read is vetoed, never taken for none", c do
    File.rm!(Path.join([c.proc, "pressure", "memory"]))
    beat(c, hosts(c))

    assert_receive {:beat, "box", {:ok, row}}, scaled(15_000)
    assert row.veto == [{:unread, :psi}]
  end

  test "a macOS host at critical memory pressure is vetoed with the level", c do
    File.write!(Path.join(c.dir, "os"), "Darwin\n")
    sysctl = Path.join(c.dir, "sysctl")
    File.mkdir_p!(sysctl)

    for {k, v} <- [
          {"hw.ncpu", "8"},
          {"hw.memsize", "17179869184"},
          {"vm.loadavg", "{ 2.50 2.00 1.00 }"},
          {"kern.memorystatus_level", "40"},
          {"kern.memorystatus_vm_pressure_level", "4"}
        ],
        do: File.write!(Path.join(sysctl, k), v <> "\n")

    beat(c, hosts(c))

    assert_receive {:beat, "box", {:ok, row}}, scaled(15_000)

    assert %{
             os: :darwin,
             cores: 8,
             memory: 17_179_869_184,
             load: 2.5,
             free_cores: 5,
             free_memory: 6_871_947_673,
             pressure: %{level: 4},
             veto: [{:level, 4, 4}]
           } = row

    # At warn, the default bound (critical) does not veto.
    File.write!(Path.join(sysctl, "kern.memorystatus_vm_pressure_level"), "2\n")
    assert %{veto: [], pressure: %{level: 2}} = await_veto([])
  end

  defp await_veto(veto) do
    assert_receive {:beat, "box", {:ok, row}}, scaled(15_000)
    if row.veto == veto, do: row, else: await_veto(veto)
  end

  test "a host behind the expected revision, or with none, is vetoed :revision", c do
    File.write!(Path.join(c.dir, "revision"), "fedcba9876543210\n")
    hosts = hosts(c)
    beat(c, hosts)

    assert_receive {:beat, "box", {:ok, row}}, scaled(15_000)
    assert row.veto == [{:revision, "fedcba9876543210", @revision}]
    assert %{"box" => %{pool: %{revision: :behind}}} = Hosts.states(hosts, row.beat_at)

    File.rm!(Path.join(c.dir, "revision"))
    assert %{revision: nil} = await_veto([{:revision, nil, @revision}])
  end

  test "a host whose beat stops is late, then expired, by time alone", c do
    hosts = hosts(c)
    beat(c, hosts)
    assert_receive {:beat, "box", {:ok, row}}, scaled(15_000)

    # The host stops answering: a beat that cannot be read writes nothing.
    TestSshd.stop(c.sshd)
    assert_receive {:beat, "box", {:unknown, _}}, scaled(30_000)
    assert %{"box" => %{pool: %{beat: ^row}}} = Hosts.states(hosts, row.beat_at)

    state = fn now ->
      %{"box" => %{pool: p}} = Hosts.states(hosts, now)
      {p.state, p.late, p.expired}
    end

    assert state.(row.late_at - 1) == {:fresh, false, false}
    assert state.(row.late_at) == {:late, true, false}
    assert state.(row.expires_at - 1) == {:late, true, false}
    assert state.(row.expires_at) == {:expired, true, true}
  end

  # F-913: the handler gets each log event of this test's own beat process.
  def log(%{meta: %{pid: pid}, msg: msg, level: level}, %{config: %{beat: pid, test: test}}),
    do: send(test, {:logged, level, msg})

  def log(_event, _config), do: :ok

  test "a beat that fails is logged once with its reason and its time, until one is good", c do
    hosts = hosts(c)
    pid = beat(c, hosts)
    handler = String.to_atom("beat-#{System.unique_integer([:positive])}")
    config = %{config: %{beat: pid, test: self()}}
    :ok = :logger.add_handler(handler, __MODULE__, config)
    on_exit(fn -> :logger.remove_handler(handler) end)
    assert_receive {:beat, "box", {:ok, _}}, scaled(15_000)

    # Two spells of failures: the host's `cat` fails, so nothing of it can be read.
    for _spell <- 1..2 do
      File.rename!(Path.join(c.bin, "cat"), Path.join(c.bin, "no-cat"))
      assert_receive {:beat, "box", {:unknown, _}}, scaled(15_000)
      assert_received {:logged, :warning, {:string, text}}

      assert IO.chardata_to_string(text) =~
               ~r/\Acaf: the beat of pool host box failed after \d+ ms: \{:unknown, .+\}; its next/

      assert_receive {:beat, "box", {:unknown, _}}, scaled(15_000)
      assert_receive {:beat, "box", {:unknown, _}}, scaled(15_000)
      refute_received {:logged, _, _}
      File.rename!(Path.join(c.bin, "no-cat"), Path.join(c.bin, "cat"))
      good_again()
      refute_received {:logged, _, _}
    end
  end

  # The beats already announced are passed over up to the first good one after a failure.
  defp good_again do
    assert_receive {:beat, "box", outcome}, scaled(15_000)
    if match?({:ok, _}, outcome), do: :ok, else: good_again()
  end

  # F-982: a beat's names as a later build would have stored them.
  test "a stored beat with unknown names bars its own host, and no other host's beat", c do
    entry = %{host: c.sshd.host, dir: "/caf", env: [{"PATH", c.bin}], pool: true}
    pool = %{revision: @revision, interval: 200, timeout: @subject_timeout, expiry: 20_000}
    path = Path.join(c.dir, "hosts")
    opts = [hosts: %{"box" => entry, "new" => entry}, dir: path, pool: pool]
    File.mkdir_p!(path)

    {:ok, db} = Beats.open(Path.join(path, "beats.db"))
    measured = %{os: :linux, cores: 4, memory: 8, load: 1.5, free_cores: 2, free_memory: 6}
    measured = Map.merge(measured, %{pressure: %{cpu: 1.0, memory: 0.0}, revision: @revision})
    times = %{beat_at: 0, late_at: 10, expires_at: 20}
    for name <- ["box", "new"], do: :ok = Beats.put(db, name, measured, [], times)

    Store.query(
      db,
      "UPDATE host_beats SET os = ?1, pressure = ?2, veto = ?3 WHERE host = 'new'",
      [
        "f982os",
        ~s({"cpu":1.0,"f982 heat":2.0}),
        ~s([["unread","f982 fan"],["f982 heat",2.0,1.0]])
      ]
    )

    hosts = start_supervised!({Hosts, opts})
    assert %{"box" => box, "new" => %{pool: %{beat: new}}} = Hosts.states(hosts, 5)
    assert %{pool: %{beat: %{os: :linux, veto: []}, state: :fresh}} = box
    assert new.os == {:unknown, "f982os"}
    assert new.pressure == %{:cpu => 1.0, "f982 heat" => 2.0}

    assert new.veto == [
             {:unknown, ["os", "f982os"]},
             {:unread, {:unknown, "f982 fan"}},
             {:unknown, ["f982 heat", 2.0, 1.0]}
           ]

    # Only the os is unknown: that alone bars the host.
    Store.query(db, "UPDATE host_beats SET veto = '[]' WHERE host = 'new'", [])
    assert %{"new" => %{pool: %{beat: new}}} = Hosts.states(hosts, 5)
    assert new.veto == [{:unknown, ["os", "f982os"]}]
  end

  test "a host entry without pool: true has no beat and no row", c do
    hosts = hosts(c, %{})

    assert {:refused, {:not_pool, "box"}} = Hosts.beat_of(hosts, "box")
    me = self()
    opts = [hosts: hosts, name: "box", notify: &send(me, &1)]
    # The beat is asked after the start (F-739): the start answers, then the part stops.
    assert {:ok, {_, ref}} = :gen_server.start_monitor(Beat, opts, [])
    assert_receive {:DOWN, ^ref, :process, _, {:refused, {:not_pool, "box"}}}
    assert Hosts.states(hosts) == %{}
    refute File.exists?(Path.join(c.dir, "hosts"))
    assert Hosts.pool_hosts(%{"box" => %{host: c.sshd.host, dir: "/caf"}}) == []
  end

  # F-940: `Hosts` answers nothing, as while it waits for a busy store.
  test "a beat started while Hosts does not answer stays up, and beats once it does", c do
    hosts = hosts(c)
    :ok = :sys.suspend(hosts)
    log_opts = [format: "$metadata$message\n", metadata: [:pid]]

    {pid, log} =
      CodingAgentFramework.TestLog.with_log(log_opts, fn ->
        pid = beat(c, hosts, again_after: 50)
        ref = Process.monitor(pid)

        # A second timer comes only after a second question met no answer.
        :erlang.trace(pid, true, [:receive])
        for _ <- 1..2, do: assert_receive({:trace, ^pid, :receive, :beat_of}, scaled(20_000))
        :erlang.trace(pid, false, [:receive])
        refute_received {:beat, _, _}
        :ok = :sys.resume(hosts)

        assert_receive {:beat, "box", {:ok, _}}, scaled(20_000)
        refute_received {:DOWN, ^ref, _, _, _}
        pid
      end)

    own = "pid=#{:erlang.pid_to_list(pid)} "
    said = log |> String.split("\n") |> Enum.filter(&(&1 =~ own))
    assert [_once] = Enum.filter(said, &(&1 =~ "has not started"))
  end

  test "a list of revisions has at least one, each a string that is not empty" do
    for good <- [["r1"], ["r1", "r2"]],
        do: assert({:ok, %{revision: ^good}} = Hosts.pool(%{revision: good}))

    for bad <- [[], ["r1", ""], ["r1", nil], [:r1], [["r1"]], %{"r1" => true}, nil, ""],
        do: assert(Hosts.pool(%{revision: bad}) == {:refused, {:pool, :revision}})
  end

  test "a pool host without the pool's revision stops the part's start", c do
    entry = %{host: c.sshd.host, dir: "/caf", pool: true}
    opts = [hosts: %{"box" => entry}, dir: Path.join(c.dir, "hosts"), pool: %{}]
    assert {:error, {{:refused, {:pool, :revision}}, _}} = start_supervised({Hosts, opts})
  end
end
