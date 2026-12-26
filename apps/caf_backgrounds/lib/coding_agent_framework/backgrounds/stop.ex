defmodule CodingAgentFramework.Backgrounds.Stop do
  @moduledoc """
  One stop of a background command, to its answer (F-888, `model/tla/BackgroundStop.tla`).
  `Backgrounds` runs it in a process of its own, so its waits hold nothing else.

  Each round reads the host, stores what it found, and only then signals it: TERM to all first,
  then KILL for `rounds:` rounds. Each signal's shell checks the pid and the start time as it
  sends. Between rounds the host is read each `poll:` ms. Such a read stores what is new too, as
  a process it saw may lose its parent before the next one. The first read that finds nothing
  gives the answer. No other read does, and no signal's answer does.

  It writes nothing itself: `store:` and `guards:` ask `Backgrounds`, which alone writes its rows.
  A host or a store that does not answer ends the stop as unknown, before the next signal.
  """

  alias CodingAgentFramework.Backgrounds.{Processes, Tree}
  alias CodingAgentFramework.{Holder, Shell}

  @type c :: %{
          procs: Holder.Process.t(),
          files: map,
          command: Tree.held(),
          boot: String.t() | nil,
          stored: [Tree.held()],
          clients: [Tree.held()],
          spared: [map],
          stop: String.t(),
          round: non_neg_integer,
          store: (keyword -> :ok | {:unknown, term}),
          guards: (-> {:ok, [Tree.guard()]} | {:unknown, term}),
          runs: ([String.t()] -> {:ok, [map]} | {:unknown, term}),
          grace: non_neg_integer,
          pause: non_neg_integer,
          poll: pos_integer,
          rounds: pos_integer
        }

  @doc """
  Runs the stop from where its row says it is: `asked` begins with a read and TERM; `termed` and
  `killed`, after a restart, wait their time again and read. Answers as `Backgrounds.stop/5`.
  """
  @spec run(c) :: {:ok, map} | {:refused, term} | {:unknown, term}
  def run(%{stop: "asked"} = c), do: read(c, now())
  def run(c), do: wait(c)

  defp wait(c), do: wait(c, now() + if(c.stop == "termed", do: c.grace, else: c.pause))

  defp wait(c, until) do
    pause(min(c.poll, max(until - now(), 0)))
    read(c, until)
  end

  defp read(c, until) do
    with {:ok, _read, tree} <- host(c) do
      c = %{c | spared: Enum.uniq_by(c.spared ++ tree.spared, & &1.pid)}
      # Its process is a protected one, such as a server, or has become one: it is not ended.
      protected = Enum.any?(tree.spared, &(&1.pid == c.command.pid))

      # A refusal says that nothing was done.
      if protected and c.stop == "asked" and c.stored == [],
        do: {:refused, {:protected, spared(c)}},
        else:
          with(
            {:ok, c} <- keep(c, held(tree), tree.clients),
            do: next(c, tree, protected, until)
          )
    end
  end

  @doc false
  # One read of the host, and the command's processes in it. `Backgrounds.Cut` reads so too.
  def host(c) do
    with {:ok, read} <- Processes.read(c.procs, [], c.files),
         {:ok, guards} <- c.guards.(),
         do: {:ok, read, Tree.find(read, [c.command | c.stored], c.boot, guards)}
  end

  defp next(c, tree, protected, until) do
    cond do
      protected -> {:unknown, {:protected, spared(c)}}
      tree.found == [] -> ended(c)
      now() < until -> wait(c, until)
      c.stop != "asked" and c.round >= c.rounds -> {:unknown, {:left, held(tree)}}
      true -> signal(c, tree.targets)
    end
  end

  @doc false
  # Spec actions Read and Poll: what a read found is on the row before anything follows from it.
  # The next read may find it by nothing else.
  def keep(c, held, clients) do
    stored = Enum.uniq(c.stored ++ held)
    clients = Enum.uniq(c.clients ++ clients)
    kept = %{c | stored: stored, clients: clients}

    if kept == c do
      {:ok, c}
    else
      with :ok <- c.store.(stop_found: found(kept)), do: {:ok, kept}
    end
  end

  defp held(%{targets: targets}), do: Enum.map(targets, &elem(&1, 1))

  defp signal(c, targets) do
    {signal, stop, round} =
      if c.stop == "asked", do: {"TERM", "termed", 0}, else: {"KILL", "killed", c.round + 1}

    # Its answers decide nothing: the next read says what still runs.
    for {how, held} <- targets,
        do: Holder.Process.signal(c.procs, held, signal, group: how == :group)

    with :ok <- c.store.(stop: stop, stop_round: round),
         do: wait(%{c | stop: stop, round: round})
  end

  @doc false
  def ended(%{stored: []}), do: {:ok, %{gone: true}}
  def ended(c), do: {:ok, %{stopped: true, runs: runs(c), spared: spared(c)}}

  @doc false
  # As a run's row names its caller.
  def callers(c), do: for(client <- c.clients, do: "#{client.pid} #{client.start}")

  defp runs(%{clients: []}), do: []

  defp runs(c) do
    callers = callers(c)

    case c.runs.(callers) do
      {:ok, rows} -> for caller <- callers, do: said(Enum.find(rows, &(&1.caller == caller)))
      {:unknown, _} -> for _ <- callers, do: %{id: nil, said: :not_known}
    end
  end

  # No row: no run of it is followed elsewhere, so its command ran below it and was ended.
  defp said(nil), do: %{id: nil, said: :ended}
  defp said(%{id: id, said: :open}), do: %{id: id, said: :not_known}
  defp said(%{id: id, said: said}), do: %{id: id, said: said}

  # A server's socket is what a person ends it by.
  defp spared(c) do
    for guard <- c.spared do
      if guard.what in [:tmux, :dtach],
        do: Map.put(guard, :socket, socket(c, guard.pid)),
        else: guard
    end
  end

  defp socket(%{files: %{lsof: nil}}, _pid), do: nil

  defp socket(%{procs: %{holder: h}} = c, pid) do
    args = ["-w", "-a", "-U", "-p", "#{pid}", "-Fn"]

    with {:ok, %{output: out}} <- Shell.run(h.host, c.files.lsof, args, timeout: h.timeout),
         [_, path] <- Regex.run(~r/^n(\/.*?)(?: type=.*)?$/m, out) do
      path
    else
      _ -> nil
    end
  end

  @doc """
  What `found/1`'s text keeps of a stop, as `{stored, clients}`; nothing for nil.

      iex> alias CodingAgentFramework.Backgrounds.Stop
      iex> text = Stop.found(%{stored: [%{pid: 9, start: "t"}], clients: []})
      iex> {Stop.stored(text), Stop.stored(nil)}
      {{[%{pid: 9, start: "t"}], []}, {[], []}}
  """
  @spec stored(String.t() | nil) :: {[Tree.held()], [Tree.held()]}
  def stored(nil), do: {[], []}

  def stored(text) do
    %{"stored" => stored, "clients" => clients} = JSON.decode!(text)
    {decoded(stored), decoded(clients)}
  end

  defp decoded(list),
    do: for(%{"pid" => p, "start" => start} <- list, do: %{pid: p, start: start})

  @doc "The text a row keeps of a stop's stored processes and its `caf-run` clients."
  @spec found(map) :: String.t()
  def found(c), do: JSON.encode!(Map.take(c, [:stored, :clients]))

  defp now, do: System.monotonic_time(:millisecond)

  @doc false
  def pause(ms) do
    receive do
    after
      ms -> :ok
    end
  end
end
