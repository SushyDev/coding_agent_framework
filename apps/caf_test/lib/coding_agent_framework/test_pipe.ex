defmodule CodingAgentFramework.TestPipe do
  @moduledoc """
  Writes to a named pipe from a program of its own, never from the test VM (F-1041).

  `File.write!/2` on a pipe opens it, and the open waits for a reader. It blocks the VM's file
  server, so every file call of the VM waits with it, and ExUnit cannot end the test either. Here
  `sh` opens the pipe, and the VM only waits for a message, within a bound.

  When nobody reads within the bound, the program is ended and the call raises
  `nobody reads <path>`. When the calling process ends, killed by ExUnit's timeout included, a
  guard process ends the program too. A VM that is itself killed leaves its blocked `sh` behind;
  that case is not covered.

  Tests call it as `TestHost.write_pipe!/2`, with the arguments of `File.write!/2`.

      write_pipe!(fifo, "go\\n")
  """

  alias CodingAgentFramework.TestHost

  # What a reader may take to open the pipe, on an idle host. A reader that comes late still ends
  # the wait; this is only the bound past which nobody is assumed to read.
  @reader_bound 10_000

  @doc """
  Writes `data` (a binary without a NUL byte) to the pipe at `path` and returns `:ok` once a
  reader has taken it. Raises `nobody reads <path>` after `bound` ms, `TestHost.scaled(10_000)`
  when left out.
  """
  @spec write!(Path.t(), binary(), pos_integer()) :: :ok
  def write!(path, data, bound \\ nil) when is_binary(data) do
    if String.contains?(data, <<0>>), do: raise(ArgumentError, "a pipe write holds no NUL byte")
    bound = bound || TestHost.scaled(@reader_bound)
    ref = make_ref()
    owner = self()
    {guard, mon} = spawn_monitor(fn -> guard(owner, ref, path, data, bound) end)

    receive do
      {^ref, :ok} ->
        Process.demonitor(mon, [:flush])
        :ok

      {^ref, :nobody_reads} ->
        Process.demonitor(mon, [:flush])
        raise "nobody reads #{path}"

      {^ref, {:failed, status, output}} ->
        Process.demonitor(mon, [:flush])
        raise "writing to #{path} failed with status #{status}: #{output}"

      {:DOWN, ^mon, :process, ^guard, reason} ->
        raise "the writer to #{path} ended: #{inspect(reason)}"
    end
  end

  # The guard owns the port, so it sees the program's end and the owner's end alike.
  defp guard(owner, ref, path, data, bound) do
    watch = Process.monitor(owner)

    port =
      Port.open({:spawn_executable, TestHost.program!(:sh)}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        args: ["-c", ~s(printf %s "$2" > "$1"), "sh", path, data]
      ])

    # A program that ended already has no port to ask: its exit status is in the mailbox (F-1085).
    os_pid = with {:os_pid, pid} <- Port.info(port, :os_pid), do: pid
    deadline = System.monotonic_time(:millisecond) + bound

    case collect(port, watch, deadline, "") do
      {:exit, 0, _} ->
        send(owner, {ref, :ok})

      {:exit, status, output} ->
        send(owner, {ref, {:failed, status, String.trim(output)}})

      :late ->
        stop(port, os_pid)
        send(owner, {ref, :nobody_reads})

      :owner_down ->
        stop(port, os_pid)
    end
  end

  defp collect(port, watch, deadline, output) do
    left = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^port, {:data, data}} -> collect(port, watch, deadline, output <> data)
      {^port, {:exit_status, status}} -> {:exit, status, output}
      {:DOWN, ^watch, :process, _, _} -> :owner_down
    after
      left -> :late
    end
  end

  # Ends the program, then waits for the port to report it, so none is left when the call ends.
  defp stop(port, os_pid) do
    if os_pid, do: System.cmd(TestHost.program!(:kill), ["-KILL", Integer.to_string(os_pid)])

    receive do
      {^port, {:exit_status, _}} -> :ok
    after
      TestHost.scaled(5_000) -> raise "the writer #{os_pid} did not end"
    end
  end
end
