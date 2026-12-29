defmodule CodingAgentFramework.TestHost do
  @moduledoc """
  Test aids for the host layer: this VM's own directory, the programs from devenv, and a
  bounded wait on an announced event.
  """

  alias CodingAgentFramework.{Host, PhysicalPath, Programs, Shell, TestFiles}

  @doc """
  This VM's own directory, named with its OS pid. `start_vm/0` makes it and `end_vm/0` removes it.
  It is in memory on Linux, under `/dev/shm`, when `TestFiles.choose/1` found that fit as the VM
  started, else under the system's temporary directory. `CAF_TEST_FILES=disk` keeps it there. A
  test about the file system itself, such as a clone or a sync, uses `disk_dir/0`.

  It is in its physical form, each symlink on the way followed (F-457). A process reports its
  working directory that way, so a test's paths match what its stand-ins report on a host whose
  temporary directory is a symlink.
  """
  def vm_dir do
    case :persistent_term.get({__MODULE__, :files}, nil) do
      {:memory, root} -> own(root)
      _ -> disk_vm_dir()
    end
  end

  defp disk_vm_dir, do: own(physical!(System.tmp_dir!()))
  defp own(root), do: Path.join(root, "caf-#{System.pid()}")

  @doc """
  Chooses where this VM keeps its files (`TestFiles.choose/1`) and makes `vm_dir/0`. First it
  removes what killed VMs left in memory (`TestFiles.sweep/2`). Each `test_helper.exs` calls it
  before its suite. A VM that goes to the disk because memory has too little room says so.
  """
  def start_vm do
    if TestFiles.memory?(), do: TestFiles.sweep(TestFiles.memory())
    files = TestFiles.choose()

    with {:disk, {:little_room, free}} <- files do
      IO.puts(
        "test VM: files on the disk, #{TestFiles.memory()} has only #{div(free, 1_048_576)} MB free"
      )
    end

    :persistent_term.put({__MODULE__, :files}, files)
    File.mkdir_p!(vm_dir())
  end

  @doc """
  `path` in its physical form, each symlink followed, through `PhysicalPath.resolve/1`. A test
  aid, so a link loop raises.

      iex> CodingAgentFramework.TestHost.physical!("/no/such/../folder")
      "/no/folder"
  """
  def physical!(path) do
    case PhysicalPath.resolve(path) do
      {:ok, physical} -> physical
      {:error, reason} -> raise "#{path} does not resolve: #{reason}"
    end
  end

  @doc "A new directory of the calling test's own, inside `vm_dir/0`."
  def test_dir, do: new_dir(vm_dir())

  @doc """
  As `test_dir/0`, but always under the system's temporary directory, for a test about the file
  system itself: a clone, a sync, a file's ctime. Files in memory have no clone, for one.
  """
  def disk_dir, do: new_dir(disk_vm_dir())

  defp new_dir(root) do
    dir = Path.join(root, "t#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    dir
  end

  @doc """
  An instance name of the calling test's own. An instance's name is a lock in its VM (its
  `Home.Lock` holder is registered by it), so two tests that start a tree under one fixed name
  refuse each other with `{:instance_running, name}` when they run together.

      instance_name("console") #=> "console-4711"
  """
  def instance_name(label), do: "#{label}-#{System.unique_integer([:positive])}"

  @doc """
  The bytes of `term` as a later build would store it: each atom `atom` in it is a name that no
  code in this VM has, drawn at random (F-978). Answers the bytes and the name. The name is
  written into the bytes by hand, since a test that made the atom would make it known.

      iex> {bytes, name} = CodingAgentFramework.TestHost.unseen(%{a: 1, later: 2}, :later)
      iex> try do
      ...>   :erlang.binary_to_term(bytes, [:safe])
      ...> rescue
      ...>   ArgumentError -> :refused
      ...> end
      :refused
      iex> :erlang.binary_to_term(bytes) == %{:a => 1, String.to_atom(name) => 2}
      true
  """
  @spec unseen(term, atom) :: {binary, String.t()}
  def unseen(term, atom) do
    name = "unseen_" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    [old, new] = for text <- [Atom.to_string(atom), name], do: <<119, byte_size(text)>> <> text
    bytes = :erlang.term_to_binary(term)
    true = :binary.match(bytes, old) != :nomatch
    {:binary.replace(bytes, old, new, [:global]), name}
  end

  @doc """
  A `Runs` secret of the calling test's own, drawn at random. A test's node frees its port when
  it goes down, and another test's listener may take it. With one shared secret, that listener
  answers the first test's wrapper; with its own, it answers 401, as no node does (F-592).

      runs_secret() #=> "q2Vx0d8Hn1yLwE3a"
  """
  def runs_secret, do: Base.url_encode64(:crypto.strong_rand_bytes(12))

  @doc """
  A tree's `pressure:` option that reads stall times from files under `dir` that never grow,
  so its `Scheduler` stays at `:ok`, and free memory from a file there with most of it free.
  Without it a tree reads the host's own `/proc/pressure` and `/proc/meminfo`, and a loaded
  host bars delegates' leases, so their starts queue in tests that do not expect it (F-331,
  F-703).

      Config.new(fields ++ [pressure: calm_pressure(dir)])
      #=> the Scheduler reads `dir/calm-psi/{cpu,memory,io}`, all at zero, and `meminfo`
  """
  def calm_pressure(dir) do
    psi = Path.join(dir, "calm-psi")
    File.mkdir_p!(psi)
    for f <- ~w(cpu memory io), do: File.write!(Path.join(psi, f), "some total=0\nfull total=0\n")
    meminfo = Path.join(psi, "meminfo")
    File.write!(meminfo, "MemTotal: 1000 kB\nMemAvailable: 900 kB\n")
    [source: :psi, dir: psi, meminfo: meminfo]
  end

  # Below every kernel's ephemeral range (Linux 32768-60999, macOS 49152-65535), where the host
  # picks the local port of each outgoing connection and of each listen on port 0.
  @ports 20_000..32_767

  @doc """
  A port on 127.0.0.1 for a tree to bind, free when this answers. A tree takes its ports from
  its config, so the test picks one before the tree binds it. A port the host hands out (a
  listen on port 0) is in the ephemeral range, where any client connection on the host may
  take it before the tree binds it: this picks below that range instead. Each call in this VM
  takes a later port than the last, so two tests here never get one port, and a port another
  program holds is skipped. The port stays the calling process's until it ends (`keep_port/1`), so
  no other test VM of this host is given it while nothing listens on it, as between a stop and the
  next start (F-1017).

      free_port() #=> 24117
  """
  def free_port, do: free_port(Range.size(@ports))

  defp free_port(0), do: raise("no free port in #{inspect(@ports)}")

  defp free_port(left) do
    port = next_port()
    if keep_port(port) == :kept, do: port, else: free_port(left - 1)
  end

  @doc """
  Keeps `port` on 127.0.0.1 for the calling process, until it ends: `:kept`, or `:taken` when
  another process keeps it, in this VM or another, or a program listens on it. What keeps it is a
  UDP socket on the same number: only one can be open, a TCP listener does not meet it, and the
  kernel closes it with its VM. A program that never asks here can still take the port.

  Ask in the process that lives as long as the port is used. A test and its `setup` are one
  process, which ends with the test; `setup_all`'s lives for its module; a server that asks in its
  `init/1` keeps the port until it stops. A `Task`'s port is kept only until the task answers.

      keep_port(24117) #=> :kept
  """
  @spec keep_port(:inet.port_number()) :: :kept | :taken
  def keep_port(port) do
    ip = {127, 0, 0, 1}

    case :gen_udp.open(port, ip: ip, active: false) do
      {:ok, kept} ->
        # Bandit listens with `reuseaddr`, so a port whose old connections wait out TIME_WAIT is
        # free to it, and to this check.
        case :gen_tcp.listen(port, ip: ip, reuseaddr: true) do
          {:ok, socket} ->
            :gen_tcp.close(socket)
            :kept

          {:error, :eaddrinuse} ->
            :gen_udp.close(kept)
            :taken
        end

      {:error, :eaddrinuse} ->
        :taken
    end
  end

  # A monotonic integer grows with each call in this VM, so the ports it gives repeat only
  # after the whole range. The start is the OS pid's, so test VMs side by side start apart.
  defp next_port do
    size = Range.size(@ports)
    start = :erlang.phash2(System.pid(), size)
    @ports.first + rem(start + System.unique_integer([:positive, :monotonic]), size)
  end

  @doc """
  The CPU niceness of process `pid` (an integer or a string), field 19 of its
  `/proc/<pid>/stat`, counted from after the line's last `)`, since the program's name in
  field 2 may hold spaces. Linux only.

      niceness(System.pid()) #=> 0
  """
  def niceness(pid) do
    stat = File.read!("/proc/#{pid}/stat")
    [_, rest] = Regex.run(~r/\A.*\)\s(.*)\z/s, stat)
    # Field 3 is the first after the name, so field 19 is the 17th of the rest.
    rest |> String.split(" ") |> Enum.at(16) |> String.to_integer()
  end

  @doc """
  The tags a test VM excludes on a host without `stat`, `/proc/self/stat` unless named:
  `[:linux_proc]`, else none. A test tagged `:linux_proc` reads `/proc/<pid>/stat` or needs
  Linux `ps`, so a host with BSD `ps` and no `/proc` cannot run it.

      linux_proc_excludes() #=> [] on Linux
      linux_proc_excludes("/missing/stat") #=> [:linux_proc]
  """
  def linux_proc_excludes(stat \\ "/proc/self/stat"),
    do: if(File.exists?(stat), do: [], else: [:linux_proc])

  @doc """
  The niceness a program launched at niceness `n` runs at here (F-312): `n`, or this VM's own
  when it is higher, since a launch only lowers. A test VM run under `nice -n 19` reads 19.
  """
  def launched_nice(n), do: max(n, niceness(System.pid()))

  @doc "The local host tests run on, with devenv's kill."
  def host, do: Host.local("test", program!(:kill))

  @doc "`host`'s `Programs`, each path from devenv; `overrides` replace some of them."
  def programs(host \\ host(), overrides \\ %{}) do
    paths =
      Map.new(
        [
          :tmux,
          :dtach,
          :git,
          :gh,
          :rsync,
          :ssh,
          :flock,
          :nc,
          :wc,
          :lsof,
          :curl,
          :ssh_keygen,
          :sh,
          :sleep,
          :rm,
          :mv,
          :kill,
          :env,
          :ps,
          :cat,
          :tail,
          :head,
          :mkdir,
          :mkfifo,
          :sysctl,
          :nice,
          :id
        ],
        &{&1, program!(&1)}
      )

    {:ok, programs} = Programs.new(host, Map.merge(paths, overrides))
    programs
  end

  @doc """
  The name of the user this VM runs as, from devenv's `id`. A tree starts only as the config's
  `user` (F-467, `CodingAgentFramework.Home.Owner`), so a test that starts one names this.

      user() #=> "me"
  """
  def user do
    {name, 0} = System.cmd(program!(:id), ["-un"])
    String.trim(name)
  end

  # The programs devenv exports as CAF_<NAME> (devenv.nix) that the tests run.
  @programs [
    :tmux,
    :dtach,
    :git,
    :gh,
    :rsync,
    :ssh,
    :flock,
    :nc,
    :wc,
    :lsof,
    :curl,
    :ssh_keygen,
    :sh,
    :bash,
    :rm,
    :mv,
    :cp,
    :find,
    :stat,
    :env,
    :kill,
    :ps,
    :cat,
    :tail,
    :head,
    :mkdir,
    :mkfifo,
    :id,
    :chown,
    :sync,
    :sysctl,
    :stty,
    :echo,
    :sleep,
    :nice,
    :locale,
    :postgres,
    :initdb,
    :psql,
    true
  ]

  @doc """
  The absolute path of one program, from devenv's `CAF_<NAME>` variable, never from `PATH`:
  `program!(:sh)` reads `CAF_SH`.
  """
  def program!(name) when name in @programs do
    case System.get_env(variable(name)) do
      "/" <> _ = path -> path
      other -> raise "#{variable(name)} is #{inspect(other)}; run: devenv shell -- mix test"
    end
  end

  @doc """
  Checks, before any test runs, that this VM runs the Erlang and Elixir devenv's lock gives and
  that every program's variable names a file. Returns `:ok` or raises naming each mismatch.
  """
  def check_environment! do
    release = List.to_string(:erlang.system_info(:otp_release))
    otp = File.read!(Path.join([:code.root_dir(), "releases", release, "OTP_VERSION"]))

    running = [
      {"CAF_OTP_VERSION", String.trim(otp)},
      {"CAF_ELIXIR_VERSION", System.version()}
    ]

    versions =
      for {variable, version} <- running, System.get_env(variable) != version do
        "#{variable} is #{inspect(System.get_env(variable))}, but this VM runs #{version}"
      end

    programs =
      for name <- @programs,
          path = System.get_env(variable(name), ""),
          not (Path.type(path) == :absolute and File.regular?(path)) do
        "#{variable(name)} is #{inspect(path)}"
      end

    case versions ++ programs do
      [] ->
        :ok

      wrong ->
        raise "not devenv's environment; run: devenv shell -- mix test\n" <>
                Enum.join(wrong, "\n")
    end
  end

  defp variable(name), do: "CAF_" <> String.upcase(Atom.to_string(name))

  @doc """
  Calls `check` until it returns `{:ok, value}` for a `value` that `wanted` holds for, and
  answers that `{:ok, value}`. The event is what `check` reads (a file a stand-in writes, a
  process gone); the pause between reads only spaces them. An `{:ok, value}` that `wanted` does
  not hold for is a not-yet answer, so a part's read that answers `{:ok, state}` for every state
  can be the check as it is, and only the wanted state ends the wait.

  When `timeout` ms pass first, the test fails with the bound and the check's last answer that
  was not done. A dropped answer then never hides a wait that ended at its bound (F-769). For
  what may come or may not, `await_or_timeout/3` answers `{:timeout, last}` instead.

  With no `timeout`, the bound is `scaled(5_000)`: what a check reads (a process, tmux, a file)
  is work a loaded host slows, so the default grows with the load the suite read (F-421). A
  `timeout` given is taken as it is. The default raises, as `scaled/1` does, in a VM that never
  called `read_load!/0`, such as a `:peer` VM; a wait there passes its bound.

  With no `wanted`, any `{:ok, value}` ends the wait. Such a check answers `{:ok, _}` only for
  the state it waits on, and answers every other state with something else, such as
  `{:not_yet, other}`. A check never hands a read's own answer back unchanged when that read
  can answer `{:ok, _}` for a state that is not done: the wait would end at its first read,
  before the state came (F-565, F-568). Three shapes do so:

    * a `case` clause `other -> other` after the done clause;
    * a `with {:ok, done} <- read` with no `else`, which hands back any other `{:ok, _}`;
    * a check whose last call is a read, or a helper that itself waits, that answers
      `{:ok, row}` for a row in any state.

  Write `other -> {:not_yet, other}` (with an `else` for a `with`), or keep the read as it is
  and give `wanted`. A check that answers a bare `true` raises `ArgumentError`: `true` is never
  done, so such a wait could only pass its bound (F-769).

      {:ok, :stale} = await(fn -> Holder.state(holder, "alpha") end, &(&1 == :stale))
      {:ok, _} = await(fn -> Delegates.fix_state(d, "app-main", "app-unit-one") end, &match?(%{held: [_]}, &1), 20_000)
  """
  def await(check), do: await(check, &done/1, scaled(5_000))
  def await(check, timeout) when is_integer(timeout), do: await(check, &done/1, timeout)
  def await(check, wanted) when is_function(wanted, 1), do: await(check, wanted, scaled(5_000))

  def await(check, wanted, timeout) when is_function(wanted, 1) and is_integer(timeout) do
    case await_or_timeout(check, wanted, timeout) do
      {:ok, _} = ok ->
        ok

      {:timeout, last} ->
        ExUnit.Assertions.flunk(
          "not done within #{timeout} ms; the check's last answer: #{inspect(last, limit: 20)}"
        )
    end
  end

  @doc """
  `await/3` for what may come or may not: answers `{:ok, value}`, or `{:timeout, last}` with the
  check's last answer that was not done once `timeout` ms pass, and the caller decides. A
  cleanup that must go on past a slow end waits so too. A check that answers a bare `true`
  raises `ArgumentError`, as in `await/3`.

      case await_or_timeout(fn -> if File.exists?(path), do: {:ok, path}, else: {:not_yet, nil} end, 1_000) do
        {:ok, _} -> :came
        {:timeout, _} -> :did_not
      end
  """
  def await_or_timeout(check), do: await_or_timeout(check, &done/1, scaled(5_000))

  def await_or_timeout(check, timeout) when is_integer(timeout),
    do: await_or_timeout(check, &done/1, timeout)

  def await_or_timeout(check, wanted) when is_function(wanted, 1),
    do: await_or_timeout(check, wanted, scaled(5_000))

  def await_or_timeout(check, wanted, timeout)
      when is_function(wanted, 1) and is_integer(timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    await(check, wanted, deadline, nil)
  end

  defp await(check, wanted, deadline, last) do
    case check.() do
      {:ok, value} = ok ->
        if wanted.(value), do: ok, else: again(check, wanted, deadline, ok)

      # A bare `true` is never done, so the wait would pass its whole bound and answer
      # `{:timeout, true}`, which a test that drops the answer reads as a pass (F-769).
      true ->
        raise ArgumentError,
              "an await check answered true; answer {:ok, value} when done and anything " <>
                "else, such as {:not_yet, value}, when not: fn -> if done?(), do: {:ok, :done}, " <>
                "else: {:not_yet, :waiting} end"

      other ->
        again(check, wanted, deadline, other || last)
    end
  end

  defp again(check, wanted, deadline, last) do
    if System.monotonic_time(:millisecond) > deadline do
      {:timeout, last}
    else
      receive do
      after
        20 -> await(check, wanted, deadline, last)
      end
    end
  end

  defp done(_value), do: true

  @doc """
  Like `await/3` for a part that settles only at a cue. Each poll first calls `cue` (which sends
  the cue the way the embedding app wires it), then waits until `server` has handled it, then calls
  `check`. A real host's sampler cues at each read, so a settle that decided nothing at one cue
  (a read that failed under load) is taken again at the next; one cue sent once and then waited
  on for the whole `timeout` is not what a host does. The wait on `server` ends at the same
  deadline, so the answer is `{:ok, value}`, and the test fails once `timeout` ms have passed,
  as with `await/3`. `wanted` and the default `timeout`, `scaled(5_000)`, are as in
  `await/3`: an `{:ok, value}` `wanted` does not hold for is not done.

      {:ok, row} = await_cued(sessions, fn -> Sessions.cue(sessions, cue) end, fn -> row_if_stopped() end, 10_000)
      {:ok, :stale} = await_cued(sessions, cue, fn -> Holder.state(h, "alpha") end, &(&1 == :stale), 10_000)
  """
  def await_cued(server, cue, check),
    do: await_cued(server, cue, check, &done/1, scaled(5_000))

  def await_cued(server, cue, check, timeout) when is_integer(timeout),
    do: await_cued(server, cue, check, &done/1, timeout)

  def await_cued(server, cue, check, wanted) when is_function(wanted, 1),
    do: await_cued(server, cue, check, wanted, scaled(5_000))

  def await_cued(server, cue, check, wanted, timeout)
      when is_function(wanted, 1) and is_integer(timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout

    await(
      fn ->
        cue.()
        handled(server, deadline)
        check.()
      end,
      wanted,
      timeout
    )
  end

  # The cue is a cast: a call after it is answered once the cast was handled, since a process
  # reads its mailbox in order. One that passes the deadline is left to the next check.
  defp handled(server, deadline) do
    :sys.get_state(server, max(deadline - System.monotonic_time(:millisecond), 1))
    :ok
  catch
    :exit, {:timeout, _} -> :late
  end

  @doc """
  Reads the host's load once, at the suite's start, and keeps the factor `scaled/1` multiplies
  by: the largest of the 1, 5 and 15 minute load averages over the core count, rounded up, and
  never under 1. On a host with 15 cores, load 8 gives 1, load 25 gives 2, load 45 gives 3. A
  `test_helper.exs` whose tests call `scaled/1` calls this before `ExUnit.start/1`. Answers the
  reading, which the helper prints, so a run's log says what its bounds were. The factor is the
  VM's, as the host's load is: every instance in it runs on the same cores.

  The factor lasts until `end_vm/0` at the suite's end (F-930). The umbrella's `mix test` runs
  the apps' suites in turn in one VM, so an app whose helper reads no load would use the factor
  an earlier app's helper read. It passes there, and it fails only when it runs alone. With the
  factor erased at each suite's end, it fails by name in both runs.

      %{load: _, cores: _, scale: _} = CodingAgentFramework.TestHost.read_load!()
  """
  def read_load! do
    cores = :erlang.system_info(:logical_processors)
    load = Enum.max(load_averages!())
    scale = max(1, ceil(load / cores))
    :persistent_term.put({__MODULE__, :scale}, scale)
    %{load: load, cores: cores, scale: scale}
  end

  # What `caf-run` reads from its environment (`CodingAgentFramework.Runs`).
  @run_settings ~w(CAF_RUN_WAIT CAF_RUN_PLACE CAF_RUN_TIMEOUT CAF_RUN_UNLEASED)

  @doc """
  Drops the settings the suite's own caller gave `caf-run` in this VM's environment (F-814). A
  suite started through `caf-run` inherits them, and every wrapper a test starts would read them
  as its own: a run timeout sends a longer bound and prints a line. A `test_helper.exs` whose
  tests start the wrapper calls this before `ExUnit.start/1`; a test that wants a setting gives it.

      :ok = CodingAgentFramework.TestHost.drop_run_settings()
  """
  def drop_run_settings, do: Enum.each(@run_settings, &System.delete_env/1)

  @doc """
  Writes to a named pipe through a program of its own, with the arguments of `File.write!/2`;
  raises `nobody reads <path>` when no reader comes within `scaled(10_000)`. See
  `CodingAgentFramework.TestPipe`.
  """
  defdelegate write_pipe!(path, data), to: CodingAgentFramework.TestPipe, as: :write!

  @doc """
  `ms`, the bound of work whose own length grows with the host's load (a cold VM's boot, a
  stand-in's redraw), times the factor `read_load!/0` read at the suite's start. A wait on an
  announced event still ends on the event; this only sizes the bound past which it gives up.
  Raises when the suite never read the load, so no bound is silently left unscaled.
  """
  def scaled(ms) when is_integer(ms) and ms > 0 do
    case :persistent_term.get({__MODULE__, :scale}, nil) do
      nil -> raise "the load was never read; call TestHost.read_load!() in test_helper.exs"
      scale -> ms * scale
    end
  end

  @doc """
  The state of the part `server`, read within `scaled(5_000)` ms. `:sys.get_state/1` gives a part
  5 s on every host, and a part busy on a loaded one answers later (F-955). A part reads its
  messages in order, so the answer also says it has handled what this process sent before. A test
  about another bound calls `:sys.get_state/2` with it.

      %{queue: []} = state_of(inlet)
  """
  def state_of(server), do: :sys.get_state(server, scaled(5_000))

  @doc """
  The per-test timeout a `test_helper.exs` passes to `ExUnit.start/1` (`timeout:`): ExUnit's own
  60 s, times the factor `read_load!/0` read, so a test whose waits grow with the load is not
  killed while each wait is still within its bound (F-326 new-5). `ExUnit.start/1` takes one
  timeout for the whole suite, so the factor is the one read at the suite's start, as every
  `scaled/1` bound's is. With a `scale` it answers for that factor; at no load (1) it is 60 s.
  It is never less than 60 s and never `:infinity`.

      iex> CodingAgentFramework.TestHost.test_timeout(1)
      60_000

      iex> CodingAgentFramework.TestHost.test_timeout(3)
      180_000

  A helper reads the load first:

      CodingAgentFramework.TestHost.read_load!()
      ExUnit.start(timeout: CodingAgentFramework.TestHost.test_timeout())
  """
  def test_timeout, do: scaled(60_000)

  def test_timeout(scale) when is_integer(scale) and scale >= 1, do: 60_000 * scale

  # Linux keeps them in /proc/loadavg; macOS answers `sysctl -n vm.loadavg`, as `{ 1.2 3.4 5.6 }`.
  defp load_averages! do
    text =
      case File.read("/proc/loadavg") do
        {:ok, text} ->
          text

        {:error, _} ->
          {:ok, %{status: 0, output: out}} =
            Shell.run(host(), program!(:sysctl), ["-n", "vm.loadavg"], timeout: 5_000)

          out
      end

    text
    |> String.split([" ", "{", "}", "\n"], trim: true)
    |> Enum.take(3)
    |> Enum.map(&parse_load!/1)
  end

  defp parse_load!(word) do
    {value, ""} = Float.parse(word)
    value
  end

  @doc """
  Reads a file a stand-in writes, once it holds `expected`, within `timeout` ms. `expected` is
  the text the wait is for: a string the file contains, or a regex it matches (for a line whose
  words the test does not know, such as a pid). A file that holds other text, however long, is
  not done yet. Answers `{:ok, text}` with the whole file, so a caller that means the file is
  exactly that text says so in its match. Once `timeout` ms pass, the test fails with the last
  read, as with `await/3`. The default `timeout` is `scaled(5_000)`, as `await/1`'s is.

      {:ok, _} = read_when(out, "begun\\n", scaled(2_000))
      {:ok, "yes\\n"} = read_when(out, "yes\\n")
      {:ok, text} = read_when(pid_file, ~r/\\A\\d+\\n/)
  """
  def read_when(path, expected, timeout \\ scaled(5_000))
      when (is_binary(expected) or is_struct(expected, Regex)) and is_integer(timeout) do
    await(
      fn ->
        case File.read(path) do
          # Not done is not `{:ok, _}`: with no `wanted`, `await/2` ends on any `{:ok, _}`.
          {:ok, text} -> if holds?(text, expected), do: {:ok, text}, else: {:not_yet, text}
          other -> other
        end
      end,
      timeout
    )
  end

  defp holds?(text, %Regex{} = expected), do: Regex.match?(expected, text)
  defp holds?(text, expected), do: String.contains?(text, expected)

  @doc "Ends a process this test started, by its pid; one already gone is fine."
  def kill(pid, signal \\ "-TERM") do
    Shell.run(host(), program!(:kill), [signal, to_string(pid)], timeout: scaled(5_000))
  end

  @doc """
  Starts a `Shell.Reaper`, runs `path` with it in a process of its own, and writes `announce`
  once the reaper holds the command's group. For a `:peer` VM, which has this module's code.
  Such a VM never read the load, so `scaled/1` raises there: the wait for the group is bounded by
  the command's own `timeout`, past which the command is ended anyway.
  """
  def run_reaped(path, args, timeout, announce) do
    {:ok, reaper} = Shell.Reaper.start_link(programs: programs())
    spawn(fn -> Shell.run(host(), path, args, timeout: timeout, reaper: reaper) end)

    {:ok, _} =
      await(fn -> if Shell.Reaper.held(reaper) == %{}, do: :none, else: {:ok, :held} end, timeout)

    File.write!(announce, "held\n")
  end

  @doc """
  How many times the process `pid` logged that `part` skipped a tick (F-469) while `fun` ran: one for
  each streak. `CodingAgentFramework.TestLog` takes the lines of the whole VM, so a test beside this one whose
  part skips a tick too is told apart by its pid (F-934).

      skips = skips_of(jobs, "Jobs", fn -> Jobs.cue(jobs, %{topic: :host}) end)
  """
  def skips_of(pid, part, fun) do
    log =
      CodingAgentFramework.TestLog.capture_log(
        [format: "$metadata$message\n", metadata: [:pid]],
        fun
      )

    from = "pid=#{:erlang.pid_to_list(pid)} "
    said = "#{part} skipped a tick"
    log |> String.split("\n") |> Enum.count(&(&1 =~ from and &1 =~ said))
  end

  @doc """
  A `holders:` function for the `Scheduler`, from `state`, which answers for one key: it is asked
  with all the keys of its kind at once, as the owners are (F-944).

      iex> CodingAgentFramework.TestHost.each_key(fn _key -> :live end).(["a", "b"])
      %{"a" => :live, "b" => :live}
  """
  def each_key(state), do: fn keys -> Map.new(keys, &{&1, state.(&1)}) end

  @doc """
  Runs `fun` in a process of its own, and answers its result with the arguments of each call of
  `mfa` that it made, in order (F-944): a test that counts statements names `Store.query/4`.

      iex> {3, [[[1, 2]]]} =
      ...>   CodingAgentFramework.TestHost.calls_of({Enum, :sum, 1}, fn -> Enum.sum([1, 2]) end)
  """
  def calls_of({module, _, _} = mfa, fun) do
    Code.ensure_loaded!(module)
    {:ok, pid} = Agent.start_link(fn -> nil end)
    session = :trace.session_create(:calls_of, self(), [])
    :trace.process(session, pid, true, [:call])
    :trace.function(session, mfa, true, [:local])
    result = Agent.get(pid, fn _ -> fun.() end, scaled(30_000))
    ref = :trace.delivered(session, pid)
    receive do: ({:trace_delivered, ^pid, ^ref} -> :ok)
    :trace.session_destroy(session)
    Agent.stop(pid)
    {result, traced(pid)}
  end

  defp traced(pid) do
    receive do
      {:trace, ^pid, :call, {_, _, args}} -> [args | traced(pid)]
    after
      0 -> []
    end
  end

  @doc "Whether a process lives, by its pid (`kill -0`)."
  def alive?(pid) do
    match?({:ok, %{status: 0}}, kill(pid, "-0"))
  end

  @doc """
  How many seconds a stand-in waits with no input before it ends by itself: no stand-in lives
  past its run for long, even one whose VM was killed before it could end anything. It is one and
  a half times `test_timeout/0`, so no stand-in ends while its test still waits: a fixed 90 s was
  shorter than a wait that a loaded host had made 140 s (F-980). With a `scale` it answers for
  that factor.

      iex> CodingAgentFramework.TestHost.stand_in_idle(1)
      90

      iex> CodingAgentFramework.TestHost.stand_in_idle(14)
      1260
  """
  def stand_in_idle, do: stand_in_idle(scaled(1))

  def stand_in_idle(scale), do: div(test_timeout(scale) * 3, 2_000)

  @doc """
  Shell text that waits until the file `path` is there, for a stand-in that goes on at its test's
  word. It waits no longer than `stand_in_idle/0`: with a fixed 30 s a loaded host's stand-in went
  on, and ended, before its test had acted (F-984). It ends at once when the file's directory is
  gone, as it is after its test. It uses the shell's variable `i`, and the text goes in a script as
  one command: `\#{shell_until_file(go)}; echo on`. A script that must not go on without the file
  checks for it after. `path` names its directory, as a path or a shell variable (`$d/go`), never
  the whole path as one variable.
  """
  def shell_until_file(path, seconds \\ stand_in_idle()),
    do: shell_wait(~s([ ! -e "#{path}" ] && [ -d "#{Path.dirname(path)}" ]), seconds)

  @doc """
  `shell_until_file/2`'s other way round: shell text that waits while the file `path` is there.
  `path` may name a shell variable, as `$p.hang`.
  """
  def shell_while_file(path, seconds \\ stand_in_idle()),
    do: shell_wait(~s([ -e "#{path}" ]), seconds)

  defp shell_wait(check, seconds) do
    "i=0; while #{check} && [ $i -lt #{seconds * 20} ]; do " <>
      "#{program!(:sleep)} 0.05; i=$((i+1)); done"
  end

  @doc """
  The end of a held stand-in's script, in place of `exec cat`: it records its pid in
  `<dir>/pids/` and echoes each line it reads until `stand_in_idle/0` seconds pass with none.
  `$0` names a path under `dir`, so the echo's command line names the test's directory. It
  exits at once if `end_recorded/2` has already ended `dir`.

      script = ~s(echo $$ > "$0"; ) <> TestHost.echo_tail!(dir)
      Holder.hold(h, "alpha", [program!(:sh), "-c", script, Path.join(dir, "alpha.pid")])
  """
  def echo_tail!(dir) do
    File.mkdir_p!(Path.join(dir, "pids"))

    ~s(: 2>/dev/null > "#{dir}/pids/$$" || exit 0; exec #{program!(:bash)} -c ) <>
      ~s('while IFS= read -r -t #{stand_in_idle()} l; do printf "%s\\n" "$l"; done' "$0")
  end

  @doc """
  Ends every process a stand-in recorded under `dir`, at any depth, by its pid alone. A stand-in
  records `pids/<pid>` beside its script. A link is never followed. Each `pids` directory is first
  renamed, so a stand-in that starts after this cannot record and exits at once, and one that
  recorded is ended here. A pid is signaled only while its command line names `dir`, so a pid
  another program reused is never touched. Each gets CONT, since a stopped one acts on nothing else,
  then TERM; one alive after `wait` ms (by default `scaled(5_000)`) gets KILL. Answers the pids that
  were alive.

      iex> CodingAgentFramework.TestHost.end_recorded(CodingAgentFramework.TestHost.test_dir())
      []
  """
  def end_recorded(dir, wait \\ scaled(5_000)) do
    for pids <- folders(dir, &(&1 == "pids")) do
      File.rename(pids, "#{pids}.ended-#{System.unique_integer([:positive])}")
    end

    live =
      for ended <- folders(dir, &String.starts_with?(&1, "pids.ended-")),
          {:ok, names} <- [File.ls(ended)],
          name <- names,
          {pid, ""} <- [Integer.parse(name)],
          names?(pid, dir),
          uniq: true,
          do: pid

    for signal <- ["-CONT", "-TERM"], pid <- live, do: kill(pid, signal)

    with {:timeout, _} <- await_or_timeout(fn -> all_gone(live) end, wait) do
      for pid <- live, not gone?(pid), do: kill(pid, "-KILL")
      await_or_timeout(fn -> all_gone(live) end, wait)
    end

    live
  end

  # The folders under `dir`, at any depth, whose name `name?` takes. Each entry is read by
  # `lstat`, so a link to a folder is never followed: a wildcard followed a test's link to `/`
  # and walked every disk after the suite's result.
  defp folders(dir, name?) do
    case File.ls(dir) do
      {:ok, names} ->
        for name <- names,
            path = Path.join(dir, name),
            match?({:ok, %File.Stat{type: :directory}}, File.lstat(path)),
            found <- if(name?.(name), do: [path], else: []) ++ folders(path, name?),
            do: found

      {:error, _} ->
        []
    end
  end

  @doc """
  Ends what this VM's tests left (`end_recorded/2`) and removes its directory. Each
  `test_helper.exs` calls it when the suite ends. A pid it had to end is printed: a per-test
  cleanup missed it. Last, it erases the factor `read_load!/0` read, so the next app's suite in
  the same VM reads its own (F-930). A VM that runs several apps' suites in turn calls every
  earlier suite's `end_vm` again at each suite's end. With the factor already erased, this
  suite was already ended, and the call does nothing.

  With `CAF_KEEP_SESSIONS` set, the directory stays and its path is printed: the real and CLI
  tiers then keep their sessions for a person to read (`RealCase.end_run/1`), and their sockets
  are in it.
  """
  def end_vm do
    if :persistent_term.get({__MODULE__, :scale}, nil) != nil, do: end_suite()
    :ok
  end

  defp end_suite do
    # The second is there when a test asked for `disk_dir/0`.
    dirs = Enum.uniq([vm_dir(), disk_vm_dir()])

    case Enum.flat_map(dirs, &end_recorded/1) do
      [] -> :ok
      left -> IO.puts(:stderr, "test VM ended what its tests left: #{Enum.join(left, " ")}")
    end

    if System.get_env("CAF_KEEP_SESSIONS", "") == "",
      do: Enum.each(dirs, &File.rm_rf/1),
      else: IO.puts(:stderr, "CAF_KEEP_SESSIONS: kept #{vm_dir()}")

    :persistent_term.erase({__MODULE__, :files})
    :persistent_term.erase({__MODULE__, :scale})
  end

  defp names?(pid, dir) do
    case Shell.run(host(), program!(:ps), ["-ww", "-o", "command=", "-p", "#{pid}"],
           timeout: scaled(5_000)
         ) do
      {:ok, %{status: 0, output: command}} -> String.contains?(command, dir <> "/")
      _ -> false
    end
  end

  # Gone only when kill says so: a kill that failed to run is no answer.
  defp gone?(pid), do: match?({:ok, %{status: s}} when s != 0, kill(pid, "-0"))

  defp all_gone(pids) do
    case Enum.reject(pids, &gone?/1) do
      [] -> {:ok, :gone}
      left -> {:alive, left}
    end
  end
end
