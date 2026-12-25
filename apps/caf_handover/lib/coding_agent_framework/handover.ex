defmodule CodingAgentFramework.Handover do
  @moduledoc """
  The handover queue (F-788, `model/tla/Handover.tla`): it hands each main session the app's
  `handover` names over to the release, model and account the app declares, one at a time and
  each at a safe moment, by the `Mover`'s refresh, and verifies each. With no `handover` in the
  app's config there is no `Handover` process at all. Its rows are its own table's
  (`Handover.Table`), so they survive a restart.

  `rows/1` answers `{:ok, rows}`, in the queue's order (`Handover.Config.order/1`), or an
  unknown. A row is `%{agent, state, reason, since, attempt, target, facts, act, passed,
  settings}`:

  - `target` and `facts` are `%{release, model, account}`. A target's `account` is `nil` when
    the app names none: the agent's own account is right.
  - `since` (ms) is when the row took its state and reason; `attempt` counts its hand-overs, and
    `act` is the `Acts` id of the last one's refresh, or `nil`.
  - `passed` is `nil` or `%{by, at}`: a person passed it, so it no longer stands before any
    other agent.
  - `settings` is `nil`, or what the restarts for declared settings keep (below).

  The states and their reasons:

  - `:current`, `nil`: its facts read the target. Or `{:still_old, keys}`: it does, and a restart
    did not change these settings.
  - `:waiting`: `{:behind, agent}` (an agent before it is not settled, or another agent's act
    is under way), `{:held, agent}` (a failure holds the queue), `:not_running`, `{:not_read,
    :release | :model | :account | :settings}` (`Handover.Facts.read/3`), why it is not safe now or why
    its last stop was refused, each by its own name: `:turn`, `{:background, pid, command}`,
    `:sending`, `:call`, `:draft`, `:dialog`, `{:stop, refused}`, `{:moving, phase}` (another
    move of it is under way), and `:not_begun` for an act the `Mover` swept as not begun.
  - `:handing_over`: `:asking` (written before its act is asked for), then `:stopping` once
    the act is known.
  - `:done`, `nil`: it reported the target in force now. Or `{:still_old, keys}`, as `:current`.
  - `:failed`: `%{outcome: :back | :down | :kept | :unknown, new: reason, old: reason | nil}`.
    `:kept`: the process was never touched, `new` is `{:refused, why}` and `old` is `nil`.
    `:unknown`: the act ended in a way the queue does not know, `new` is how. Every outcome
    holds the queue.

  Each row change sends the cue `handover` (`writes/0`), naming the agents. The queue judges its
  rows again at each cue of `Registry`, `Sessions`, `Acts` and `Settings` (`reads/0`). A `done` or
  `failed` row is not judged again under the same target: its `facts` show what runs now. Only a
  new declaration of settings judges a `done` one again.

  Each agent's target is its own (a new release is a new target for every agent). At a restart,
  an agent whose target stays keeps its row, its hold and its pass. One with a new target is
  judged again, and only its own hold and pass end; if its act is under way, the act finishes
  on its own target first. An agent the declaration no longer names loses its row, unless its
  act is under way: then it keeps the row, after the others in `rows/1`, still stands before
  every other agent's turn, and loses it when the act ends. It is never judged or begun again
  (`Handover.tla`'s Restart).

  **The hand-over** (`Handover.tla`'s Begin, Ask, Refused and Done). The agent whose turn it is
  begins when `safe:` says its reading is safe: its row is written `:handing_over` with a new
  attempt first, then its act is asked for under the attempt's key (`key/1`), in a task of its
  own, so `rows/1` answers meanwhile. A lost answer, a task that died or one past its bound
  (`@ask` ms) is an unknown answer: the act is read under the key, and asked for again under
  the same key only when no act has it. A restart does the same for a `:handing_over` row.
  The act's end decides the row (`outcome/1`). A stop refused, or a refresh refused before it
  began, keeps that moment's reading: the agent begins again, a new attempt, only once its
  reading differs or `recheck:` ms passed, so a refusal costs one act per recheck at most.
  `safe:` is a pre-check only: the `Mover`'s stop is the one judge of a safe moment. Its reason
  may be less than the stop's: a background command not safe names no pid or command
  (`{:background, nil, nil}`), and the stop's refusal does.

  **The settings** (F-895, `Handover.tla`'s Declare), only with `settings: true` in the app's
  `handover`. An agent whose program is right, and which was started before the newest declared
  settings, is handed over too: its refresh is a restart in place. The settings are no part of the
  target, so a declaration made during an act changes neither the act nor what its failure holds,
  and it releases no failure. The row's `settings` is `%{asked:, tried:}`. `asked` is written at
  the begin: the declaration's `rev`, the old `keys` with their `since`, and whether it is a
  `restart` in place. It becomes `tried` once the act is done, never before, since a refused stop
  started no process. A key asks again only when its `since` is not the one tried. An agent whose
  settings are not judged yet waits as `{:not_read, :settings}`, unless it is `done` under that
  same declaration. Each restart asked for is one line in the log, with the keys and no value.

  Every write is one transaction, guarded (`Store.Skip`): a pass that meets a busy store is
  skipped with nothing changed, and passes again after `@again` ms.

      {:ok, config} = Handover.Config.new(%{release: "2.1.322", agents: %{"app-main" => %{model: "m"}}})
      {:ok, handover} = Handover.start_link(config: config, db: "/srv/caf/caf.db", host: "ws",
        read: fn "app-main" -> {:ok, registry_row_with_account} end,
        safe: fn reading -> if reading.status == "idle", do: :safe, else: {:not_safe, :turn} end,
        refresh: &Mover.refresh(mover, "handover", &1, Map.take(&2, [:release, :model]), key: &3),
        act: fn key -> {:ok, act_under(key)} end)
      Handover.rows(handover)
      #=> {:ok, [%{agent: "app-main", state: :current, reason: nil, ...}]}

  Options: `config:` (a `Handover.Config`), `db:` (the table's file), `host:`, `read:` (a
  function of an agent's name answering `{:ok, reading}` with `Handover.Facts.read/3`'s reading,
  `nil` when it does not run, or `{:unknown, why}`), `safe:` (a function of a reading answering
  `:safe` or `{:not_safe, reason}`), `refresh:` (a function of the agent, its target and the
  key, answering as `Mover.refresh/5`; a target with `restart: true` asks for a restart in place),
  `settings:` (needed with the config's `settings: true`: a function of nothing answering as
  `CodingAgentFramework.Settings.State.read/1`), `act:` (a function of a key answering `{:ok, act}`, the
  act claimed under it as `outcome/1` takes it, `{:ok, nil}` when none is, or `{:unknown,
  why}`), `recheck:` (ms, 5 minutes by default), `ask:` (ms, the bound of one ask, a minute by
  default), `notify:` (cues), `clock:` (ms), `name:`.
  """

  use GenServer

  require Logger

  alias CodingAgentFramework.Handover.{Config, Facts, Table}
  alias CodingAgentFramework.Store.Skip

  # A pass skipped by a busy store, or with a read that answered unknown, runs again after this.
  @again 5_000
  @read 5_000
  # The bound of one ask of the `Mover`, past its own call bound.
  @ask 60_000
  @recheck 300_000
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
          passed: nil | %{by: String.t(), at: integer},
          settings: nil | %{asked: map | nil, tried: map | nil}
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

  @doc """
  A person retries failed `agent` (`Handover.tla`'s Retry): it is judged again by its facts,
  its hold and pass end, so it stands before the others again, and its next hand-over is a new
  attempt. One left down reads not running and waits until someone resumes it. Options, all
  required but `timeout:` (ms, default 5 000): `by:`, who retries, and `attempt:`, the attempt
  the person's page showed, so a press on an old page changes nothing. Answers `{:ok, row}`,
  the row this pass left (it may be handing over already), or `{:refused, :no_agent | {:state,
  state} | {:attempt, now} | {:bad, :opts}}` (the state is checked before the attempt), or
  `{:unknown, :store_busy | :not_read | reason}`. The row keeps no record of `by`.

      Handover.retry(handover, "app-main", by: "sam", attempt: 1)
      #=> {:ok, %{agent: "app-main", state: :handing_over, reason: :asking, attempt: 2, ...}}
  """
  @spec retry(GenServer.server(), String.t(), keyword) ::
          {:ok, row} | {:refused, term} | {:unknown, term}
  def retry(handover, agent, opts), do: person(handover, :retry, agent, opts)

  @doc """
  A person passes a failed or waiting `agent` (`Handover.tla`'s Pass): its hold ends and it no
  longer stands before any other agent. A failed one stays failed; a waiting one is still
  handed over when its turn is safe. The row's `passed` is `%{by, at}`. A pass of a passed
  agent at the same attempt changes nothing and answers the row. Options and answers as
  `retry/3`'s.

      Handover.pass(handover, "app-main", by: "sam", attempt: 1)
      #=> {:ok, %{agent: "app-main", state: :failed, passed: %{by: "sam", at: 1_700_000_000_000}, ...}}
  """
  @spec pass(GenServer.server(), String.t(), keyword) ::
          {:ok, row} | {:refused, term} | {:unknown, term}
  def pass(handover, agent, opts), do: person(handover, :pass, agent, opts)

  defp person(handover, kind, agent, opts) do
    {own, other} = Keyword.split(opts, [:by, :attempt, :timeout])
    {by, attempt, timeout} = {own[:by], own[:attempt], Keyword.get(own, :timeout, @read)}

    if other == [] and is_binary(agent) and is_binary(by) and by != "" and is_integer(attempt) and
         is_integer(timeout) and timeout > 0,
       do: call(handover, {:person, kind, by, agent, attempt}, timeout),
       else: {:refused, {:bad, :opts}}
  end

  @doc "What it reads: every agent's facts and rows, and the acts."
  @spec reads() :: %{topics: [String.t()], cue: (pid, map -> :ok)}
  def reads, do: %{topics: ~w(registry sessions acts settings), cue: &cue/2}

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
        %Config{} = config = Keyword.fetch!(opts, :config)

        s = %{
          config: config,
          db: db,
          host: Keyword.fetch!(opts, :host),
          read: Keyword.fetch!(opts, :read),
          safe: Keyword.fetch!(opts, :safe),
          refresh: Keyword.fetch!(opts, :refresh),
          act: Keyword.fetch!(opts, :act),
          settings: if(config.settings, do: Keyword.fetch!(opts, :settings)),
          # What `settings:` answered in this pass: nil when off, `:unread`, or the declaration's
          # `rev` and each agent's state.
          declared: nil,
          recheck: Keyword.get(opts, :recheck, @recheck),
          ask: Keyword.get(opts, :ask, @ask),
          # The one ask under way, `%{agent, key, pid, ref, timer}`; the answers heard since the
          # last pass, by agent; the refusals by agent, `%{stamp, at, reason}`, kept in memory
          # only, since a restart is a cue too; the agents to ask after this pass wrote.
          asking: nil,
          heard: %{},
          refused: %{},
          to_ask: [],
          recheck_timer: nil,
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
  def handle_info(:recheck, s), do: {:noreply, pass(%{s | recheck_timer: nil})}

  # The ask's answer, or its end with none: either is heard, and the next pass decides.
  def handle_info({:asked, pid, answer}, %{asking: %{pid: pid}} = s), do: heard(s, answer)

  def handle_info({:DOWN, ref, :process, _, why}, %{asking: %{ref: ref}} = s),
    do: heard(s, {:unknown, {:exit, why}})

  def handle_info({:ask_bound, ref}, %{asking: %{ref: ref, pid: pid}} = s) do
    Process.exit(pid, :kill)
    heard(s, {:unknown, {:timeout, s.ask}})
  end

  # The end of an ask already heard.
  def handle_info({:asked, _, _}, s), do: {:noreply, s}
  def handle_info({:ask_bound, _}, s), do: {:noreply, s}
  def handle_info({:DOWN, _, :process, _, _}, s), do: {:noreply, s}

  defp heard(%{asking: a} = s, answer) do
    Process.demonitor(a.ref, [:flush])
    Process.cancel_timer(a.timer)
    {:noreply, pass(%{s | asking: nil, heard: Map.put(s.heard, a.agent, answer)})}
  end

  @impl true
  def handle_call(:rows, _from, %{rows: nil} = s), do: {:reply, {:unknown, :not_read}, s}

  def handle_call({:person, _kind, _by, _agent, _attempt}, _from, %{rows: nil} = s),
    do: {:reply, {:unknown, :not_read}, s}

  def handle_call({:person, kind, by, agent, attempt}, _from, s) do
    case person(kind, by, s.rows[agent], attempt, s.clock.()) do
      {:ok, put} ->
        Skip.call(s, fn ->
          s = s |> judge(%{agent => put}) |> ask()
          {:reply, {:ok, s.rows[agent]}, s}
        end)

      refused ->
        {:reply, refused, s}
    end
  end

  def handle_call(:rows, _from, s),
    do: {:reply, {:ok, Enum.map(listed(s.config, s.rows), &s.rows[&1])}, s}

  # The row a person's retry or pass puts in place of the table's, for one pass to judge: its
  # state checked first, then the attempt the person's page showed.
  defp person(kind, by, row, attempt, now) do
    cond do
      row == nil -> {:refused, :no_agent}
      row.state not in states(kind) -> {:refused, {:state, row.state}}
      row.attempt != attempt -> {:refused, {:attempt, row.attempt}}
      kind == :retry -> {:ok, %{row | state: :waiting, reason: @unjudged, passed: nil}}
      row.passed != nil -> {:ok, row}
      true -> {:ok, %{row | passed: %{by: by, at: now}}}
    end
  end

  defp states(:retry), do: [:failed]
  defp states(:pass), do: [:failed, :waiting]

  # The queue's order, then the dropped agents whose acts are under way, by name.
  defp listed(config, rows) do
    order = Config.order(config)
    order ++ Enum.sort(Map.keys(rows) -- order)
  end

  # One pass: the rows judged, the changed ones written in one transaction, then told, and then
  # the act asked for. A busy store skips it whole (the state before it stays, its answers
  # heard among it), and a read that answered unknown leaves that agent's row as it was; either
  # passes again later.
  defp pass(s) do
    s = __MODULE__ |> Skip.tick(s, &judge/1) |> ask()
    again? = s.busy.streak > 0 or s.unread

    if again? and s.timer == nil,
      do: %{s | timer: Process.send_after(self(), :pass, @again)},
      else: s
  end

  defp judge(s, put \\ %{}) do
    order = Config.order(s.config)
    targets = Map.new(order, &{&1, target(s.config, &1)})
    # What the table holds, which each change is found against, and the rows this pass judges
    # from: after a restart under a new target, those differ.
    written = s.rows || Map.new(Table.rows(s.db, s.host), &{&1.agent, &1})
    stored = if s.rows, do: written, else: restarted(written, targets)
    # A person's retry or pass, judged in this pass as if the table held it.
    stored = Map.merge(stored, put)
    now = s.clock.()
    s = %{s | declared: declared(s.settings)}

    {own, {unread, readings}} =
      Enum.map_reduce(order, {false, %{}}, fn a, {unread, readings} ->
        case own(s, a, stored[a], targets[a]) do
          :unknown -> {{a, stored[a] || fresh(a, targets[a], now)}, {true, readings}}
          {judged, reading} -> {{a, judged}, {unread, Map.put(readings, a, reading)}}
        end
      end)

    # A dropped agent whose act is under way keeps its row, never judged, until its act ends.
    dropped =
      for {a, r} <- stored, not Map.has_key?(targets, a), under_way?(r), into: %{}, do: {a, r}

    # The acts first, so an act that ended frees the next turn in this same pass.
    s = %{s | to_ask: [], unread: unread}
    {own, s} = Enum.map_reduce(Map.merge(dropped, Map.new(own)), s, &acted(&2, &1, readings, now))
    own = Enum.flat_map(own, &ends(s, &1, stored[elem(&1, 0)], targets, readings))
    {own, s} = Enum.map_reduce(own, s, &gated(&2, &1, readings[elem(&1, 0)], now))
    own = Map.new(own)
    {rows, s} = Enum.map_reduce(own, s, &begun(&2, &1, own))
    rows = Map.new(rows, fn {a, r} -> {a, stamped(r, stored[a], now)} end)
    changed = Enum.filter(listed(s.config, rows), &(rows[&1] != written[&1]))
    gone = Map.keys(written) -- Map.keys(rows)

    if changed != [] or gone != [] do
      Table.save(s.db, s.host, Enum.map(changed, &rows[&1]), gone)
      s.notify.(%{topic: "handover", ids: changed ++ gone})
    end

    %{s | rows: rows, heard: %{}}
  end

  defp declared(nil), do: nil

  defp declared(read) do
    case read.() do
      {:ok, %{declared: %{rev: rev}, agents: agents}} -> %{rev: rev, agents: agents}
      {:ok, %{declared: nil}} -> %{rev: nil, agents: %{}}
      _refused -> :unread
    end
  end

  # A `:handing_over` row's act (Ask and its answer, then the act's end). An ask under way is
  # left alone. An answer that names the act takes it; one that refused before any act was
  # claimed ends the attempt; any other, or none (a restart), reads the act under the key, and
  # asks again under the same key only when no act has it.
  defp acted(s, {a, %{state: :handing_over} = row}, readings, now) do
    case s.heard[a] do
      _ when is_map(s.asking) and s.asking.agent == a ->
        {{a, row}, s}

      {:ok, %{act: act}} when is_integer(act) ->
        {{a, %{row | act: act, reason: :stopping}}, s}

      # `:late` began nothing, and a key still claimed names no id: read the act under the key.
      {:refused, why} when why != :late and not is_tuple(why) ->
        ended(s, row, refusal(why), readings[a], now)

      {:refused, why} when why != :late and elem(why, 0) != :claimed ->
        ended(s, row, refusal(why), readings[a], now)

      _unknown_or_none ->
        # After an answer with no act, the ask again waits a pass (`@again`), so a part that
        # answers unknown at once is not asked without pause; after a restart it is asked now.
        by_key(s, row, readings[a], now, s.heard[a] == nil)
    end
  end

  defp acted(s, row, _readings, _now), do: {row, s}

  defp by_key(s, %{agent: a} = row, reading, now, now?) do
    case s.act.(key(row)) do
      {:ok, nil} when is_integer(row.act) ->
        {{a, row}, s}

      {:ok, nil} ->
        if now?,
          do: {{a, row}, %{s | to_ask: s.to_ask ++ [{a, :again}]}},
          else: {{a, row}, %{s | unread: true}}

      {:ok, %{id: id} = act} ->
        ended(s, %{row | act: id, reason: :stopping}, outcome(act), reading, now)

      {:unknown, _why} ->
        {{a, row}, %{s | unread: true}}
    end
  end

  # What an attempt's end makes of its row. A refusal keeps the reading of that moment, so the
  # agent begins again only once it differs or the recheck passed (`gated/4`). The timer is set
  # here: no cue may follow the refusal, and only a pass after it reaches `gated/4`'s own.
  defp ended(s, %{agent: a} = row, :open, _reading, _now), do: {{a, row}, s}

  defp ended(s, %{agent: a} = row, :done, _reading, _now),
    do: {{a, %{row | state: :done, reason: nil, settings: tried(row.settings)}}, s}

  defp ended(s, %{agent: a} = row, {:failed, failure}, _reading, _now),
    do: {{a, %{row | state: :failed, reason: failure}}, s}

  defp ended(s, %{agent: a} = row, {:waiting, reason}, _reading, _now),
    do: {{a, %{row | state: :waiting, reason: reason}}, s}

  defp ended(s, %{agent: a} = row, {:refused, reason}, reading, now) do
    refused = %{stamp: stamp(reading), at: now, reason: reason}

    {{a, %{row | state: :waiting, reason: reason}},
     rechecked(%{s | refused: Map.put(s.refused, a, refused)}, s.recheck)}
  end

  # A hand-over done counts for the keys it was asked for. The older ones stay: a program's refresh
  # may be asked for before the settings are judged, and then names none.
  defp tried(%{asked: %{rev: rev, keys: keys}} = settings),
    do: %{asked: nil, tried: %{rev: rev, keys: Map.merge(tried_keys(settings), keys)}}

  defp tried(settings), do: settings

  defp tried_keys(%{tried: %{keys: keys}}), do: keys
  defp tried_keys(_none), do: %{}

  # Whether settings were declared since the declaration a done row was handed over for.
  defp newer?(%{rev: rev}, %{settings: %{tried: %{rev: rev}}}), do: false
  defp newer?(%{rev: _}, _row), do: true
  defp newer?(_off_or_unread, _row), do: false

  # The row an act's end leaves (`Handover.tla`'s Ends, Done and Failed): none for a dropped
  # agent; an agent whose act ran on an old target is judged again by its own, and holds
  # nothing; a failure on its own target holds the queue again, even if it was passed; one done
  # is judged again at once when settings were declared meanwhile, before another one begins.
  defp ends(s, {a, row}, was, targets, readings) do
    cond do
      was == nil or was.state != :handing_over or row.state == :handing_over -> [{a, row}]
      not Map.has_key?(targets, a) -> []
      row.target != targets[a] -> [{a, rejudged(s, %{row | target: targets[a]}, readings)}]
      row.state == :failed -> [{a, %{row | passed: nil}}]
      row.state == :done and newer?(s.declared, row) -> [{a, rejudged(s, row, readings)}]
      true -> [{a, row}]
    end
  end

  defp rejudged(s, %{agent: a} = row, readings) do
    case Map.fetch(readings, a) do
      {:ok, reading} -> judged(row, read_all(s, row, reading))
      :error -> %{row | state: :waiting, reason: @unjudged}
    end
  end

  # A refresh refused before any act was claimed: a move of it under way, or no process, waits
  # as a refused stop does. So does a restart its row no longer allows. Any other refusal keeps the
  # process as it is, and holds the queue.
  defp refusal({:moving, _} = why), do: {:refused, why}
  defp refusal({:not_running, _}), do: {:refused, :not_running}
  defp refusal(:no_session), do: {:refused, :not_running}
  # Its row names another program than the one read: it is read again, nothing touched.
  defp refusal({:not_a_restart, _} = why), do: {:refused, why}
  defp refusal(why), do: {:failed, %{outcome: :kept, new: {:refused, why}, old: nil}}

  # Its safe moment, for an agent its own facts free: a refusal whose reading has not changed
  # and whose recheck has not passed keeps its reason, and the one recheck timer is set for it;
  # else `safe:` decides. Only an agent safe now stays free, so one not safe takes no turn.
  defp gated(s, {a, %{state: :waiting, reason: :free} = row}, reading, now) do
    refused = s.refused[a]

    cond do
      refused && refused.stamp == stamp(reading) && now < refused.at + s.recheck ->
        {{a, %{row | reason: refused.reason}}, rechecked(s, refused.at + s.recheck - now)}

      true ->
        case s.safe.(reading) do
          :safe -> {{a, row}, s}
          {:not_safe, why} -> {{a, %{row | reason: why}}, s}
        end
    end
  end

  defp gated(s, row, _reading, _now), do: {row, s}

  defp rechecked(%{recheck_timer: nil} = s, wait),
    do: %{s | recheck_timer: Process.send_after(self(), :recheck, wait)}

  defp rechecked(s, _wait), do: s

  # Begin: the agent whose turn it is, a new attempt, its row written before its act is asked.
  defp begun(s, {a, _}, rows) do
    case placed(s.config, rows, a) do
      %{state: :waiting, reason: :free} = row ->
        row = %{row | state: :handing_over, reason: :asking, attempt: row.attempt + 1, act: nil}
        row = %{row | settings: asked(s.declared, row)}
        {{a, row}, %{s | to_ask: s.to_ask ++ [{a, :begun}], refused: Map.delete(s.refused, a)}}

      row ->
        {{a, row}, s}
    end
  end

  # What this hand-over is for. An agent free with its program right is so by its settings alone.
  defp asked(%{rev: rev}, %{facts: facts} = row) do
    restart? = Facts.program_right?(facts, row.target)
    asked = %{rev: rev, keys: facts[:settings] || %{}, restart: restart?}
    Map.put(row.settings || %{tried: nil}, :asked, asked)
  end

  defp asked(_off, row), do: row.settings && %{row.settings | asked: nil}

  # The ask, once its row is written: in a task, bounded, so the queue answers meanwhile.
  defp ask(%{asking: nil, to_ask: [{a, which} | _]} = s) do
    row = s.rows[a]
    if which == :begun, do: say(row)
    target = if restart?(row), do: Map.put(row.target, :restart, true), else: row.target
    {key, refresh, queue} = {key(row), s.refresh, self()}
    {pid, ref} = spawn_monitor(fn -> send(queue, {:asked, self(), refresh.(a, target, key)}) end)
    timer = Process.send_after(self(), {:ask_bound, ref}, s.ask)
    %{s | to_ask: [], asking: %{agent: a, key: key, pid: pid, ref: ref, timer: timer}}
  end

  defp ask(s), do: %{s | to_ask: []}

  defp restart?(row), do: match?(%{asked: %{restart: true}}, row.settings)

  # One line per restart, said once its row is written. An ask again under its key says nothing.
  defp say(row) do
    if restart?(row) do
      keys = row.settings.asked.keys |> Map.keys() |> Enum.sort() |> Enum.join(", ")
      Logger.info("handover: asks for a restart of #{row.agent}, whose settings are old: #{keys}")
    end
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

  # Under way from its begin: an act may be claimed before its answer is heard.
  defp under_way?(row), do: row.state == :handing_over

  # What its own facts give an agent that is not handing over, done or failed; any other row
  # stays, its facts read again to show what runs now. A done one is judged again once settings
  # were declared after its hand-over (`Handover.tla`'s Declare).
  defp own(%{declared: :unread}, _agent, _row, _target), do: :unknown

  defp own(s, agent, row, target) do
    case s.read.(agent) do
      {:ok, reading} ->
        row = row || fresh(agent, target, nil)
        facts = read_all(s, row, reading)

        row =
          cond do
            row.state in [:handing_over, :failed] ->
              %{row | facts: shown(s, facts, reading, agent)}

            row.state == :done and not newer?(s.declared, row) ->
              facts = shown(s, facts, reading, agent)
              %{row | facts: facts, reason: still_old(facts)}

            true ->
              judged(%{row | target: target}, facts)
          end

        {row, reading}

      {:unknown, _why} ->
        :unknown
    end
  end

  defp read_all(%{declared: %{agents: agents}} = s, %{agent: a} = row, reading) do
    settings = %{state: agents[a], tried: tried_keys(row.settings)}
    Facts.read(reading, want(s.config, a), settings)
  end

  defp read_all(s, row, reading), do: Facts.read(reading, want(s.config, row.agent))

  # Settings not judged yet hide no other fact of a row that is only shown.
  defp shown(s, {:not_read, :settings}, reading, agent),
    do: reading |> Facts.read(want(s.config, agent)) |> read_facts()

  defp shown(_s, facts, _reading, _agent), do: read_facts(facts)

  defp still_old(%{settings: old}) when old != %{}, do: {:still_old, Enum.sort(Map.keys(old))}
  defp still_old(_facts), do: nil

  defp judged(row, {:current, facts}),
    do: %{row | state: :current, reason: still_old(facts), facts: facts}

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
      passed: nil,
      settings: nil
    }
  end

  @doc """
  The key an attempt's act is claimed under (`Handover.tla`'s OneActPerAttempt): its agent,
  target and attempt, so an ask again under it finds the same act, and no two attempts share one.

      iex> target = %{release: "2.1.330", model: "m-2", account: nil}
      iex> CodingAgentFramework.Handover.key(%{agent: "a-main", target: target, attempt: 3})
      "handover:a-main:2.1.330:m-2:own:3"
  """
  @spec key(map) :: String.t()
  def key(%{agent: agent, target: target, attempt: attempt}),
    do:
      Enum.join(
        ["handover", agent, target.release, target.model, target.account || "own", attempt],
        ":"
      )

  @doc """
  What a refresh's act, as the ledger keeps it, makes of its agent's row: `:open` while it
  runs; `:done` once verified; `{:refused, reason}` for a stop refused, by its first blocker's
  name (the agent waits, and begins again only at a cue); `{:waiting, :not_begun}` for an act
  swept or cut before its begin; `{:failed, failure}` for a way back (`:back`), a row left down
  (`:down`), a target refused untouched (`:kept`), or any other end (`:unknown`). The act is
  `%{id, status, outcome, reason, answer}`, its reason and answer read from their JSON.

      iex> alias CodingAgentFramework.Handover
      iex> Handover.outcome(%{status: "acted", outcome: nil, reason: nil, answer: nil})
      :open
      iex> Handover.outcome(%{status: "settled", outcome: "verified", reason: nil, answer: nil})
      :done
      iex> Handover.outcome(%{status: "settled", outcome: "failed", reason: ["unbegun", ["a draft"]],
      ...>   answer: %{"blockers" => [%{"kind" => "draft", "refused" => "box"}]}})
      {:refused, :draft}
      iex> Handover.outcome(%{status: "settled", outcome: "failed", reason: "not_begun", answer: nil})
      {:waiting, :not_begun}
      iex> Handover.outcome(%{status: "settled", outcome: "failed", reason: ["down", "a", "b"],
      ...>   answer: nil})
      {:failed, %{outcome: :down, new: "a", old: "b"}}
      iex> Handover.outcome(%{status: "settled", outcome: "failed", reason: ["trust", "v", "why"],
      ...>   answer: nil})
      {:failed, %{outcome: :kept, new: {:refused, {:trust, "v", "why"}}, old: nil}}
      iex> Handover.outcome(%{status: "settled", outcome: "failed",
      ...>   reason: ["check", "v", ["app", "lacks a feature"]], answer: nil})
      {:failed,
       %{outcome: :kept, new: {:refused, {:check, "v", ["app", "lacks a feature"]}}, old: nil}}
  """
  @spec outcome(map) :: :open | :done | {:refused | :waiting, term} | {:failed, map}
  def outcome(%{status: status}) when status in ["claimed", "acted"], do: :open
  # `Acts` interrupts only a `claimed` row, and the `Mover` writes `acted` before it begins, so an
  # interrupted act touched no process.
  def outcome(%{status: "interrupted"}), do: {:waiting, :not_begun}
  def outcome(%{outcome: "verified"}), do: :done

  def outcome(%{outcome: "failed", reason: reason, answer: answer}) do
    case reason do
      "not_begun" ->
        {:waiting, :not_begun}

      ["unbegun" | _] ->
        {:refused, blocker(answer)}

      ["back", first | _] ->
        {:failed, %{outcome: :back, new: first, old: nil}}

      ["down", first, second | _] ->
        {:failed, %{outcome: :down, new: first, old: second}}

      ["pick", why | _] ->
        {:failed, %{outcome: :kept, new: {:refused, {:pick, why}}, old: nil}}

      ["trust", to, why | _] ->
        {:failed, %{outcome: :kept, new: {:refused, {:trust, to, why}}, old: nil}}

      # F-849: the app's account check refused the target before the stop. It holds the queue
      # as any failure does, so the next agent is never restarted into the same refusal.
      ["check", to, why | _] ->
        {:failed, %{outcome: :kept, new: {:refused, {:check, to, why}}, old: nil}}

      other ->
        {:failed, %{outcome: :unknown, new: other, old: nil}}
    end
  end

  def outcome(%{outcome: outcome, reason: reason}),
    do: {:failed, %{outcome: :unknown, new: {outcome, reason}, old: nil}}

  # A refused stop by its first blocker, in the drain's words (`Mover.refresh/5`).
  defp blocker(%{"blockers" => [first | _]}), do: held(first)
  defp blocker(_answer), do: {:stop, nil}

  defp held(%{"kind" => "background"} = b), do: {:background, b["pid"], b["command"]}
  defp held(%{"kind" => "stop"} = b), do: {:stop, b["refused"]}

  defp held(%{"kind" => kind}) do
    case kind do
      "turn" -> :turn
      "sending" -> :sending
      "call" -> :call
      "draft" -> :draft
      "dialog" -> :dialog
      other -> {:stop, other}
    end
  end

  # A reading's moment, as far as a refused stop knows it.
  defp stamp(nil), do: nil
  defp stamp(reading), do: Map.take(reading, [:line_at, :status])

  defp want(config, agent) do
    want = config.agents[agent]
    Map.merge(%{release: config.release, model: want.model}, Map.take(want, [:account]))
  end

  defp target(config, agent) do
    want = config.agents[agent]
    %{release: config.release, model: want.model, account: Map.get(want, :account)}
  end
end
