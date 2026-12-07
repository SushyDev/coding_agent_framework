defmodule CodingAgentFramework.Runs.Drain do
  @moduledoc """
  The child that ends each run on another host's stream before a stop (F-354,
  `model/tla/RemoteRun.tla`'s `Drain` and `StopDrained`). A wrapper whose run goes on another
  host (`Runs.Remote`) keeps its chunked response open on the hooks' listener for the job's
  log; the plug's process that streams it registers here first (`follow/2`).

  The embedding app starts it right after `Jobs`, under a `:rest_for_one` supervisor, so a
  stop ends it before `Jobs` and before the hooks' listener, which starts earlier. It does
  nothing while it runs. It traps exits, so `terminate/2` runs when its supervisor stops it:
  it tells each follower to stop, and each writes `ended unknown stopping` and ends its run's
  process with no cancel. The wrapper prints `caf-run: run on <host> not followed to its end
  (stopping); job <id> may still be running` and exits 69. The job is not stopped: it runs on,
  its row owed and its slot held, as a restart leaves them, and the next start's `Jobs`
  settles the row from the host, which frees the slot. A follower whose job it never read
  started (still queued for its lease inside `Jobs.run/6`, F-359) reads the job's row once its
  run's process is dead: a row `asked` or `interrupted`, or none, means nothing was sent, so it
  writes `retry stopping …` instead (F-414), and the wrapper asks again, once the node is back,
  as a new job of its run (`Runs.Remote`). `terminate/2` waits for every follower
  to answer, end, or leave, at most `timeout:` ms (2,000 by default), and logs those it did not
  hear from. The supervisor's `shutdown` for it must be above `timeout:`.

  With a `Runs.Follow` (F-456) a follower whose job may still run writes `follow` instead of
  `ended unknown stopping`: the wrapper reads its run's row through the restart, and exits 69
  only past its own wait.

  Once drained, or while it is not started, there is nothing to follow: the plug answers a new
  run on another host `retry stopping …` (F-414), and nothing runs.

      children = [
        {CodingAgentFramework.Jobs, dir: dir, copies: copies, hosts: hosts, on_late_end: &route/1},
        Supervisor.child_spec({CodingAgentFramework.Runs.Drain, []}, shutdown: 8_000)
      ]

      {:ok, ref} = CodingAgentFramework.Runs.Drain.follow(drain)
      # ... stream; on {:caf_runs_stop, ^ref, from}: write the end, then
      send(from, {:caf_runs_stopped, ref})
      CodingAgentFramework.Runs.Drain.leave(drain, ref)
  """

  use GenServer

  require Logger

  @timeout 2_000
  # How long a follower's ask to be followed waits: the drain does nothing else.
  @follow 1_000

  @doc "Starts the drain's child. Options: `timeout:` (ms)."
  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc """
  Follows `pid` (the caller by default) until it leaves or ends. Answers `{:ok, ref}`: at a
  stop `pid` gets `{:caf_runs_stop, ref, from}` and answers `from` with
  `{:caf_runs_stopped, ref}` once its stream is ended. Answers `{:refused, :stopping}` when
  `drain` is nil, ended, or not answering: nothing would end the stream at a stop.

      iex> CodingAgentFramework.Runs.Drain.follow(nil)
      {:refused, :stopping}
  """
  @spec follow(pid | nil, pid) :: {:ok, reference} | {:refused, :stopping}
  def follow(drain, pid \\ self())
  def follow(nil, _pid), do: {:refused, :stopping}

  def follow(drain, pid) do
    GenServer.call(drain, {:follow, pid}, @follow)
  catch
    :exit, _ -> {:refused, :stopping}
  end

  @doc "Stops following `ref`: its stream ended by itself."
  @spec leave(pid | nil, reference) :: :ok
  def leave(nil, _ref), do: :ok

  def leave(drain, ref) do
    send(drain, {:caf_runs_leave, ref})
    :ok
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    {:ok, %{timeout: Keyword.get(opts, :timeout, @timeout), followers: %{}}}
  end

  @impl true
  def handle_call({:follow, pid}, _from, s) do
    ref = Process.monitor(pid)
    {:reply, {:ok, ref}, put_in(s.followers[ref], pid)}
  end

  @impl true
  def handle_info({:caf_runs_leave, ref}, s) do
    Process.demonitor(ref, [:flush])
    {:noreply, %{s | followers: Map.delete(s.followers, ref)}}
  end

  def handle_info({:DOWN, ref, :process, _, _}, s),
    do: {:noreply, %{s | followers: Map.delete(s.followers, ref)}}

  def handle_info(_other, s), do: {:noreply, s}

  @impl true
  def terminate(_reason, %{followers: followers, timeout: timeout}) do
    for {ref, pid} <- followers, do: send(pid, {:caf_runs_stop, ref, self()})
    deadline = System.monotonic_time(:millisecond) + timeout

    case await(Map.keys(followers), deadline) do
      [] -> :ok
      left -> Logger.warning("caf: #{length(left)} remote run(s) not ended at the stop's drain")
    end
  end

  # Each follower answers, ends, or leaves (its stream ended by itself as the stop came).
  defp await([], _deadline), do: []

  defp await(refs, deadline) do
    left = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {:caf_runs_stopped, ref} -> await(List.delete(refs, ref), deadline)
      {:caf_runs_leave, ref} -> await(List.delete(refs, ref), deadline)
      {:DOWN, ref, :process, _, _} -> await(List.delete(refs, ref), deadline)
    after
      left -> refs
    end
  end
end
