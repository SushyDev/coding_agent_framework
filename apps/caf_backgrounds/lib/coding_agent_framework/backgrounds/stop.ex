defmodule CodingAgentFramework.Backgrounds.Stop do
  @moduledoc """
  One stop of a background command, to its answer (F-888, `model/tla/BackgroundStop.tla`).
  `Backgrounds` runs it in a process of its own, so its waits hold nothing else.

  Each round reads the host, stores what it found, and only then signals it: TERM to all first,
  then KILL for `rounds:` rounds. Each signal's shell checks the pid and the start time as it
  sends. Between rounds the host is read each `poll:` ms, and the first read that finds nothing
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
    with {:ok, read} <- Processes.read(c.procs, [], c.files),
         {:ok, guards} <- c.guards.() do
      tree = Tree.find(read, [c.command | c.stored], c.boot, guards)
      c = %{c | clients: met(c.clients, tree.clients), spared: met(c.spared, tree.spared)}

      cond do
        # Its process has become a protected one, such as a server: it is not ended.
        Enum.any?(tree.spared, &(&1.pid == c.command.pid)) ->
          {:refused, {:protected, spared(c)}}

        tree.found == [] ->
          ended(c)

        now() < until ->
          wait(c, until)

        true ->
          round(c, tree.targets)
      end
    end
  end

  defp met(old, new), do: Enum.uniq_by(old ++ new, & &1.pid)

  # Past the last round, what is left is stored too, for a stop asked again.
  defp round(c, targets) do
    held = Enum.map(targets, &elem(&1, 1))
    c = %{c | stored: Enum.uniq(c.stored ++ held)}

    with :ok <- c.store.(stop_found: found(c)) do
      if c.stop != "asked" and c.round >= c.rounds,
        do: {:unknown, {:left, held}},
        else: signal(c, targets)
    end
  end

  defp signal(c, targets) do
    {signal, stop, round} =
      if c.stop == "asked", do: {"TERM", "termed", 0}, else: {"KILL", "killed", c.round + 1}

    # Its answers decide nothing: the next read says what still runs.
    for {how, held} <- targets,
        do: Holder.Process.signal(c.procs, held, signal, group: how == :group)

    with :ok <- c.store.(stop: stop, stop_round: round),
         do: wait(%{c | stop: stop, round: round})
  end

  defp ended(%{stored: []}), do: {:ok, %{gone: true}}
  defp ended(c), do: {:ok, %{stopped: true, runs: runs(c), spared: spared(c)}}

  defp runs(%{clients: []}), do: []

  defp runs(c) do
    callers = for client <- c.clients, do: "#{client.pid} #{client.start}"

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
    {held(stored), held(clients)}
  end

  defp held(list), do: for(%{"pid" => p, "start" => start} <- list, do: %{pid: p, start: start})

  @doc "The text a row keeps of a stop's stored processes and its `caf-run` clients."
  @spec found(map) :: String.t()
  def found(c), do: JSON.encode!(Map.take(c, [:stored, :clients]))

  defp now, do: System.monotonic_time(:millisecond)

  defp pause(ms) do
    receive do
    after
      ms -> :ok
    end
  end
end
