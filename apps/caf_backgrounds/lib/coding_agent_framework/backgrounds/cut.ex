defmodule CodingAgentFramework.Backgrounds.Cut do
  @moduledoc """
  One cut of a background command that only waits, to its answer (F-888,
  `model/tla/ScriptCut.tla`). A move asks it, in place of the stop with TERM (`Backgrounds.Stop`):
  no trap runs, so a run on another host goes on, and no script sees its client end.

  1. **Stop where it stands.** SIGSTOP goes to each process by itself, from the top down: one is
     sent it once its parent reads as stopped. The host is read until all are stopped, for
     `still:` ms at most.
  2. **Look.** With nothing moving, `look:` says whether the command still only waits.
  3. **Mark.** The command's row says `cut`, and then `mark:` marks the runs of its clients.
  4. **KILL**, one by one from the bottom up, for `rounds:` rounds.

  When 1 or 2 says no, fails or passes its bound, every process that was sent a SIGSTOP gets
  SIGCONT, from the bottom up, and the answer says that the command works.

  **Why from the bottom up.** When a process ends and leaves a process group below it orphaned with
  a stopped member, the kernel sends that group SIGHUP and SIGCONT, and a trap would run. And a
  shell with `set -m` that runs while its child is stopped goes on without it.

  What it sends is on the row first, so a restart goes on from it: `stilling` lets the command go
  on (`let_go/2`), and `cut` ends it. Each signal checks the pid and the start time as it is sent.
  """

  alias CodingAgentFramework.Backgrounds.{Processes, Stop, Tree}
  alias CodingAgentFramework.Holder

  @type seen :: %{processes: [Tree.held()], clients: [Tree.held()]}
  @type look :: (seen -> :waits | {:works, term} | {:unknown, term})

  @doc """
  Runs the cut from where its row says it is. `look` is nil after a restart. Answers as
  `Backgrounds.cut/6`, or `{:unknown, {:still, reason}}` while something of the command may be
  stopped: its row stays as it is, and `Backgrounds` runs it again.
  """
  @spec run(map) :: {:ok, map} | {:refused, {:works, term}} | {:unknown, term}
  def run(%{stop: "stilling", look: nil} = c), do: let_go(c, :restarted)
  def run(%{stop: "stilling"} = c), do: still(c, [], now() + c.still)
  def run(%{stop: "cut", round: 0} = c), do: again(c)
  def run(%{stop: "cut"} = c), do: kill(c, now())

  # Spec actions Still, Look and GiveUp.
  defp still(c, sent, until) do
    with {:ok, read, tree} <- Stop.host(c),
         running = Enum.reject(tree.down, &stopped?(read, &1)),
         :ok <- ours(tree, sent, running),
         {:ok, c} <- Stop.keep(c, tree.down, tree.clients) do
      cond do
        tree.down == [] -> {:ok, %{gone: true}}
        running == [] -> look(c, tree)
        now() >= until -> let_go(c, {:not_stopped, running})
        true -> still(c, sent ++ send_stop(c, read, running, sent, until), until)
      end
    else
      {_, why} -> let_go(c, why)
    end
  end

  # A command with a protected process does more than wait. One that somebody else stopped is left
  # as it is, since a SIGCONT would undo that.
  defp ours(%{spared: [_ | _] = spared}, _sent, _running), do: {:works, {:protected, spared}}

  defp ours(%{down: down}, [], running) when length(running) < length(down),
    do: {:works, {:stopped, down -- running}}

  defp ours(_tree, _sent, _running), do: :ok

  defp send_stop(c, read, running, sent, until) do
    pids = Enum.map(running, & &1.pid)
    next = Enum.reject(running, &(&1 in sent or read.procs[&1.pid].ppid in pids))
    Enum.each(next, &signal(c, &1, "STOP"))
    if next == [], do: Stop.pause(min(c.poll, max(until - now(), 0)))
    next
  end

  # Written before the mark: a restart that finds the mark alone would let a script go on whose
  # results are owed (Break MarkFirst).
  defp look(c, tree) do
    cut = %{c | stop: "cut", clients: tree.clients}
    fields = [stop: "cut", stop_round: 0, stop_found: Stop.found(cut)]

    with :ok <- asked(c, Map.new(processes: tree.down, clients: tree.clients)),
         :ok <- c.store.(fields) do
      mark(cut)
    else
      {_, why} -> let_go(c, why)
    end
  end

  # In a process of its own: whatever it does, the command does not stand still for it. The timer
  # ends it at its bound, also when this process ends first, so the receive has an end too.
  defp asked(%{look: look} = c, seen) do
    {pid, ref} = spawn_monitor(fn -> exit({:looked, look.(seen)}) end)
    {:ok, timer} = :timer.kill_after(c.look_bound, pid)

    receive do
      {:DOWN, ^ref, _, _, said} ->
        :timer.cancel(timer)

        case said do
          {:looked, :waits} -> :ok
          {:looked, {:works, why}} -> {:works, why}
          {:looked, other} -> {:unknown, {:look, other}}
          :killed -> {:unknown, {:look, :timeout}}
          reason -> {:unknown, {:look, reason}}
        end
    end
  end

  # After a restart all of it is still stopped, unless somebody else let it go on.
  defp again(c) do
    with {:ok, read, tree} <- Stop.host(c) do
      if Enum.all?(tree.down, &stopped?(read, &1)),
        do: mark(c),
        else: let_go(c, :went_on)
    else
      {_, why} -> {:unknown, {:still, why}}
    end
  end

  # Spec action Mark. Until it is done, nothing is ended.
  defp mark(c) do
    case c.clients == [] || c.mark.(Stop.callers(c)) do
      ok when ok in [true, :ok] -> kill(c, now())
      {_, why} -> {:unknown, {:still, {:mark, why}}}
    end
  end

  # Spec actions Kill and Killed. Only a read that finds nothing says that it is done.
  defp kill(c, until) do
    with {:ok, _read, tree} <- Stop.host(c),
         {:ok, c} <- Stop.keep(c, tree.down, c.clients) do
      cond do
        tree.down == [] ->
          Stop.ended(c)

        now() < until ->
          Stop.pause(min(c.poll, max(until - now(), 0)))
          kill(c, until)

        c.round >= c.rounds ->
          {:unknown, {:left, tree.down}}

        true ->
          tree.down |> Enum.reverse() |> Enum.each(&signal(c, &1, "KILL"))
          c = %{c | round: c.round + 1}

          with :ok <- c.store.(stop: "cut", stop_round: c.round),
               do: kill(c, now() + c.pause),
               else: ({_, why} -> {:unknown, {:still, why}})
      end
    else
      {_, why} -> {:unknown, {:still, why}}
    end
  end

  @doc """
  Lets a command go on: SIGCONT to each of `c.stored`, from the bottom up, whether or not it reads
  as stopped, since a SIGSTOP may be taken late (spec action Cont). A signal with no answer is sent
  again for `c.still` ms, and holds back those above it. Then the rest are sent theirs too.

  Answers `{:refused, {:works, why}}`, or `{:unknown, {:still, {:stopped, processes}}}` when some of
  it still reads as stopped. It needs `procs`, `stored`, `poll` and `still`, and stores nothing.
  """
  @spec let_go(map, term) :: {:refused, {:works, term}} | {:unknown, term}
  def let_go(c, why), do: let_go(c, Enum.reverse(c.stored), why, now() + c.still)

  defp let_go(c, up, why, until) do
    case Enum.drop_while(up, &gone_on?(c, &1)) do
      [] ->
        {:refused, {:works, why}}

      left ->
        if now() < until do
          Stop.pause(c.poll)
          let_go(c, left, why, until)
        else
          left |> Enum.reject(&gone_on?(c, &1)) |> stand(c, why)
        end
    end
  end

  # One that no signal may reach, such as another user's, was never stopped either.
  defp stand(left, c, why) do
    with {:ok, read} <- Processes.read(c.procs, []),
         [] <- Enum.filter(left, &stopped?(read, &1)) do
      {:refused, {:works, why}}
    else
      {:unknown, why} -> {:unknown, {:still, why}}
      stopped -> {:unknown, {:still, {:stopped, stopped}}}
    end
  end

  defp gone_on?(c, held), do: match?({:ok, _}, signal(c, held, "CONT"))

  defp signal(c, held, signal), do: Holder.Process.signal(c.procs, held, signal)

  defp stopped?(read, %{pid: pid, start: start}),
    do: match?(%{stopped: true, start: ^start}, read.procs[pid])

  defp now, do: System.monotonic_time(:millisecond)
end
