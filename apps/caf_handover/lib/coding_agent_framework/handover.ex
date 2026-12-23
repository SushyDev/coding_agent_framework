defmodule CodingAgentFramework.Handover do
  @moduledoc """
  The handover queue (F-788, `model/tla/Handover.tla`): it hands each main session the app's
  `handover` names over to the release, model and account the app declares, one at a time and
  each at a safe moment, by the `Mover`'s refresh, and verifies each. With no `handover` in the
  app's config there is no `Handover` process at all. Its rows are its own table's
  (`Handover.Table`), so they survive a restart.

  `rows/1` answers `{:ok, rows}`, in the queue's order (`Handover.Config.order/1`), or an
  unknown. A row is `%{agent, state, reason, since, attempt, target, facts, act, passed}`:

  - `target` and `facts` are `%{release, model, account}`. A target's `account` is `nil` when
    the app names none: the agent's own account is right.
  - `since` (ms) is when the row took its state and reason; `attempt` counts its hand-overs, and
    `act` is the `Acts` id of the last one's refresh, or `nil`.
  - `passed` is `nil` or `%{by, at}`: a person passed it, so it no longer stands before any
    other agent.

  The states and their reasons:

  - `:current`, `nil`: its facts read the target.
  - `:waiting`: `{:behind, agent}` (an agent before it is not settled, or another agent's act
    is under way), `{:held, agent}` (a failure holds the queue), `:not_running`, `{:not_read,
    :release | :model | :account}` (`Handover.Facts.read/3`), or why its last stop was refused,
    each by its own name: `:turn`, `{:background, id, summary}`, `:sending`, `:draft`,
    `:dialog`, and `:not_begun` for an act the `Mover` swept as not begun.
  - `:handing_over`: `:stopping`, `{:verifying, since}`, `{:stopping_new, reason}` (a wrong new
    process, stopped on its safe read), `:returning`.
  - `:done`, `nil`: it reported the target in force now.
  - `:failed`: `%{outcome: :back | :down | :kept, new: reason, old: reason | nil}`. `:kept`: the
    process was never touched, `new` is `{:refused, why}` and `old` is `nil`. Every outcome
    holds the queue.

  Each row change sends the cue `handover` (`writes/0`), naming the agents. The queue judges its
  rows again at each cue of `Registry`, `Sessions` and `Acts` (`reads/0`). A `done` or `failed`
  row is not judged again under the same target: its `facts` show what runs now.

  Each agent's target is its own (a new release is a new target for every agent). At a restart,
  an agent whose target stays keeps its row, its hold and its pass. One with a new target is
  judged again, and only its own hold and pass end; if its act is under way, the act finishes
  on its own target first. An agent the declaration no longer names loses its row, unless its
  act is under way: then it keeps the row, after the others in `rows/1`, still stands before
  every other agent's turn, and loses it when the act ends. It is never judged or begun again
  (`Handover.tla`'s Restart).

  Every write is one transaction, guarded (`Store.Skip`): a pass that meets a busy store is
  skipped with nothing changed, and passes again after `@again` ms.

      {:ok, config} = Handover.Config.new(%{release: "2.1.322", agents: %{"app-main" => %{model: "m"}}})
      {:ok, handover} = Handover.start_link(config: config, db: "/srv/caf/caf.db", host: "ws",
        read: fn "app-main" -> {:ok, registry_row_with_account} end)
      Handover.rows(handover)
      #=> {:ok, [%{agent: "app-main", state: :current, reason: nil, ...}]}

  Options: `config:` (a `Handover.Config`), `db:` (the table's file), `host:`, `read:` (a
  function of an agent's name answering `{:ok, reading}` with `Handover.Facts.read/3`'s reading,
  `nil` when it does not run, or `{:unknown, why}`), `notify:` (cues), `clock:` (ms), `name:`.
  """

  use GenServer

  alias CodingAgentFramework.Handover.{Config, Facts, Table}
  alias CodingAgentFramework.Store.Skip

  # A pass skipped by a busy store, or with a read that answered unknown, runs again after this.
  @again 5_000
  @read 5_000
  # A row not judged yet (a new agent, or one a new target judges again) whose facts could not
  # be read: no fact read, so the first one `Handover.Facts.read/3` asks for.
  @unjudged {:not_read, :release}

  @type row :: %{
          agent: String.t(),
          state: :current | :waiting | :handing_over | :done | :failed,
          reason: term,
          since: integer,
          attempt: non_neg_integer,
          target: map,
          facts: map | nil,
          act: integer | nil,
          passed: nil | %{by: String.t(), at: integer}
        }

  @doc "Starts the queue; see the module doc for its options."
  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))

  @doc """
  Every row, in the queue's order. `{:unknown, :not_read}` until its first pass has read its
  table. Option: `:timeout` (ms, default 5 000).
  """
  @spec rows(GenServer.server(), keyword) :: {:ok, [row]} | {:unknown, term} | {:refused, term}
  def rows(handover, opts \\ []), do: call(handover, :rows, Keyword.get(opts, :timeout, @read))

  @doc "What it reads: every agent's facts and rows, and the acts."
  @spec reads() :: %{topics: [String.t()], cue: (pid, map -> :ok)}
  def reads, do: %{topics: ~w(registry sessions acts), cue: &cue/2}

  @doc "The topic of the cue it sends on each row change."
  @spec writes() :: [String.t()]
  def writes, do: ~w(handover)

  @doc """
  A cue of a topic it reads: it asks for a pass and answers at once. Every cue that comes
  before that pass runs shares it, so a burst of cues costs one pass.
  """
  @spec cue(GenServer.server(), map) :: :ok
  def cue(handover, _cue), do: GenServer.cast(handover, :pass)

  defp call(handover, message, wait) do
    GenServer.call(handover, message, wait)
  catch
    :exit, {:noproc, _} -> {:refused, :no_handover}
    :exit, {:timeout, _} -> {:unknown, {:timeout, wait}}
    :exit, {reason, _} -> {:unknown, {:exit, reason}}
  end

  @impl true
  def init(opts) do
    case Table.open(Keyword.fetch!(opts, :db)) do
      {:ok, db} ->
        s = %{
          config: %Config{} = Keyword.fetch!(opts, :config),
          db: db,
          host: Keyword.fetch!(opts, :host),
          read: Keyword.fetch!(opts, :read),
          notify: Keyword.get(opts, :notify, fn _ -> :ok end),
          clock: Keyword.get(opts, :clock, fn -> System.os_time(:millisecond) end),
          rows: nil,
          unread: false,
          queued: false,
          timer: nil,
          busy: %{skipped: 0, streak: 0}
        }

        {:ok, s, {:continue, :pass}}

      {:refused, why} ->
        {:stop, why}
    end
  end

  @impl true
  def handle_continue(:pass, s), do: {:noreply, pass(s)}

  # A cue only queues a pass, once: the cues behind it in the mailbox are handled before the
  # pass runs, and its reads come after them, so it answers them all.
  @impl true
  def handle_cast(:pass, %{queued: true} = s), do: {:noreply, s}

  def handle_cast(:pass, s) do
    send(self(), :queued)
    {:noreply, %{s | queued: true}}
  end

  @impl true
  def handle_info(:queued, s), do: {:noreply, pass(%{s | queued: false})}
  def handle_info(:pass, s), do: {:noreply, pass(%{s | timer: nil})}

  @impl true
  def handle_call(:rows, _from, %{rows: nil} = s), do: {:reply, {:unknown, :not_read}, s}

  def handle_call(:rows, _from, s),
    do: {:reply, {:ok, Enum.map(listed(s.config, s.rows), &s.rows[&1])}, s}

  # The queue's order, then the dropped agents whose acts are under way, by name.
  defp listed(config, rows) do
    order = Config.order(config)
    order ++ Enum.sort(Map.keys(rows) -- order)
  end

  # One pass: the rows judged, the changed ones written in one transaction, then told. A busy
  # store skips it whole (the state before it stays), and a read that answered unknown leaves
  # that agent's row as it was; either passes again later.
  defp pass(s) do
    s = Skip.tick(__MODULE__, s, &judge/1)
    again? = s.busy.streak > 0 or s.unread

    if again? and s.timer == nil,
      do: %{s | timer: Process.send_after(self(), :pass, @again)},
      else: s
  end

  defp judge(s) do
    order = Config.order(s.config)
    targets = Map.new(order, &{&1, target(s.config, &1)})
    # What the table holds, which each change is found against, and the rows this pass judges
    # from: after a restart under a new target, those differ.
    written = s.rows || Map.new(Table.rows(s.db, s.host), &{&1.agent, &1})
    stored = if s.rows, do: written, else: restarted(written, targets)
    now = s.clock.()

    {own, unread} =
      Enum.map_reduce(order, false, fn a, unread ->
        case own(s, a, stored[a], targets[a]) do
          :unknown -> {{a, stored[a] || fresh(a, targets[a], now)}, true}
          judged -> {{a, judged}, unread}
        end
      end)

    # A dropped agent whose act is under way keeps its row, never judged, until its act ends.
    dropped =
      for {a, r} <- stored, not Map.has_key?(targets, a), under_way?(r), into: %{}, do: {a, r}

    own = Map.merge(dropped, Map.new(own))
    rows = Map.new(own, fn {a, _} -> {a, placed(s.config, own, a) |> stamped(stored[a], now)} end)
    changed = Enum.filter(listed(s.config, rows), &(rows[&1] != written[&1]))
    gone = Map.keys(written) -- Map.keys(rows)

    if changed != [] or gone != [] do
      Table.save(s.db, s.host, Enum.map(changed, &rows[&1]), gone)
      s.notify.(%{topic: "handover", ids: changed ++ gone})
    end

    Map.merge(s, %{rows: rows, unread: unread})
  end

  # Its first pass reads the rows a restart left. A row whose own target stays is kept, and so
  # is one whose act is under way: that act keeps its own target, so its row says nothing of the
  # target now. Any other row with a new target is judged again, its hold and pass ended
  # (`Handover.tla`'s Restart and Rejudged).
  defp restarted(rows, targets) do
    Map.new(rows, fn {a, r} ->
      new? = Map.has_key?(targets, a) and not under_way?(r) and r.target != targets[a]

      {a,
       if(new?,
         do: %{r | state: :waiting, reason: @unjudged, passed: nil, target: targets[a]},
         else: r
       )}
    end)
  end

  defp under_way?(row), do: row.state == :handing_over and is_integer(row.act)

  # What its own facts give an agent that is not handing over, done or failed; any other row
  # stays, its facts read again to show what runs now.
  defp own(s, agent, row, target) do
    case s.read.(agent) do
      {:ok, reading} ->
        facts = Facts.read(reading, want(s.config, agent))
        row = row || fresh(agent, target, nil)

        if row.state in [:handing_over, :done, :failed],
          do: %{row | facts: read_facts(facts)},
          else: judged(%{row | target: target}, facts)

      {:unknown, _why} ->
        :unknown
    end
  end

  defp judged(row, {:current, facts}), do: %{row | state: :current, reason: nil, facts: facts}
  defp judged(row, {:old, facts}), do: %{row | state: :waiting, reason: :free, facts: facts}
  defp judged(row, :not_running), do: %{row | state: :waiting, reason: :not_running, facts: nil}

  defp judged(row, {:not_read, what}),
    do: %{row | state: :waiting, reason: {:not_read, what}, facts: nil}

  defp read_facts({kind, facts}) when kind in [:current, :old], do: facts
  defp read_facts(_not_read), do: nil

  # Where an agent free by its own facts stands among the others: behind a failure that holds
  # the queue, behind an agent before it that is not settled, or behind the one whose act is
  # under way. One at a time: of the agents free here, the first in the order is the one whose
  # turn it is, and each other waits behind it.
  defp placed(config, rows, agent) do
    case rows[agent] do
      %{state: :waiting, reason: :free} = row ->
        order = Config.order(config)
        settled = for {a, r} <- rows, settled?(r), into: MapSet.new(), do: a
        held = Enum.find(order, &held?(rows[&1]))

        ahead =
          Enum.find(listed(config, rows), &(rows[&1].state == :handing_over)) ||
            first_free(order, rows, settled, config)

        reason =
          case {held, Config.behind(config, agent, settled), ahead} do
            {held, _, _} when held != nil -> {:held, held}
            {nil, {:behind, b}, _} -> {:behind, b}
            {nil, :free, a} when a != agent -> {:behind, a}
            # Its turn: the hand-over that begins here comes with the queue's acts (Begin).
            {nil, :free, ^agent} -> :free
          end

        %{row | reason: reason}

      row ->
        row
    end
  end

  defp first_free(order, rows, settled, config) do
    Enum.find(order, fn a ->
      match?(%{state: :waiting, reason: :free}, rows[a]) and
        Config.behind(config, a, settled) == :free
    end)
  end

  defp settled?(row), do: row.state in [:current, :done] or row.passed != nil
  defp held?(row), do: row.state == :failed and row.passed == nil

  # `since` moves only when the state or the reason does.
  defp stamped(row, %{state: state, reason: reason, since: since}, _now)
       when row.state == state and row.reason == reason,
       do: %{row | since: since}

  defp stamped(row, _was, now), do: %{row | since: now}

  defp fresh(agent, target, now) do
    %{
      agent: agent,
      state: :waiting,
      reason: @unjudged,
      since: now,
      attempt: 0,
      target: target,
      facts: nil,
      act: nil,
      passed: nil
    }
  end

  defp want(config, agent) do
    want = config.agents[agent]
    Map.merge(%{release: config.release, model: want.model}, Map.take(want, [:account]))
  end

  defp target(config, agent) do
    want = config.agents[agent]
    %{release: config.release, model: want.model, account: Map.get(want, :account)}
  end
end
