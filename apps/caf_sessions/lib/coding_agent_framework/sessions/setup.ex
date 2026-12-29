defmodule CodingAgentFramework.Sessions.Setup do
  @moduledoc """
  Runs a project's setup commands in a new worktree on this host (F-891, unit 7g;
  `model/tla/HostSeat.tla`, rules 10 to 12). No process: `run/3` runs in its caller's own process, which
  has nothing else to do meanwhile.

  - **Each command leads a process group, and the caller keeps it before the command runs.** The
    program waits for a line first, and `keep:` is called before that line is sent. So a node that dies
    at any point finds every group that ran something.
  - **A command is over once its whole group is gone.** What it left in the background is ended too:
    TERM, a grace, then KILL. A group that nobody can read is not gone.
  - **It answers a refusal only when nothing of it runs.** Else it answers `{:unknown, {:setup_left, what}}`,
    and the caller calls `end_group/3` until that says `:ok`.
  - **An end stops it.** On the message `:look` it asks `stop?:`, and so it does before each command.

  A command sees the project's `env` and nothing else. The end of its output is in the refusal, for
  people to read, so a setup must print no secret. A setup that was cut runs again from its first
  command, so each must bear being run twice.
  """

  alias CodingAgentFramework.Holder.Process, as: Held
  alias CodingAgentFramework.{Programs, Shell}
  alias CodingAgentFramework.Sessions.Worktree
  alias CodingAgentFramework.Shell.Reaper

  @grace 5_000
  @read 10_000
  @again 50
  @output 2_000

  # An end of file is a caller that died before the group was kept.
  @wait ~S(read -r x || exit 1; cd -- "$1" || exit 1; shift; exec "$@" </dev/null)

  @typedoc "A group's leader: its pid and start time."
  @type group :: {pos_integer, String.t()}

  @doc """
  Runs `project.setup`, one command after the other, in the folder `path`. Options:

  - `until:`, when the setup's time is over, in ms of the monotonic clock;
  - `keep:`, a function of a `t:group/0`, or nil once it is gone, that answers `:ok` once it is stored;
  - `stop?:`, a function that says whether nobody wants the start any more;
  - `reaper:`, as `CodingAgentFramework.Shell.start/4` takes it, and optionally `grace:` (ms between
    TERM and KILL, and after KILL, 5 000 by default).

  Answers `:ok`, `{:refused, :given_up}`, `{:refused, {:setup, command, why, output}}` with `why` an exit
  status or `:timeout`, or `{:unknown, reason}`. With the reason `{:setup_not_begun, command}` the shell was
  gone before `command` began: nothing of it ran, its group is gone, and the setup can be run again.

      Setup.run(programs, project, "/home/me/caf/worktrees/app/fix", until: until, keep: keep,
        stop?: fn -> false end, reaper: reaper)
      #=> {:refused, {:setup, "/usr/bin/make deps", 2, "make: *** No rule to make target 'deps'."}}
  """
  @spec run(Programs.t(), map, String.t(), keyword) :: :ok | {:refused, term} | {:unknown, term}
  def run(programs, project, path, opts) do
    with {:ok, paths} <- Programs.take(programs, [:env, :sh, :ps, :kill]) do
      s = opts |> Map.new() |> Map.merge(%{programs: programs, paths: paths})

      Enum.reduce_while(project.setup, :ok, fn command, :ok ->
        args = Worktree.env_args(project) ++ [paths.sh, "-c", @wait, "caf-setup", path | command]

        case one(s, args, Enum.join(command, " ")) do
          :ok -> {:cont, :ok}
          other -> {:halt, other}
        end
      end)
    end
  end

  defp one(s, args, command) do
    cond do
      s.stop?.() -> {:refused, :given_up}
      left(s) == 0 -> {:refused, {:setup, command, :timeout, ""}}
      true -> begin(s, args, command)
    end
  end

  defp begin(s, args, command) do
    host = s.programs.host

    with {:ok, started} <- Shell.start(host, s.paths.env, args, reaper: s.reaper) do
      read = [env: s.paths.env, ps: s.paths.ps, timeout: @read]

      with pid when pid != nil <- started.pgid,
           {:ok, start} <- Held.started(host, pid, read),
           :ok <- s.keep.({pid, start}) do
        ran = with :ok <- Shell.tell(started, "\n"), do: await(started, s, "")
        over(ran, s, {pid, start}, command)
      else
        # It got no line, so nothing of the command ran.
        why ->
          Shell.finish(started, 0, :kill)
          {:unknown, {:setup_not_kept, why}}
      end
    end
  end

  # Until the command exits, its time is over, or an end comes.
  defp await(%{port: port} = started, s, out) do
    receive do
      {^port, {:data, data}} ->
        await(started, s, tail(out <> data))

      {^port, {:exit_status, status}} ->
        if s.reaper, do: Reaper.drop(s.reaper, started.pgid)
        {status, out}

      :look ->
        if s.stop?.(), do: stop(started, :given_up, out), else: await(started, s, out)
    after
      left(s) -> stop(started, :timeout, out)
    end
  end

  defp stop(started, why, out) do
    Shell.finish(started, 0, :kill)
    {why, out}
  end

  # The shell was gone before the line, so nothing of the command ran.
  defp over({:refused, :input_left}, s, {pid, _start} = group, command) do
    if s.reaper, do: Reaper.drop(s.reaper, pid)

    with :ok <- end_group(s.programs, group, grace: Map.get(s, :grace, @grace)) do
      s.keep.(nil)
      {:unknown, {:setup_not_begun, command}}
    end
  end

  defp over({why, out}, s, group, command) do
    with :ok <- end_group(s.programs, group, grace: Map.get(s, :grace, @grace)) do
      # One that stays stored is found gone later.
      s.keep.(nil)

      case why do
        0 -> :ok
        :given_up -> {:refused, :given_up}
        why -> {:refused, {:setup, command, why, String.replace_invalid(out)}}
      end
    end
  end

  @doc """
  Ends what is left of a setup's `group` on this host, of this boot: TERM, `grace:` ms, KILL, and `grace:`
  ms again. Nothing is signaled while the group can't be read: it is read again for up to `grace:` ms,
  since a group that ends between the kernel's answer and `ps`'s reads so (F-1042). A group whose number
  another program has now is gone. Answers `:ok` once it is gone, or `{:unknown, {:setup_left, what}}` with the
  processes that still run, `%{pid, name}`, or why nobody can say.
  """
  @spec end_group(Programs.t(), group, keyword) :: :ok | {:unknown, {:setup_left, term}}
  def end_group(programs, group, opts) do
    signal(programs, group, [nil, "TERM", "KILL"], Keyword.get(opts, :grace, @grace))
  end

  @doc "Reads whether a setup's `group` is gone, and signals nothing. Answers as `end_group/3`."
  @spec look(Programs.t(), group) :: :ok | {:unknown, {:setup_left, term}}
  def look(programs, group), do: signal(programs, group, [nil], 0)

  defp signal(programs, group, signals, grace) do
    Enum.reduce_while(signals, :ok, fn signal, _ ->
      if signal, do: Shell.signal(programs.host.kill, signal, elem(group, 0))
      now = now()

      case gone(programs, group, if(signal, do: now + grace, else: now), now + grace) do
        :ok -> {:halt, :ok}
        {:ok, processes} -> {:cont, {:unknown, {:setup_left, processes}}}
        why -> {:halt, {:unknown, {:setup_left, why}}}
      end
    end)
  end

  # A group that lives is waited for until `until`, and one that can't be read until `unread`.
  defp gone(programs, group, until, unread) do
    case Held.left(programs, [group], timeout: @read) do
      {:ok, []} ->
        :ok

      other ->
        if now() < if(match?({:ok, _}, other), do: until, else: unread) do
          Process.sleep(@again)
          gone(programs, group, until, unread)
        else
          other
        end
    end
  end

  defp tail(out) when byte_size(out) <= @output, do: out
  defp tail(out), do: binary_part(out, byte_size(out) - @output, @output)

  defp left(s), do: max(s.until - now(), 0)
  defp now, do: System.monotonic_time(:millisecond)
end
