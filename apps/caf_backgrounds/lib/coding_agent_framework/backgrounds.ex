defmodule CodingAgentFramework.Backgrounds do
  @moduledoc """
  The background commands of a host's sessions: who started each one, and what still runs
  (F-888, `model/tla/BackgroundOwner.tla`; `docs/design.md`, "A background command has an
  owner").

  Claude Code keeps the commands of a subagent that ends its turn normally: the subagent is
  **parked**, and wakes when one of them ends. In an interactive session nothing bounds that, so
  a forgotten command holds the session, and any move of it, for days. This part tells the
  session's agent in time. It ends no command.

  **The record.** One row per command (`Backgrounds.Table`), made only from the `PostToolUse`
  row its call left in `Intake`, which names the subagent and the task. A process never makes a
  row, so the framework's own waiter hook, which runs under the session too, is never listed.

  **What still runs.** A `Bash` command's process is found by its output file
  (`Backgrounds.Processes`), and from then on its pid and start time say whether it runs. A
  command with no known process (`unread` says why; a `Monitor` never has one) counts as
  running until a `Stop` or `SubagentStop` of its session no longer lists its task, or its
  session's process is gone.

  **A park.** A `SubagentStop` whose `agent_id` owns running commands parks them. Claude Code
  posts one for its internal forks too, which own none. The next tool call of that subagent
  ends the park. After `settle:` the agent is told of each command once, with `wake: false`, so
  it costs no turn; a command that ended by then is not told of. A command still parked after
  `parked_bound:` wakes the agent, once.

  It reads at start, at each cue of `intake`, when a notice is due, and each `interval:` while
  a command runs. Its places in `Intake`'s rows are stored, so a restart loses no row and tells
  nothing twice: a notice's key is the command's. A first start begins past the last row.

      iex> CodingAgentFramework.Backgrounds.reads().topics
      ["intake"]
      iex> CodingAgentFramework.Backgrounds.writes()
      ["backgrounds"]
  """

  use GenServer

  require Logger

  alias CodingAgentFramework.Backgrounds.{Processes, Table}
  alias CodingAgentFramework.{Holder, Intake}
  alias CodingAgentFramework.Intake.Table, as: IntakeTable
  alias CodingAgentFramework.Sessions.Agents
  alias CodingAgentFramework.Store.{Queued, Skip}

  # Its names among the readers whose places `Intake` keeps, one per event it reads.
  @readers %{
    "PostToolUse" => "backgrounds",
    "Stop" => "backgrounds_stop",
    "SubagentStop" => "backgrounds_subagent_stop"
  }
  @settle 10_000
  @parked_bound 10 * 60_000
  @interval 60_000
  @retry 30_000
  @keep 7 * 24 * 60 * 60_000
  @place_every 24 * 60 * 60_000
  @timeout 30_000
  # A stop's list was built before it was posted, so it says nothing of a command that another
  # agent of the session started then. Its own agent's calls all came before it.
  @list_margin 5_000

  @doc """
  Starts the part. Options: `intake:` (the host's `Intake`, which stores its places),
  `intake_db:`, `db:` (the file of its own table), `agents:` (`Sessions.Agents`), `host:`,
  `programs:` and `holder:` (the host's), and `tell:`, a function of an agent's name, a text and
  `key:` and `wake:` that answers as `Mailbox.notify/4`.

  Optionally, in ms: `settle:` (#{@settle}: from a park to its quiet notice), `parked_bound:`
  (#{@parked_bound}: from a park to the notice that wakes), `interval:` (#{@interval}: between
  reads of the host while a command runs), `retry:` (#{@retry}: before an owed notice is told
  again, or a check that a busy store skipped runs again), `keep:` (#{@keep}: how long an ended command's row is kept) and
  `place_every:` (a day: between gives of its places). `notify:` is a function of one cue,
  `clock:` gives wall-clock ms, and `name:` is the process's, a `:via` name of the instance.
  """
  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))

  @doc """
  The background commands not known to have ended, oldest first: `agent`'s, or every agent's.
  Answers `{:ok, rows}`, `{:refused, :no_backgrounds}` or `{:unknown, reason}`.

  No rows does not mean that none runs: a command started before this part first ran, or while
  it was down past `Intake`'s rows, has no row.

  Each row has `agent`, `task` (what `TaskStop` takes), `kind`, `command`, `owner` (the
  subagent's `agent_id`, or nil for the session) and `owner_type`, `pid` or why it is `unread`,
  `started_at` and `parked_at`. `only_waits` is false: the framework wrote none of these
  commands, so each is work. `looks_like` is `"wait"` when the text reads as a sleep or a
  waiting loop. It is for display only: nothing may be ended, or moved, because of it.

      Backgrounds.running(backgrounds, "app-main")
      #=> {:ok, [%{agent: "app-main", task: "b12", kind: "bash", command: "mix test",
      #     owner: "a3f", owner_type: "general-purpose", pid: 4242, unread: nil,
      #     started_at: 1_795_251_600_000, parked_at: nil, only_waits: false, looks_like: nil}]}
  """
  @spec running(GenServer.server(), String.t() | nil, keyword) ::
          {:ok, [map]} | {:refused, term} | {:unknown, term}
  def running(backgrounds, agent \\ nil, opts \\ []),
    do: call(backgrounds, {:running, agent}, opts)

  @doc """
  Reads `Intake`'s new rows and the host now, and tells what is due. Answers `{:ok, %{read: n}}`,
  the rows it moved past.
  """
  @spec check(GenServer.server(), keyword) :: {:ok, map} | {:refused, term} | {:unknown, term}
  def check(backgrounds, opts \\ []), do: call(backgrounds, :check, opts)

  defp call(backgrounds, request, opts) do
    timeout = Keyword.get(opts, :timeout, @timeout)
    GenServer.call(backgrounds, request, timeout)
  catch
    :exit, {:noproc, _} -> {:refused, :no_backgrounds}
    :exit, {:timeout, _} -> {:unknown, {:timeout, Keyword.get(opts, :timeout, @timeout)}}
    :exit, {reason, _} -> {:unknown, {:exit, reason}}
  end

  @doc "Asks for a read without waiting for it. Answers `:ok` at once."
  @spec cue(pid, map) :: :ok
  def cue(backgrounds, _cue \\ %{}) do
    send(backgrounds, :check)
    :ok
  end

  @doc "What it reads, for `Cues`: `Intake`'s rows."
  @spec reads() :: %{topics: [String.t()], cue: (pid, map -> :ok)}
  def reads, do: %{topics: ~w(intake), cue: &cue/2}

  @doc "The topics of the cues it writes: `backgrounds`, with the ids of the rows that changed."
  @spec writes() :: [String.t()]
  def writes, do: ~w(backgrounds)

  @doc """
  `"wait"` when a command's text reads as a sleep or a waiting loop, else nil. For display only.

      iex> alias CodingAgentFramework.Backgrounds
      iex> for text <- ["exec </dev/null; sleep 60", "until test -f x; do sleep 1; done",
      ...>   "tail --pid=7 -f /dev/null", "mix test", nil], do: Backgrounds.looks_like(text)
      ["wait", "wait", "wait", nil, nil]
  """
  @spec looks_like(String.t() | nil) :: String.t() | nil
  def looks_like(command) when is_binary(command) do
    text = command |> String.trim() |> String.replace(~r/\Aexec\s*<\s*\/dev\/null\s*;\s*/, "")

    if text =~ ~r/\Asleep\s+\S+\z/ or text =~ ~r/\Auntil\s.*\bdo\b/s or
         text =~ ~r/\Atail\s(.*\s)?--pid[=\s]/s,
       do: "wait"
  end

  def looks_like(_none), do: nil

  @impl true
  def init(opts) do
    with {:ok, intake} <- IntakeTable.open(Keyword.fetch!(opts, :intake_db)),
         {:ok, db} <- Table.open(Keyword.fetch!(opts, :db)),
         {:ok, procs} <-
           Holder.Process.new(Keyword.fetch!(opts, :programs), Keyword.fetch!(opts, :holder)) do
      host = Keyword.fetch!(opts, :host)
      places = for {_, reader} <- @readers, p = IntakeTable.place(intake, host, reader), do: p

      s = %{
        intake: intake,
        db: db,
        procs: procs,
        host: host,
        owner: Keyword.fetch!(opts, :intake),
        agents: Keyword.fetch!(opts, :agents),
        tell: Keyword.fetch!(opts, :tell),
        settle: Keyword.get(opts, :settle, @settle),
        parked_bound: Keyword.get(opts, :parked_bound, @parked_bound),
        interval: Keyword.get(opts, :interval, @interval),
        retry: Keyword.get(opts, :retry, @retry),
        keep: Keyword.get(opts, :keep, @keep),
        place_every: Keyword.get(opts, :place_every, @place_every),
        notify: Keyword.get(opts, :notify) || fn _cue -> :ok end,
        clock: Keyword.get(opts, :clock, fn -> System.os_time(:millisecond) end),
        past: if(places == [], do: IntakeTable.last_id(intake), else: Enum.min(places)),
        # The place `Intake` last stored, or nil before it took one.
        stored: nil,
        # Whether the host is to be read at this check, and the timer of the next look.
        look: true,
        timer: nil
      }

      {:ok, s, {:continue, :read}}
    else
      {_, reason} -> {:stop, reason}
    end
  end

  # The place is given at once, after the start (F-739), so a prune before the first read keeps
  # every row past it.
  @impl true
  def handle_continue(:read, s) do
    send(self(), :check)
    Process.send_after(self(), :place, s.place_every)
    {:noreply, store(s)}
  end

  @impl true
  def handle_call({:running, agent}, _from, s) do
    Skip.call(s, fn ->
      rows = for row <- Table.open_rows(s.db, s.host), agent in [nil, row.agent], do: shown(row)
      {:reply, {:ok, rows}, s}
    end)
  end

  def handle_call(:check, _from, s) do
    Skip.call(s, fn ->
      {read, s} = check_now(%{s | look: true})
      {:reply, {:ok, %{read: read}}, s}
    end)
  end

  @impl true
  def handle_info(:check, s) do
    Queued.take(:check)
    {:noreply, checked(s)}
  end

  def handle_info(:look, s), do: {:noreply, checked(%{s | look: true, timer: nil})}

  def handle_info(:place, s) do
    Process.send_after(self(), :place, s.place_every)
    {:noreply, Skip.tick(__MODULE__, %{s | stored: nil}, &store/1)}
  end

  # A check a busy store skipped gives the state from before, so its rows are read again.
  defp checked(s) do
    s = Skip.tick(__MODULE__, s, &elem(check_now(&1), 1))
    if Skip.count(s).streak > 0, do: next_look(%{s | look: true}, s.retry), else: s
  end

  defp check_now(s) do
    rows =
      @readers
      |> Map.keys()
      |> Enum.flat_map(&IntakeTable.events(s.intake, s.host, &1, s.past))
      |> Enum.sort_by(& &1.id)

    s = Enum.reduce(rows, s, &%{take(&2, &1, decode(&1.data)) | past: &1.id})
    s = if s.look, do: look(s), else: s
    {length(rows), store(s)}
  end

  # Spec actions Start and Learn: a tool call of a subagent says that it works again.
  defp take(s, %{event: "PostToolUse"} = event, data) do
    s = if data["agent_id"], do: park(s, event, data["agent_id"], nil), else: s

    case data["background"] do
      %{"task" => task} = started when is_binary(task) -> add(s, event, data, started)
      _none -> s
    end
  end

  # What a stop does not list has ended. What it lists may have ended too, so a known process
  # is judged by its pid alone (`look/1`).
  defp take(s, event, data) do
    s =
      case data["background_tasks"] do
        tasks when is_list(tasks) ->
          listed = for %{"id" => id} <- tasks, do: id
          # Whose turn ended: nil is the session's own agent, as in a row's `owner`.
          stopped = if event.event == "SubagentStop", do: data["agent_id"] || :unsaid

          for %{pid: nil} = row <- rows(s, event), row.task not in listed, reduce: s do
            s when row.owner == stopped -> write(s, row, ended(s))
            s when row.started_at + @list_margin < event.written_at -> write(s, row, ended(s))
            s -> s
          end

        _unsaid ->
          s
      end

    if event.event == "SubagentStop" and is_binary(data["agent_id"]),
      do: park(s, event, data["agent_id"], event.written_at),
      else: s
  end

  # Nil ends the park of the subagent's commands.
  defp park(s, event, owner, at) do
    for %{owner: ^owner} = row <- rows(s, event), row.parked_at != at, reduce: s do
      s -> %{write(s, row, parked_at: at) | look: true}
    end
  end

  defp add(s, event, data, started) do
    case List.last(Agents.in_sessions(s.agents, [event.session_id])) do
      # No agent of this instance runs that session, so no one here owns the command.
      nil ->
        s

      agent ->
        kind = if started["kind"] == "monitor", do: "monitor", else: "bash"

        id =
          Table.add(s.db, %{
            host: s.host,
            agent: agent.name,
            session: event.session_id,
            task: started["task"],
            owner: data["agent_id"],
            owner_type: started["agent_type"],
            tool_use_id: data["tool_use_id"],
            kind: kind,
            command: started["command"],
            output: started["output"],
            unread: if(kind == "monitor", do: "monitor", else: "not_read"),
            session_pid: agent.pid,
            session_start: agent.proc_start,
            started_at: event.written_at
          })

        if id, do: s.notify.(%{topic: "backgrounds", ids: [id]})
        %{s | look: true}
    end
  end

  defp rows(s, event),
    do: Enum.filter(Table.open_rows(s.db, s.host), &(&1.session == event.session_id))

  # Reads the host for the open commands, then tells what is due, and sets the next look.
  defp look(s) do
    Table.prune(s.db, s.host, s.clock.() - s.keep)

    case Table.open_rows(s.db, s.host) do
      [] ->
        next_look(%{s | look: false}, nil)

      open ->
        s = processes(s, open)
        s = Enum.reduce(Table.open_rows(s.db, s.host), s, &tell(&2, &1))
        due = s.db |> Table.open_rows(s.host) |> Enum.flat_map(&due(s, &1))
        next_look(%{s | look: false}, Enum.min([s.interval | due]))
    end
  end

  # A read that failed changes no row: a command is not ended because the host did not answer.
  defp processes(s, open) do
    outputs = for %{pid: nil, kind: "bash", output: "/" <> _ = file} <- open, uniq: true, do: file

    case Processes.read(s.procs, outputs) do
      {:ok, read} ->
        Enum.reduce(open, s, &judge(&2, &1, read))

      {:unknown, reason} ->
        Logger.warning("Backgrounds could not read #{s.host}'s processes: #{inspect(reason)}")
        s
    end
  end

  defp judge(s, %{pid: pid} = row, read) when is_integer(pid),
    do: if(Processes.runs?(read, pid, row.proc_start), do: s, else: write(s, row, ended(s)))

  defp judge(s, row, read) do
    case Map.get(read.leaders, row.output) do
      {:ok, held} -> write(s, row, pid: held.pid, proc_start: held.start, unread: nil)
      why -> session_gone(s, row, read, why)
    end
  end

  # With no process of its own to read, a command counts as ended with its session's process.
  defp session_gone(s, row, read, why) do
    known = is_integer(row.session_pid) and is_binary(row.session_start)

    cond do
      known and not Processes.runs?(read, row.session_pid, row.session_start) ->
        write(s, row, ended(s))

      match?({:none, _}, why) and elem(why, 1) != row.unread ->
        write(s, row, unread: elem(why, 1))

      true ->
        s
    end
  end

  # Spec actions WakeFor and NotePark. A command first seen past the bound is told of once,
  # with the waking notice.
  defp tell(s, %{parked_at: at} = row) when is_integer(at) do
    now = s.clock.()

    cond do
      is_nil(row.woke) and at + s.parked_bound <= now ->
        text =
          parked(row, now) <>
            " It still runs #{minutes(now - at)} after the subagent ended its turn."

        told(s, row, text, [key: key(row) <> ":late", wake: true], woke: now, noted: now)

      is_nil(row.noted) and at + s.settle <= now ->
        told(s, row, parked(row, now), [key: key(row), wake: false], noted: now)

      true ->
        s
    end
  end

  defp tell(s, _row), do: s

  defp told(s, row, text, opts, fields) do
    case s.tell.(row.agent, text, opts) do
      {:ok, _} ->
        write(s, row, fields)

      # Owed: told at a later look, under the same key.
      {:refused, :no_mailbox} ->
        s

      {:unknown, _} ->
        s

      {:refused, reason} ->
        Logger.warning(
          "Backgrounds could not tell #{row.agent} of #{row.task}: #{inspect(reason)}"
        )

        write(s, row, fields)
    end
  end

  defp key(row), do: "background:#{row.session}:#{row.task}"

  defp parked(row, now) do
    process = if row.pid, do: "pid #{row.pid}", else: "its process is not known: #{row.unread}"
    type = if row.owner_type, do: " (#{row.owner_type})", else: ""

    "Subagent #{row.owner}#{type} is parked, waiting on background command #{row.task} " <>
      "(#{process}, `#{line(row.command)}`), started #{minutes(now - row.started_at)} ago, " <>
      "as read at #{time(now)} UTC. The subagent wakes when the command ends. Until then the " <>
      "command holds a move of this session. `TaskStop #{row.task}` ends it."
  end

  defp line(nil), do: "no command text"
  defp line(command), do: command |> String.split() |> Enum.join(" ") |> String.slice(0, 120)

  defp minutes(ms) when ms < 60_000, do: "under 1 min"
  defp minutes(ms), do: "#{div(ms, 60_000)} min"

  defp time(ms),
    do: ms |> DateTime.from_unix!(:millisecond) |> Calendar.strftime("%Y-%m-%d %H:%M")

  # When the next notice of `row` is due, in ms. One due already was not taken: it is owed.
  defp due(s, %{parked_at: at} = row) when is_integer(at) do
    now = s.clock.()
    ats = [{row.noted, at + s.settle}, {row.woke, at + s.parked_bound}]
    for {nil, due} <- ats, do: if(due <= now, do: s.retry, else: due - now)
  end

  defp due(_s, _row), do: []

  defp next_look(s, ms) do
    if s.timer, do: Process.cancel_timer(s.timer)
    %{s | timer: if(ms, do: Process.send_after(self(), :look, ms))}
  end

  defp ended(s), do: [ended_at: s.clock.()]

  defp write(s, row, fields) do
    Table.update(s.db, row.id, fields)
    s.notify.(%{topic: "backgrounds", ids: [row.id]})
    s
  end

  defp shown(row) do
    row
    |> Map.take(~w(agent task kind command owner owner_type pid unread started_at parked_at)a)
    |> Map.merge(%{only_waits: false, looks_like: looks_like(row.command)})
  end

  defp decode(data) when is_binary(data) do
    case JSON.decode(data) do
      {:ok, %{} = map} -> map
      _ -> %{}
    end
  end

  defp decode(_data), do: %{}

  # A place goes to `Intake` only after every row before it is taken. One it did not take stays
  # unstored and is given at the next read.
  defp store(%{past: past, stored: past} = s), do: s

  defp store(s) do
    stored =
      Enum.all?(@readers, fn {event, reader} ->
        match?({:ok, _}, Intake.place(s.owner, reader, event, s.past))
      end)

    if stored, do: %{s | stored: s.past}, else: s
  end
end
