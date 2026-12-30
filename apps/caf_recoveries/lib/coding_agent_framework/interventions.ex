defmodule CodingAgentFramework.Interventions do
  @moduledoc """
  The reader of a person's interventions (F-194; `docs/design.md`, "Metrics and healing"): each
  is one row in `Acts`, its actor the person (`person:`, `"person"` by default, or the name an
  app gives), its target the agent, read from a fact and never guessed, so the metrics count
  them from the ledger (`CodingAgentFramework.Metrics`). It acts on nothing.

  **Typed input** (act `typed`): a `UserPromptSubmit` that `Intake` posted for an interactive
  agent's session (a main session, or a delegate started `interactive: true`), whose prompt
  carries no mark of a row `Mailbox` handed that agent. Every text the framework puts into a
  session carries its row's mark, `[delivery <uuid>]` (`Mailbox.Transport`): typed by the
  `Inlet`, the prompt of a start, a waiter's text; the wake line carries `[wake <uuid>]` (F-430b). A prompt with nothing a person typed left once
  `Intake.Injected` removes Claude Code's own blocks is Claude Code's own turn (a background
  command's end, a waiter's text, a peer's message, a subagent's hand-back), and is never
  typed input (F-257, F-430c). A headless delegate has no box a person types
  in, so its prompts are never read here. A row whose session no agent row names yet decides
  nothing until `settle:` ms (a minute by default) after it was written, then is passed by.

  **An interrupt** (act `interrupt`): Claude Code's interrupt line in an interactive agent's
  transcript (`Transcripts.Fold`'s `interrupts`: `[Request interrupted by user]`, or `… for
  tool use]`) on a turn the framework did not interrupt: no row in `Acts` of act `interrupt` on
  that agent was claimed between the prompt that opened the turn and the line, each `slack:` ms
  wide (5 s by default) for the two clocks. The framework's own interrupt (a parent's fix) is
  its row there already.

  **A viewer attached** is read by `TmuxSampler` (F-199), from the server's clients at each
  sample, and written under the same actor.

  One fact is one row: each is recorded under its state (`Acts.record/7`'s `state:`),
  `typed:<host>:<intake id>` or `interrupt:<agent>:<line uuid>`, so a read after a restart writes
  none twice. Each row's `detail` says what it was read from.

  Its place in `Intake`'s prompts, the row it has decided up to, is stored through
  `Intake.place/5` under the reader name `interventions` once each fact before it is recorded,
  so `Intake`'s prune never removes a prompt it has not read, and a restart starts from it,
  not from the first row (F-341, `model/tla/Prune.tla`). A place `Intake` did not take is given
  again at the next read. It is also given each `place_every:`, moved or not (F-351), so a
  place goes stale only when this reader has been gone for `Intake`'s `place_stale:`.

  **What a check reads** (F-870). An ended agent's transcript is read as any other's, since its
  last lines can be an interrupt. But a transcript is read only when it moved: `Transcripts`
  tells how far it has read each session (`Transcripts.all_reached/1`), and a session at the
  place where a check looked at it holds nothing new. That place is kept, in memory, only by a
  check that recorded every fact, so a check whose write failed looks at the same transcripts
  again, and so does the first check after a start. It is kept per agent, account and session, so
  a move, or a second agent with the session, is looked at anew.

  **What a check could not read** (F-1071). A transcript that was not read is not one with no
  interrupts. The answer names its agent in `unread`, with the answer of the read that failed,
  and no place is kept for it, so the next check reads it again. The others are checked as usual.
  A cue's check that met one checks again after `again_after:`. One warning is logged for each
  agent and reason, not one at each check. A transcript not yet written is not unread. One that
  held lines and is gone is `{:refused, :no_file}`. No timer is set for it: only a new read by
  `Transcripts`, which cues, can change the answer.

  Who has which session is kept in memory too, and a check reads only the agent rows stamped
  since the last one (F-905, `Sessions.Agents.sessions_since/2`): the feed clock's version makes
  each kept row stale. The first check after a start reads every row.

  The embedding app's tree starts one per host, after `Acts`, `Transcripts` and `Mailbox`. It
  reads at start, at each cue of `intake` or `transcripts` (`reads/0`), and by `check/2`.

      iex> alias CodingAgentFramework.Interventions
      iex> Interventions.marks("Review it. [delivery u-1]")
      ["u-1"]
      iex> Interventions.framework?(%{at: 9_000, turn_at: 1_000}, [%{claimed_at: 8_500}], 5_000)
      true
      iex> Interventions.framework?(%{at: 9_000, turn_at: 1_000}, [%{claimed_at: 500}], 100)
      false
  """

  use GenServer

  require Logger

  alias CodingAgentFramework.Store.{Queued, Skip}
  alias CodingAgentFramework.{Acts, Intake, Sessions, Transcripts}
  alias CodingAgentFramework.Intake.Injected
  alias CodingAgentFramework.Intake.Table, as: IntakeTable
  alias CodingAgentFramework.Mailbox.Table, as: MailboxTable
  alias CodingAgentFramework.Mailbox.Transport.Typed

  @acts ~w(typed interrupt)
  # Its name among the readers whose places `Intake` keeps.
  @reader "interventions"
  @settle 60_000
  @slack 5_000
  @timeout 30_000
  # The place is given again this often (F-351): well under half `Intake`'s default
  # `place_stale:` (14 days), so a place goes stale only once this reader has been gone at
  # least the bound less a day.
  @place_every 24 * 60 * 60 * 1000

  @doc """
  Starts the reader. Options: `agents:` (a `Sessions.Agents` reader), `transcripts:`,
  `intake:` (the host's `Intake`, which stores its place), `intake_db:` (the file of
  `Intake`'s table), `mailbox_db:` (the file of `Mailbox`'s), `acts:`,
  `host:`, and optionally `person:` (the actor of its rows, default `"person"`), `settle:` and
  `slack:` (ms), `clock:` (wall-clock ms), `place_every:` (ms between gives of its place
  when it has not moved: at most half `Intake`'s `place_stale:`, a day by default) and
  `again_after:` (ms after a check that did not record, or a start's read that did not answer,
  until it is tried again, default 5 000).
  """
  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc """
  Reads now. Answers `{:ok, %{recorded: states, unread: unread}}`: the states it wrote rows for,
  and each interactive agent whose interrupts it could not check, as `%{agent: name, reason:
  answer}`. It answers `Acts`' answer instead when a write did not go. Before the start has read
  its own rows from `Acts` it answers `{:unknown, :store_busy}`: it cannot tell yet which facts
  are recorded (F-940).

      Interventions.check(reader)
      #=> {:ok, %{recorded: [], unread: [%{agent: "app-unit", reason: {:refused, :no_file}}]}}
  """
  @spec check(GenServer.server(), keyword) ::
          {:ok, %{recorded: [String.t()], unread: [%{agent: String.t(), reason: term}]}}
          | {:refused, term}
          | {:unknown, term}
  def check(reader, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @timeout)
    GenServer.call(reader, :check, timeout)
  catch
    :exit, {:noproc, _} -> {:refused, :no_reader}
    :exit, {:timeout, _} -> {:unknown, {:timeout, Keyword.get(opts, :timeout, @timeout)}}
    :exit, {reason, _} -> {:unknown, {:exit, reason}}
  end

  @doc "Asks for a read without waiting for it. Answers `:ok` at once."
  @spec cue(pid, map) :: :ok
  def cue(reader, _cue \\ %{}) do
    send(reader, :check)
    :ok
  end

  @doc "What it reads, for `Cues`: `Intake`'s rows and the transcripts."
  @spec reads() :: %{topics: [String.t()], cue: (pid, map -> :ok)}
  def reads, do: %{topics: ~w(intake transcripts), cue: &cue/2}

  @doc "The uuids of the rows whose marks `text` carries, as `Mailbox.Transport` writes them."
  @spec marks(term) :: [String.t()]
  def marks(text) when is_binary(text),
    do: for([_, uuid] <- Regex.scan(~r/\[delivery ([^\]\s]+)\]/, text), do: uuid)

  def marks(_), do: []

  @doc """
  Whether the framework interrupted the turn an interrupt line `line` ended: one of `acts` (its
  rows of act `interrupt` on that agent) was claimed between the turn's prompt and the line,
  each `slack` ms wide. Pure.
  """
  @spec framework?(map, [map], non_neg_integer) :: boolean
  def framework?(%{at: at} = line, acts, slack) when is_integer(at) do
    from = (line[:turn_at] || 0) - slack
    Enum.any?(acts, &(is_integer(&1.claimed_at) and &1.claimed_at in from..(at + slack)//1))
  end

  def framework?(_line, _acts, _slack), do: false

  @impl true
  def init(opts) do
    acts = Keyword.fetch!(opts, :acts)

    with {:ok, idb} <- IntakeTable.open(Keyword.fetch!(opts, :intake_db)),
         {:ok, mdb} <- MailboxTable.open(Keyword.fetch!(opts, :mailbox_db)) do
      host = Keyword.fetch!(opts, :host)
      past = IntakeTable.place(idb, host, @reader) || 0

      s = %{
        agents: Keyword.fetch!(opts, :agents),
        transcripts: Keyword.fetch!(opts, :transcripts),
        intake: idb,
        owner: Keyword.fetch!(opts, :intake),
        mailbox: mdb,
        acts: acts,
        host: host,
        person: Keyword.get(opts, :person, "person"),
        settle: Keyword.get(opts, :settle, @settle),
        slack: Keyword.get(opts, :slack, @slack),
        clock: Keyword.get(opts, :clock, fn -> System.os_time(:millisecond) end),
        # The states already recorded (nil until the start has read them), and the `Intake` row
        # read up to: a restart reads from the stored place, and the states keep each fact to
        # one row.
        seen: nil,
        past: past,
        # F-905: who has which session, as `who/1` last read it.
        who: %{version: -1, rows: %{}, interactive: %{}, by_session: %{}},
        # F-870: by `{agent, account, session}`, how far `Transcripts` had read when the last
        # check that recorded looked at that transcript.
        looked: %{},
        # F-1071: by agent, why the last check could not read it; only a change is logged.
        unread: %{},
        # The place `Intake` last stored, or nil before it took one.
        stored: nil,
        place_every: Keyword.get(opts, :place_every, @place_every),
        # F-860: the timer that brings a check that did not record (`Queued.again/4`), or before
        # that the start's own read (F-940).
        again: nil,
        again_after: Keyword.get(opts, :again_after, 5_000)
      }

      {:ok, s, {:continue, :read}}
    else
      {_, reason} -> {:stop, reason}
    end
  end

  # The calls to `Acts` and `Intake` come after the start (F-739, "A start waits on nothing"),
  # before any message is read. A refusal stops this process, which its supervisor restarts. An
  # unknown, as by a busy `Acts`, leaves the read owed (F-940).
  @impl true
  def handle_continue(:read, s), do: read_seen(s)

  defp read_seen(s) do
    case Acts.rows(s.acts, act: @acts) do
      {:ok, rows} ->
        # The place is given at once, so a prune before the first read keeps every prompt past
        # it.
        s = store(%{s | seen: MapSet.new(rows, & &1.state), again: nil})
        send(self(), :check)
        Process.send_after(self(), :place, s.place_every)
        {:noreply, s}

      {:refused, reason} ->
        {:stop, reason, s}

      {:unknown, why} = unknown ->
        if s.again == nil do
          Logger.warning(
            "Interventions: its start's read is not done: #{inspect(why)}; it tries again each " <>
              "#{s.again_after} ms, and a check answers {:unknown, :store_busy} until then"
          )
        end

        {:noreply, %{s | again: Queued.again(unknown, s.again, :read, s.again_after)}}
    end
  end

  @impl true
  def handle_call(_request, _from, %{seen: nil} = s), do: {:reply, {:unknown, :store_busy}, s}

  def handle_call(request, from, state),
    do: Skip.call(state, fn -> handle_request(request, from, state) end)

  defp handle_request(:check, _from, s) do
    {reply, _unread, s} = check_now(s)
    {:reply, reply, s}
  end

  # The start's read ends with a check, so a cue before it brings nothing.
  @impl true
  def handle_info(:read, s), do: read_seen(s)
  def handle_info(:check, %{seen: nil} = s), do: {:noreply, s}

  def handle_info(:check, s) do
    Queued.take(:check)
    s = Skip.tick(__MODULE__, s, &checked/1)
    {:noreply, if(Skip.count(s).streak > 0, do: again(s, :busy), else: s)}
  end

  # F-351: the place is given again each `place_every:`, moved or not, so its row's time says
  # when this reader was last running and goes stale only once it has been gone that long
  # (`model/tla/Prune.tla`'s Refresh). It gives the place whose facts are recorded; one
  # `Intake` does not take stays unstored and goes at the next read or tick.
  def handle_info(:place, s) do
    Process.send_after(self(), :place, s.place_every)
    {:noreply, Skip.tick(__MODULE__, %{s | stored: nil}, &store/1)}
  end

  # F-261: on a busy host cues come faster than a read ends; one read answers every cue queued
  # before it, since it reads afresh (`Queued.take/1`). F-860: so a check whose write did not go
  # brings one more after `again_after:`; only a later cue brought it before. It keeps the place,
  # so that check reads again from there. F-870: a transcript that was not read brings one too.
  defp checked(s) do
    {reply, unread, s} = check_now(s)
    # A gone transcript stays gone however often it is asked for.
    retry = Enum.any?(unread, &(&1.reason != {:refused, :no_file}))
    again(s, if(retry, do: :unread, else: reply))
  end

  defp again(s, outcome), do: %{s | again: Queued.again(outcome, s.again, :check, s.again_after)}

  # Answers the reply, the agents it could not read, and the state.
  defp check_now(s) do
    %{who: %{interactive: interactive, by_session: by_session}} = s = who(s)
    {typed, past} = typed(s, interactive, by_session)
    {interrupts, looked, unread} = moved(s, Map.values(interactive))
    s = log_unread(s, unread)
    facts = typed ++ interrupts

    # A write that did not go keeps the place, so its prompt is read again, and what was looked
    # at, so its transcripts are.
    Enum.reduce_while(facts, {:ok, s, []}, fn fact, {:ok, s, done} ->
      case record(s, fact) do
        {:ok, s, :new} -> {:cont, {:ok, s, done ++ [fact.state]}}
        {:ok, s, :seen} -> {:cont, {:ok, s, done}}
        other -> {:halt, {other, s}}
      end
    end)
    |> case do
      {:ok, s, done} ->
        {{:ok, %{recorded: done, unread: unread}}, unread,
         store(%{s | past: past, looked: looked})}

      {other, s} ->
        {other, unread, s}
    end
  end

  defp log_unread(s, unread) do
    for %{agent: name, reason: reason} <- unread, s.unread[name] != reason do
      Logger.warning(
        "Interventions: the transcript of #{name} was not read: #{inspect(reason)}; its " <>
          "interrupts are not known until a check reads it"
      )
    end

    %{s | unread: Map.new(unread, &{&1.agent, &1.reason})}
  end

  # Reads the agent rows that changed since the last read, and keeps the others (F-905). A row is
  # stamped with a higher version by each write that changes what is kept of it, and none is ever
  # deleted, so what is kept is what the table holds (`Agents.sessions_since/2`).
  defp who(%{who: who} = s) do
    case Sessions.Agents.sessions_since(s.agents, who.version) do
      [] ->
        s

      changed ->
        rows = Map.merge(who.rows, Map.new(changed, &{&1.id, &1}))
        held = rows |> Map.values() |> Enum.filter(& &1.session_id) |> Enum.sort_by(& &1.id)

        who = %{
          version: changed |> Enum.map(& &1.version) |> Enum.max(),
          rows: rows,
          interactive:
            for(r <- held, not Sessions.Agents.headless?(r), into: %{}, do: {r.name, r}),
          # A move keeps the session's id on its new account, so the id alone names the agent. Of
          # two agents with one session, the newer row's.
          by_session: Map.new(held, &{&1.session_id, &1.name})
        }

        %{s | who: who}
    end
  end

  # The place goes to `Intake` only after every fact before it is recorded (above). One it did
  # not take stays unstored and is given at the next read: until then the prune keeps more.
  defp store(%{past: past, stored: past} = s), do: s

  defp store(s) do
    case Intake.place(s.owner, @reader, "UserPromptSubmit", s.past) do
      {:ok, stored} -> %{s | stored: stored}
      _ -> s
    end
  end

  defp record(s, %{state: state} = fact) do
    if MapSet.member?(s.seen, state) do
      {:ok, s, :seen}
    else
      fields = [detail: fact.detail]

      case Acts.record(s.acts, s.person, fact.agent, fact.act, :verified, fields, state: state) do
        {:ok, _} -> {:ok, %{s | seen: MapSet.put(s.seen, state)}, :new}
        {:refused, {:already_claimed, _}} -> {:ok, %{s | seen: MapSet.put(s.seen, state)}, :seen}
        other -> other
      end
    end
  end

  # The prompts `Intake` posted since the last read: each is the framework's when it carries a
  # mark of a row handed to its agent, else a person's. The place moves past every row decided.
  defp typed(s, interactive, by_session) do
    now = s.clock.()
    rows = IntakeTable.events(s.intake, s.host, "UserPromptSubmit", s.past)

    {facts, past, _open} =
      Enum.reduce(rows, {[], s.past, false}, fn row, {facts, past, open} ->
        name = by_session[row.session_id]

        cond do
          name == nil and now - row.written_at < s.settle ->
            {facts, past, true}

          name == nil or not Map.has_key?(interactive, name) ->
            {facts, if(open, do: past, else: row.id), open}

          true ->
            prompt = decode(row.data)["prompt"]

            framework =
              injected?(prompt) or Enum.any?(Typed.wakes(prompt), &woke?(s, &1, name)) or
                Enum.any?(marks(prompt), &handed?(s, &1, name))

            fact = if framework, do: [], else: [typed_fact(s, row, name, prompt)]
            {facts ++ fact, if(open, do: past, else: row.id), open}
        end
      end)

    {facts, past}
  end

  defp typed_fact(s, row, name, prompt) do
    chars = if is_binary(prompt), do: String.length(prompt), else: 0

    %{
      state: "typed:#{s.host}:#{row.id}",
      agent: name,
      act: :typed,
      detail: %{intake: row.id, session_id: row.session_id, at: row.written_at, chars: chars}
    }
  end

  # Claude Code's own turn, never a person's (F-257, F-430c): nothing typed is left once its
  # blocks are removed (a notification, a waiter's text, a peer's message, a hand-back).
  defp injected?(prompt), do: is_binary(prompt) and Injected.typed(prompt) == ""

  defp handed?(s, uuid, name),
    do: match?(%{to_agent: ^name}, MailboxTable.by_uuid(s.mailbox, uuid))

  # A wake mark is the framework's only when it names a row to that agent whose wake line was
  # typed (F-430b).
  defp woke?(s, uuid, name) do
    match?(
      %{to_agent: ^name, woke_at: at} when is_integer(at),
      MailboxTable.by_uuid(s.mailbox, uuid)
    )
  end

  # The interrupts of the transcripts that moved since a check that recorded looked at them, the
  # places to keep once these are recorded, and the agents whose read failed (F-870). The places are
  # read before the transcripts, so a line written between the two moves its session again. A
  # session with no place was never read: it has no row.
  defp moved(s, rows) do
    case Transcripts.all_reached(s.transcripts) do
      {:ok, reached} ->
        Enum.reduce(rows, {[], %{}, []}, fn row, {facts, looked, unread} ->
          key = {row.name, row.account, row.session_id}
          place = reached[{row.account, row.session_id}]

          with true <- place != nil and s.looked[key] != place,
               {:ok, new} <- interrupts(s, row) do
            {facts ++ new, Map.put(looked, key, place), unread}
          else
            false when place == nil -> {facts, looked, unread}
            false -> {facts, Map.put(looked, key, place), unread}
            failed -> {facts, looked, unread ++ [%{agent: row.name, reason: failed}]}
          end
        end)

      {:refused, _} = refused ->
        {[], s.looked, Enum.map(rows, &%{agent: &1.name, reason: refused})}
    end
  end

  # The interrupt lines of an interactive agent's transcript that no act of the framework's
  # explains, or the answer of the read that failed.
  defp interrupts(s, %{session_id: sid, account: account, name: name}) do
    with {:ok, row} <- Transcripts.session(s.transcripts, account, sid),
         {:ok, lines} <- interrupt_lines(row),
         new = Enum.reject(lines, &MapSet.member?(s.seen, interrupt_state(name, &1))),
         {:ok, own} <- own_interrupts(s, name, new) do
      facts =
        for line <- new, not framework?(line, own, s.slack) do
          %{
            state: interrupt_state(name, line),
            agent: name,
            act: :interrupt,
            detail: %{
              session_id: sid,
              uuid: line.uuid,
              at: line.at,
              turn_at: line.turn_at,
              tool_use: line.tool_use
            }
          }
        end

      {:ok, facts}
    end
  end

  # A file that held lines and is gone took any later line with it. With no rewrite counted it
  # was never there: the agent has not written it yet.
  defp interrupt_lines(%{problem: "no_file", rewrites: n}) when n > 0, do: {:refused, :no_file}
  defp interrupt_lines(%{interrupts: lines}), do: {:ok, lines}

  # The framework's own interrupts of agent `name`, read only for a new line.
  defp own_interrupts(_s, _name, []), do: {:ok, []}

  defp own_interrupts(s, name, _new) do
    with {:ok, own} <- Acts.rows(s.acts, act: "interrupt", target: name),
         do: {:ok, Enum.reject(own, &(&1.actor == s.person))}
  end

  defp interrupt_state(name, line), do: "interrupt:#{name}:#{line.uuid || line.at}"

  defp decode(text) when is_binary(text) do
    case JSON.decode(text) do
      {:ok, %{} = data} -> data
      _ -> %{}
    end
  end

  defp decode(_), do: %{}
end
