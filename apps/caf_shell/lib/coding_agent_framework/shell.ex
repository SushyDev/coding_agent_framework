defmodule CodingAgentFramework.Shell do
  @moduledoc """
  The only module that starts programs, on this machine or over ssh.

  A program is named by its absolute path (see `CodingAgentFramework.Programs`), so no
  lookup runs through a `PATH`. A non-zero exit is not a refusal here: the caller reads the
  status, since only it knows what the program's exit means.

  Each program leads a process group of its own: OTP starts every port program with `setsid`,
  so the group's id is the program's pid (see `model/tla/Shell.tla`). When the timeout passes,
  `Shell` sends TERM to the group with the host's `kill` (see `CodingAgentFramework.Host`),
  waits half a second for the program's exit, and sends KILL to the group only if the exit did
  not come. The kills reach the program's children in its group, and never a process held by
  `dtach -n`, which has left the group by `setsid`. They aim only at the group of a program
  `Shell` started and still waits on, so they never reach a reused pid. A program that exits on
  its own, or on the TERM, leaves its children running.

  Given a `:reaper` (`CodingAgentFramework.Shell.Reaper`), a run also ends with its caller and
  with the VM: the reaper holds the group while the program runs, and ends it when the caller
  dies first, or when the VM dies. Without one, the caller's death or the VM's leaves the
  program running, as a plain port does.

  `Shell` sets one environment only: the locale of a host reached over ssh (F-332). A command
  over a non-interactive ssh starts with an empty `LANG`, in the `C` locale, so every command
  sent there starts with `LC_ALL` and `LANG` set to the host's `locale`
  (`CodingAgentFramework.Host`), and every program it starts, a tmux server, a held program, a
  job, inherits them. On this machine nothing is set. A caller that needs more runs the host's
  `env` program, so the command is the same on this machine and over ssh (see
  `CodingAgentFramework.Holder.hold/4`).

  A git the framework starts with the VM's environment runs under that `env` with `git_env/1`
  first (F-339), so no repository or ssh this VM's environment names for git reaches it.

      host = CodingAgentFramework.Host.local("laptop", "/run/bin/kill")
      CodingAgentFramework.Shell.run(host, "/run/bin/echo", ["hi"], timeout: 5_000)
      #=> {:ok, %{status: 0, output: "hi\\n"}}

  Outcomes:

    * `{:ok, %{status: status, output: output}}`: the program ran and exited; stderr is merged
      into `output`;
    * `{:refused, reason}`: nothing ran (`{:not_absolute, path}`, `{:cannot_start, path,
      reason}`);
    * `{:unknown, {:timeout, ms}}`: the program did not exit in time, and its group was ended;
    * `{:unknown, :input_left}`: the program ended, or closed its input, before `:input` was
      written, and its group was ended. The VM closes the port then and never tells the status.
      What the program printed before the write, such as why ssh could not connect, is in one
      logged line. It is from before the write, so none of the input can be in it.
  """

  require Logger

  alias CodingAgentFramework.{Host, Shell.Reaper}

  # MuonTrap's default wait between TERM and KILL.
  @grace 500
  # How long a killed program's exit status is awaited before its port is closed.
  @close 1_000
  # How often a run looks whether its queued input is through: the port tells no one when it is.
  @look 50
  # The most of a program's own words in a logged line.
  @said 500

  # The smallest pipe buffer of the hosts the framework runs on: macOS starts a pipe at 16 KiB.
  @input_max 16_384

  # What git reads from its environment before its own flags and config: a repository other
  # than the one `-C` names, or an ssh other than the one the call chose (F-329's new-3).
  @git_env ~w(GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY
              GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_COMMON_DIR GIT_NAMESPACE GIT_SSH
              GIT_SSH_COMMAND GIT_SSH_VARIANT GIT_CONFIG_PARAMETERS GIT_CONFIG_COUNT)

  @type result :: %{status: non_neg_integer, output: binary}
  @type outcome :: {:ok, result} | {:refused, term} | {:unknown, term}

  @doc """
  Runs `path` with `args` on `host`. Options: `:timeout` (required), milliseconds before the
  program's group is ended; `:reaper`, a `CodingAgentFramework.Shell.Reaper` that ends the
  group if the caller or the VM dies first; `:input`, bytes written to the program's stdin as
  it starts (`Tmux.CLI` loads a paste's text this way, so no text is on a command line); `:cd`,
  the folder the program starts in, on this machine only (F-492: a records repo's act runs in
  its checkout): refused `{:cd, :not_local}` for a host reached over ssh, and `{:cd, :not_dir}`
  unless it is an absolute path to a folder; `:max_output`, the most bytes of output kept, its
  tail, so a program that prints without end holds no more than that; `:started`, a function that
  gets the program's group id once it runs, for a caller that looks at the group (F-1038).

      iex> host = CodingAgentFramework.Host.ssh("box", "/run/bin/ssh", "box", "/run/bin/kill")
      iex> CodingAgentFramework.Shell.run(host, "/run/bin/true", [], timeout: 1_000, cd: "/srv")
      {:refused, {:cd, :not_local}}
      iex> host = CodingAgentFramework.Host.local("laptop", "/run/bin/kill")
      iex> CodingAgentFramework.Shell.run(host, "/run/bin/true", [], timeout: 1_000, cd: "srv")
      {:refused, {:cd, :not_dir}}

  The stdin stays open until the program exits: a program that reads to its end must be told
  the length, as `head -c <n>` is. Input is at most `input_max/0` bytes, which a pipe of the
  usual size holds whole, so the write does not wait on the reader. It fails when no one can
  read it any more: `{:unknown, :input_left}`, unless the status came first. The caller lives
  on, whether it traps exits or not. With input, nothing of the port is left in its mailbox.

  A caller that is killed closes the stdin, so a program that reads to its end ends too. While
  some of the input is not yet in the pipe, only the `:reaper` ends the program.
  """
  @spec run(Host.t(), String.t(), [String.t()], keyword) :: outcome
  def run(%Host{} = host, path, args, opts) do
    timeout = Keyword.fetch!(opts, :timeout)
    input = Keyword.get(opts, :input)
    cd = opts[:cd]

    cond do
      is_binary(input) and byte_size(input) > @input_max ->
        {:refused, {:input, :too_long}}

      cd != nil and host.reach != :local ->
        {:refused, {:cd, :not_local}}

      cd != nil and not (is_binary(cd) and Path.type(cd) == :absolute and File.dir?(cd)) ->
        {:refused, {:cd, :not_dir}}

      true ->
        with {:ok, {exe, argv}} <- command(host, path, args) do
          told = {opts[:reaper], opts[:started]}
          spawn_and_wait(host, exe, argv, timeout, {told, input, cd, opts[:max_output]})
        end
    end
  end

  @doc """
  The most bytes `run/4` writes to a program's stdin (`:input`): 16 384, the smallest usual pipe
  buffer of the hosts the framework runs on, so the write is mostly whole before the program
  reads. Linux gives a user with many pipes smaller ones. The port then holds the rest until
  there is room.

      iex> CodingAgentFramework.Shell.input_max()
      16384
  """
  @spec input_max() :: pos_integer
  def input_max, do: @input_max

  @doc """
  The longest `run/4` with `timeout:` `timeout` takes, in ms (F-245): the timeout, then the
  wait between TERM and KILL, then the wait for the killed program's exit status. A caller that
  waits on a run bounds its wait by this, not by the timeout alone. The local `kill` runs that
  send TERM and KILL are not counted: they end at once (F-245's new-4).

      iex> CodingAgentFramework.Shell.bound(5_000)
      6500
  """
  @spec bound(pos_integer) :: pos_integer
  def bound(timeout) when is_integer(timeout) and timeout > 0, do: timeout + @grace + @close

  @typedoc "A program `start/4` started and the caller has not finished."
  @type started :: %{port: port, pgid: pos_integer | nil, host: Host.t(), reaper: term}

  @doc """
  Starts `path` with `args` on `host` and answers at once, for a program that lives beside its
  caller (a job's forward connection, F-330), not one `run/4` waits on. The caller owns the
  port: its output comes to the caller as `{port, {:data, bytes}}` (stderr merged), and its end
  as a message that `ended/2` reads. The caller ends it with `finish/3`, never by its pid. A caller
  that writes to it itself traps exits. Else a program that ends with input left takes its caller
  along. `tell/2` writes the first line with no such danger.
  Options: `:ssh`, words an ssh to the host takes before its destination, after the host's own
  (`-R` forwards, for example; refused `{:not_ssh, name}` on a local host); `:reaper`, as for
  `run/4`, which ends the group if the caller or the VM dies first.

      {:ok, started} = Shell.start(host, "/run/bin/sh", ["-c", "echo up; sleep 9"], ssh: ["-R", spec])
  """
  @spec start(Host.t(), String.t(), [String.t()], keyword) :: {:ok, started} | {:refused, term}
  def start(%Host{} = host, path, args, opts) do
    extra = Keyword.get(opts, :ssh, [])

    with :ok <- extra_ok(host, extra),
         {:ok, {exe, argv}} <- command(host, path, args) do
      port =
        Port.open({:spawn_executable, exe}, [
          :binary,
          :exit_status,
          :stderr_to_stdout,
          :hide,
          args: with_ssh(argv, extra)
        ])

      pgid =
        case Port.info(port, :os_pid) do
          {:os_pid, os_pid} -> os_pid
          nil -> nil
        end

      reaper = opts[:reaper]
      if reaper && pgid, do: Reaper.hold(reaper, pgid)
      {:ok, %{port: port, pgid: pgid, host: host, reaper: reaper}}
    end
  rescue
    e in ErlangError -> {:refused, {:cannot_start, path, e.original}}
  end

  @doc """
  What `message` says of the end of a program `start/4` started, for the port's owner:

  - `{:exited, status}`: it ended with this status.
  - `{:exited, :input_left}`: it ended, or closed its input, with some of what was written to it
    not read. The port says that a write failed. A status it had not told by then never comes.
  - `:no`: the message says nothing of its end.

  The first end is the one that counts. To an owner that traps exits the port's own exit comes
  after a status too, and reads as `{:exited, :input_left}`.

      iex> started = %{port: port = hd(Port.list()), pgid: nil, host: nil, reaper: nil}
      iex> CodingAgentFramework.Shell.ended(started, {port, {:exit_status, 3}})
      {:exited, 3}
      iex> CodingAgentFramework.Shell.ended(started, {:EXIT, port, :epipe})
      {:exited, :input_left}
      iex> CodingAgentFramework.Shell.ended(started, {port, {:data, "up"}})
      :no
  """
  @spec ended(started, term) :: {:exited, non_neg_integer | :input_left} | :no
  def ended(%{port: port}, {port, {:exit_status, status}}), do: {:exited, status}
  def ended(%{port: port}, {:EXIT, port, _}), do: {:exited, :input_left}
  def ended(_, _), do: :no

  @doc """
  Writes the first `line`, of at most 512 bytes, to a program `start/4` started, for the port's
  owner. Any pipe takes that many bytes whole, so the program can read all of the line or none.

  - `:ok`: the line is in the program's stdin. The program's end is told as before (`ended/2`).
  - `{:refused, :input_left}`: the program was gone, or had closed its input, so it read nothing.
    The owner lives on, whether it traps exits or not, and no message of the port is left or
    comes. What still runs in the program's group is the owner's to end, and so is the reaper's hold.

      {:ok, started} = Shell.start(host, "/run/bin/sh", ["-c", "read -r go && make"], [])
      :ok = Shell.tell(started, "\n")
  """
  @spec tell(started, binary) :: :ok | {:refused, :input_left}
  def tell(%{port: port}, line) when byte_size(line) <= 512 do
    {watch, sent?} = send_input(port, line)
    relink(port)

    # A failed write has ended the port by now. An end by any other reason came after the write.
    unread? =
      receive do
        {:DOWN, ^watch, :port, _, :epipe} -> true
      after
        0 -> not sent?
      end

    if unread? do
      forget(port, watch)
      drain(port)
      {:refused, :input_left}
    else
      Process.demonitor(watch, [:flush])
      :ok
    end
  end

  @doc """
  Ends what `start/4` started. It waits up to `wait` ms for the program's own exit, and
  answers `{:ok, %{status: status, output: output}}` with what it printed since the caller last
  read. Past the wait, `how` says what follows: `:kill` ends its group as a timeout of `run/4`
  does (`{:ok, :killed}`); `:detach` lets it run on, out of the reaper's hold and with its port
  closed, so nothing more of it reaches the caller (`{:ok, :detached}`). A program detached keeps
  the end it has of its own (a forward connection's remote side waits for its job).
  """
  @spec finish(started, non_neg_integer, :kill | :detach) ::
          {:ok, map | :killed | :detached}
  def finish(%{port: port, pgid: pgid, host: host, reaper: reaper}, wait, how) do
    outcome =
      case collect_exit(port, System.monotonic_time(:millisecond) + wait, []) do
        {:ok, _} = exited ->
          exited

        :waiting when how == :kill and pgid != nil ->
          end_group(host.kill, port, pgid)
          {:ok, :killed}

        :waiting ->
          detach(port)
          {:ok, if(how == :kill, do: :killed, else: :detached)}
      end

    if reaper && pgid, do: Reaper.drop(reaper, pgid)
    outcome
  end

  defp collect_exit(port, deadline, acc) do
    receive do
      {^port, {:data, data}} ->
        collect_exit(port, deadline, [acc | data])

      {^port, {:exit_status, status}} ->
        {:ok, %{status: status, output: IO.iodata_to_binary(acc)}}
    after
      max(deadline - System.monotonic_time(:millisecond), 0) -> :waiting
    end
  end

  # Closing the port closes the program's pipes only; the program runs on.
  defp detach(port) do
    Port.close(port)
    drain(port)
  catch
    :error, :badarg -> drain(port)
  end

  defp extra_ok(_host, []), do: :ok
  defp extra_ok(%Host{reach: {:ssh, _, _}}, extra) when is_list(extra), do: :ok
  defp extra_ok(%Host{name: name}, _extra), do: {:refused, {:not_ssh, name}}

  # The extra words go before the `--` that ends ssh's own options.
  defp with_ssh(argv, []), do: argv

  defp with_ssh(argv, extra) do
    {options, ["--" | rest]} = Enum.split_while(argv, &(&1 != "--"))
    options ++ extra ++ ["--" | rest]
  end

  @doc """
  The executable and its arguments that `run/4` would use. Pure. Over ssh, the command is one
  line for the remote shell (`remote_line/2`).

      iex> host = CodingAgentFramework.Host.ssh("box", "/run/bin/ssh", "box", "/run/bin/kill")
      iex> CodingAgentFramework.Shell.command(host, "/run/bin/echo", ["it's"])
      {:ok, {"/run/bin/ssh", ["-o", "BatchMode=yes", "--", "box",
        "LC_ALL='C.UTF-8' LANG='C.UTF-8' '/run/bin/echo' 'it'\\\\''s'"]}}
  """
  @spec command(Host.t(), String.t(), [String.t()]) ::
          {:ok, {String.t(), [String.t()]}} | {:refused, term}
  def command(%Host{reach: reach} = host, path, args) do
    cond do
      Path.type(path) != :absolute ->
        {:refused, {:not_absolute, path}}

      reach == :local ->
        {:ok, {path, args}}

      true ->
        {:ssh, ssh, destination} = reach
        remote = remote_line(host, [path | args])
        {:ok, {ssh, Host.ssh_options(host) ++ ["-o", "BatchMode=yes", "--", destination, remote]}}
    end
  end

  @doc """
  `words` as one line for `host`'s shell, every word quoted. On a host with a `locale` (one
  reached over ssh) the line sets `LC_ALL` and `LANG` to it first. It is the one place a
  command's environment on another host is built: `command/3` sends it, and
  `CodingAgentFramework.Copies` hands it to rsync (`--rsync-path`) and git (`--receive-pack`),
  whose own ssh runs it there.

      iex> host = CodingAgentFramework.Host.ssh("box", "/run/bin/ssh", "box", "/run/bin/kill")
      iex> CodingAgentFramework.Shell.remote_line(host, ["/run/bin/sh", "-c", "echo ü"])
      "LC_ALL='C.UTF-8' LANG='C.UTF-8' '/run/bin/sh' '-c' 'echo ü'"
      iex> local = CodingAgentFramework.Host.local("laptop", "/run/bin/kill")
      iex> CodingAgentFramework.Shell.remote_line(local, ["/run/bin/sh"])
      "'/run/bin/sh'"
  """
  @spec remote_line(Host.t(), [String.t()]) :: String.t()
  def remote_line(%Host{} = host, words) do
    set = for {name, value} <- Host.locale_env(host), do: name <> "=" <> shell_quote(value)
    Enum.join(set ++ Enum.map(words, &shell_quote/1), " ")
  end

  @doc """
  The words the `env` program takes before a git the framework starts (F-339): `-u` of each
  variable git reads before its flags and config (the repository ones, such as `GIT_DIR` and
  `GIT_INDEX_FILE`, the ssh ones, `GIT_CONFIG_PARAMETERS` and `GIT_CONFIG_COUNT`), then the
  call's own `set`. A variable the call sets is not removed, so its value is the call's. An
  embedding app that runs
  inside a git hook, where git sets `GIT_DIR`, still has each `git -C <dir>` act on `<dir>`.
  Pure; the same words on this machine and, inside `remote_line/2`, on another host.

      iex> words = CodingAgentFramework.Shell.git_env([{"GIT_SSH_VARIANT", "simple"}])
      iex> Enum.take(words, 4)
      ["-u", "GIT_DIR", "-u", "GIT_WORK_TREE"]
      iex> List.last(words)
      "GIT_SSH_VARIANT=simple"
      iex> "GIT_SSH_VARIANT" in words
      false
  """
  @spec git_env([{String.t(), String.t()}]) :: [String.t()]
  def git_env(set \\ []) do
    names = for {name, _} <- set, do: name
    unset = for name <- @git_env, name not in names, do: ["-u", name]
    List.flatten(unset) ++ for({name, value} <- set, do: name <> "=" <> value)
  end

  @doc """
  Quotes one word for a POSIX shell.

      iex> CodingAgentFramework.Shell.shell_quote("a b'c")
      "'a b'\\\\''c'"
  """
  @spec shell_quote(String.t()) :: String.t()
  def shell_quote(word), do: "'" <> String.replace(word, "'", "'\\''") <> "'"

  defp spawn_and_wait(host, exe, argv, timeout, {{reaper, started}, input, cd, most}) do
    port =
      Port.open(
        {:spawn_executable, exe},
        [:binary, :exit_status, :stderr_to_stdout, :hide, args: argv] ++
          if(cd, do: [cd: cd], else: [])
      )

    # A program that has already exited has closed its port, and the port has no pid left; its
    # output and exit status are in the mailbox all the same, and there is no group to hold.
    pgid =
      case Port.info(port, :os_pid) do
        {:os_pid, os_pid} -> os_pid
        nil -> nil
      end

    if reaper && pgid, do: Reaper.hold(reaper, pgid)
    if started && pgid, do: started.(pgid)
    said = if input, do: said(port, []), else: []
    {watch, _sent?} = if input, do: send_input(port, input), else: {nil, false}
    deadline = System.monotonic_time(:millisecond) + timeout
    outcome = collect(host, port, pgid, {deadline, timeout, most, watch}, input == nil, said)
    if outcome == {:unknown, :input_left}, do: left_unread(host, exe, pgid, said)
    if watch, do: forget(port, watch)
    # Dropped only once the exit was taken or the KILL sent: the reaper never aims at an ended
    # command's id.
    if reaper && pgid, do: Reaper.drop(reaper, pgid)
    outcome
  rescue
    e in ErlangError -> {:refused, {:cannot_start, exe, e.original}}
  end

  # A write no one can read ends the port with `:epipe`, which would end a linked caller too. So
  # the port is watched by a monitor, and the link, which closes it when the caller dies, is off
  # until the write is through (`relink/1`).
  defp send_input(port, input) do
    watch = Port.monitor(port)
    Process.unlink(port)
    {watch, command?(port, input)}
  end

  # Links the port again if its queue is empty, and says whether it did. A write the pipe did not
  # take whole can still fail. Only the caller writes, so an empty queue stays empty.
  defp relink(port), do: Port.info(port, :queue_size) == {:queue_size, 0} and link(port)

  # A port that is closed takes nothing: its last messages say why.
  defp command?(port, input) do
    Port.command(port, input)
  rescue
    ArgumentError -> false
  end

  # The port may have closed since the write.
  defp link(port) do
    Process.link(port)
  rescue
    ErlangError -> false
  end

  # What the program printed so far.
  defp said(port, acc) do
    receive do
      {^port, {:data, data}} -> said(port, [acc | data])
    after
      0 -> acc
    end
  end

  # The program may live on with its input closed, and its exit can't be heard. So its group is
  # ended as at a timeout, unless TERM finds no group: then nothing is left to end. The id is not
  # reused within the grace, as the reaper's kills rely on too.
  defp left_unread(host, exe, pgid, said) do
    text = said |> tail(@said) |> inspect()
    Logger.warning("#{exe}, for #{host.name}, left its input unread; it had printed #{text}")

    if pgid && kill_run(host, "TERM", pgid) != :no_group do
      receive do
      after
        @grace -> kill_run(host, "KILL", pgid)
      end
    end
  end

  # A run with input, though an empty one, leaves the caller no message (`forget/2`).
  defp kill_run(host, name, pgid) do
    args = ["-s", name, "--", "-#{pgid}"]

    case spawn_and_wait(host, host.kill, args, @close, {{nil, nil}, "", nil, nil}) do
      {:ok, %{status: 1}} -> :no_group
      _ -> :sent
    end
  end

  # Nothing of a port that was given input comes to the caller from here on.
  defp forget(port, watch) do
    Process.demonitor(watch, [:flush])
    Process.unlink(port)

    receive do
      {:EXIT, ^port, _} -> :ok
    after
      0 -> :ok
    end
  end

  # While the link is off, each turn tries to take it back, and waits at most `@look`.
  defp collect(host, port, pgid, {deadline, timeout, most, watch} = bounds, linked?, acc) do
    linked? = linked? or relink(port)
    left = max(deadline - System.monotonic_time(:millisecond), 0)
    wait = if linked?, do: left, else: min(left, @look)

    receive do
      {^port, {:data, data}} ->
        collect(host, port, pgid, bounds, linked?, keep([acc | data], most))

      {^port, {:exit_status, status}} ->
        {:ok, %{status: status, output: tail(acc, most)}}

      # A port tells a status before its end, so none comes any more.
      {:DOWN, ^watch, :port, _, _} ->
        {:unknown, :input_left}
    after
      wait ->
        if wait < left do
          collect(host, port, pgid, bounds, linked?, acc)
        else
          if pgid, do: end_group(host.kill, port, pgid, watch), else: close(port, watch)
          {:unknown, {:timeout, timeout}}
        end
    end
  end

  # With `max_output`, the output read so far is cut to its tail once it holds twice the bound,
  # so a long run holds at most that much at once.
  defp keep(acc, nil), do: acc

  defp keep(acc, most) do
    if IO.iodata_length(acc) > 2 * most, do: tail(acc, most), else: acc
  end

  defp tail(acc, nil), do: IO.iodata_to_binary(acc)

  defp tail(acc, most) do
    bytes = IO.iodata_to_binary(acc)
    size = byte_size(bytes)
    if size > most, do: binary_part(bytes, size - most, most), else: bytes
  end

  # The port is open and its exit not taken, so the program's pid, the group's id, is still its.
  # Once the exit comes, no KILL follows: the id may be free.
  defp end_group(kill, port, pgid, watch \\ nil) do
    signal(kill, "TERM", pgid)

    receive do
      {^port, {:exit_status, _}} ->
        drain(port)
    after
      @grace ->
        signal(kill, "KILL", pgid)
        close(port, watch)
    end
  end

  @doc false
  # Also the reaper's: `name` (TERM or KILL) to the group whose id is `pgid`, with this
  # machine's `kill`.
  @spec signal(String.t(), String.t(), pos_integer) :: :ok
  def signal(kill, name, pgid) do
    System.cmd(kill, ["-s", name, "--", "-#{pgid}"], stderr_to_stdout: true)
    :ok
  end

  # A killed program's exit status could arrive after a `Port.close/1`, in the caller's mailbox,
  # which a GenServer does not expect. So the status of the program just killed is awaited, for
  # a bounded time, and the port is closed only when it does not come.
  defp close(port, watch) do
    receive do
      {^port, {:exit_status, _}} -> :ok
      {:DOWN, ^watch, :port, _, _} -> :ok
    after
      @close -> Port.close(port)
    end

    drain(port)
  catch
    :error, :badarg -> drain(port)
  end

  defp drain(port) do
    receive do
      {^port, _} -> drain(port)
    after
      0 -> :ok
    end
  end
end
