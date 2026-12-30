defmodule CodingAgentFramework.Usage do
  @moduledoc """
  Each account's allowance and its usage limit: the one reader of both (`docs/design.md`,
  "Usage limits" and "Allowance"; `model/tla/Limit.tla`'s `Read`), and `pick/4`, the account
  new work goes to.

  The framework reads no credential and calls no API for it. Its sources, all Claude Code's:

  - **The status line**, its main source: Claude Code hands its `statusLine` command a JSON
    text with the account's two windows after every answer (`CodingAgentFramework.Usage.Reading`),
    and the command `CodingAgentFramework.Accounts.prepare/3` writes copies that text to
    `Accounts.usage_file/2`, `<home>/usage/<account>.json`, from any interactive session on the
    account. `seen_at` is the file's change time in ms.
  - **A headless session's stream**, read from the host's `Stream` on its cues when given one: its
    latest `rate_limit_event`, whose `unifiedWindows` holds both windows after an answer, and
    which names the limit at a rejection. A headless session draws no status line.
  - **A limit record**, an exact fact (`CodingAgentFramework.Usage.Limit`): from the stream's
    event, from a transcript's line (`Transcripts`' fold's `limit`, read from its table on each
    `transcripts:` cue when given `transcripts_db:`, every mode), and from any reader that hands
    one to `take/4`. The `StopFailure` hook's input is not one: it carries no reset (F-181's
    new-1), so it is evidence of the agent's turn only, `Sessions`'. It sets the
    account's `limited_until` (the reset), `limit_window`, `can_spend` and `evidence` (where it
    came from); a later reset replaces it, and one read late never shortens it. A model
    family's limit (`seven_day_opus`) is not the account's: it goes under its family in
    `model_limits` (F-564), by the same rule, and holds only the agents on that model
    (`CodingAgentFramework.Usage.Limit.holds?/2`, `Room.room/3`'s `model:`).

  Each window comes from the newest source that has it (F-309): a reading that lacks a window
  keeps the row's, and one that has it replaces it unless the row's is newer or the reading may
  be an old answer: every session, idle ones too, keeps rewriting the account's one file with the
  figure of its own last answer. So `Usage` remembers each session's last figure, and takes one
  in the row's window only when it differs from that session's last (F-797). It then takes a fall
  too, as when a window is reset before its time. The memory is this process's: after a start a
  session's first figure waits for its next change when the row has that window. The weekly
  window's time and source are `seen_at` and `source`, the five-hour one's `five_seen_at` and
  `five_source`. A window past its reset has the whole room again with no session needed
  (`CodingAgentFramework.Usage.Room`), so no reading goes stale: an idle account's reading is
  old and still right. A five-hour window past its reset reads as unread
  (`CodingAgentFramework.Usage.Reading.current/2`).

  `Usage` writes what it reads to `CodingAgentFramework.Usage.Table`, which it alone writes.
  The caller's supervision tree starts one `Usage` per instance, with no name. Each read writes
  only the rows that changed, in one transaction. A file that cannot be parsed keeps its row's
  last good reading, if any, and names the problem in `problem`; an account with no file and no
  other fact has no row. After a write that changed rows, or the first read, it calls `notify`
  with a cue per account, naming the topic and row ids, never the data: `%{topic:
  "usage:<host>:<account>", ids: ids}`. It must not raise.

      iex> {:ok, accounts} = CodingAgentFramework.Accounts.new(CodingAgentFramework.TestHost.test_dir(), ["work"])
      iex> db = Path.join(accounts.home, "usage.db")
      iex> {:ok, usage} = CodingAgentFramework.Usage.start_link(accounts: accounts, host: "laptop", db: db)
      iex> CodingAgentFramework.Usage.readings(usage)
      :unread
      iex> {:ok, _} = CodingAgentFramework.Usage.read(usage)
      iex> {:ok, %{readings: readings}} = CodingAgentFramework.Usage.readings(usage)
      iex> CodingAgentFramework.Usage.pick(readings, ["work"])
      {:ok, "work"}
  """

  use GenServer

  alias CodingAgentFramework.Store.{Queued, Skip}
  alias CodingAgentFramework.{Accounts, Reader, Store, Transcripts}
  alias CodingAgentFramework.Usage.{Limit, Reading, Room, Table}

  @windows ~w(used resets_at seen_at source five_used five_resets_at five_seen_at five_source)a
  # Each window's share, reset, time (ms) and source, the weekly one first.
  @window_keys [
    {:used, :resets_at, :seen_at, :source},
    {:five_used, :five_resets_at, :five_seen_at, :five_source}
  ]
  @limit ~w(limited_until limit_window can_spend evidence model_limits)a
  # Seconds past a reading's time beyond which its reset is not believed: 7 days and 1 (F-455).
  @ahead 8 * 86_400

  # F-860: ms after a cue's read that failed or was skipped until that cue comes again.
  @again_after 5_000

  @doc """
  The account new work goes to (a start, a resume that must leave its account; F-181, decided
  by the operator): among the usable accounts of `among`, the one with the most weekly room for
  the time left until its weekly reset at `now` (Unix seconds), by `Room.standing/3` (F-1058;
  `model/tla/AccountPick.tla`'s "rate"), the first in `among` at a tie. So room about to be lost
  at a reset is used first. One with less than 10 % of its five-hour window left comes after the
  others. An account with no reading has the whole room for a whole week. A spent one
  (`Room.room/3`), by its windows or its limit, is never picked, and credits never count as
  room. `Mains`, `Delegates` and the `Mover` share it; the `Scheduler`'s gate reads the same
  room (`Usage.Allowance`).

  Options: `usable:`, a function of an account's name answering `{:ok, _}` or `:ok` for one a
  launch may run on now and anything else for one it may not (the rule they share is
  `CodingAgentFramework.Logins.usable/3`: prepared and logged in), by default every account;
  `full_at:` and `model:` (the new work's model, whose own model limits count), as
  `Room.room/3`'s; `week_least:` (percent), for a move: an account with no more weekly room than
  that comes after the others, as in `Room.standing/3`; `kept:`, the accounts kept for the main
  sessions (F-1074), for a delegate's pick: each is left out, and when that leaves none to pick the
  answer is `{:refused, {:kept_for_mains, retry_at}}`, `retry_at` (ms) the earliest one of the others
  has room again, or nil when no time is known. A list with none of `among` changes nothing.

  Answers `{:ok, account}`; `{:refused, {:none_usable, reasons}}`, each account's answer, when
  none is usable; `{:unknown, {:none_usable, reasons}}` when none is usable and at least one
  check could not tell (F-932): a check that could not tell decides nothing, so the caller may
  ask again; `{:refused, {:allowance, retry_at}}` when every usable one is spent,
  `retry_at` (ms) the earliest one has room again; `{:refused, :no_account}` for an empty
  `among`. Pure but for `usable`, and total over `readings`, a map of account to reading as
  `readings/2` gives it.

      iex> readings = %{"a" => %{used: 80.0, resets_at: 600_000},
      ...>              "b" => %{used: 30.0, resets_at: 600_000, five_used: 95.0, five_resets_at: 150},
      ...>              "c" => %{used: 50.0, resets_at: 600_000}}
      iex> CodingAgentFramework.Usage.pick(readings, ["a", "b", "c"], 100)
      {:ok, "c"}
      iex> CodingAgentFramework.Usage.pick(readings, ["a", "b"], 160)
      {:ok, "b"}
      iex> CodingAgentFramework.Usage.pick(readings, ["a", "new"], 100)
      {:ok, "new"}
      iex> CodingAgentFramework.Usage.pick(readings, ["a", "new"], 500_000)
      {:ok, "a"}
      iex> CodingAgentFramework.Usage.pick(%{"a" => %{used: 10.0, resets_at: 200, limited_until: 150}}, ["a"], 100)
      {:refused, {:allowance, 150_000}}
      iex> CodingAgentFramework.Usage.pick(readings, ["a", "c"], 100, usable: &if(&1 == "c", do: {:refused, :x}, else: :ok))
      {:ok, "a"}
      iex> CodingAgentFramework.Usage.pick(readings, ["c"], 100, usable: fn _ -> {:refused, :x} end)
      {:refused, {:none_usable, %{"c" => {:refused, :x}}}}
      iex> CodingAgentFramework.Usage.pick(readings, ["a", "c"], 100, usable: &if(&1 == "c", do: {:unknown, :store_busy}, else: {:refused, :x}))
      {:unknown, {:none_usable, %{"a" => {:refused, :x}, "c" => {:unknown, :store_busy}}}}
      iex> CodingAgentFramework.Usage.pick(readings, ["a", "c"], 100, usable: &if(&1 == "c", do: {:unknown, :store_busy}, else: :ok))
      {:ok, "a"}
      iex> CodingAgentFramework.Usage.pick(readings, ["a", "c"], 100, kept: ["c"])
      {:ok, "a"}
      iex> CodingAgentFramework.Usage.pick(readings, ["a", "c"], 100, kept: ["a", "c"])
      {:refused, {:kept_for_mains, nil}}
  """
  @spec pick(map, [term], integer, keyword) ::
          {:ok, term}
          | {:refused, {:allowance, integer} | {:none_usable, map} | :no_account}
          | {:refused, {:kept_for_mains, integer | nil}}
          | {:unknown, {:none_usable, map}}
  def pick(readings, among, now \\ System.os_time(:second), opts \\ [])

  def pick(readings, among, now, opts) when is_map(readings) and is_list(among) do
    {kept, opts} = Keyword.pop(opts, :kept, [])
    others = Enum.reject(among, &(&1 in kept))

    case picked(readings, others, now, opts) do
      {:refused, why} when others != among -> {:refused, {:kept_for_mains, retry_at(why)}}
      answer -> answer
    end
  end

  def pick(_, _, _, _), do: {:refused, :no_account}

  defp retry_at({:allowance, at}), do: at
  defp retry_at(_none_usable), do: nil

  @doc """
  Why a delegate waits or does not go, when the accounts are kept for the main sessions
  (`{:kept_for_mains, retry_at}`), in words.

      iex> CodingAgentFramework.Usage.kept_words(1_797_078_600_000)
      "the main sessions' accounts are kept for them, and no other account has room until 2026-12-12T12:30:00.000Z"
      iex> CodingAgentFramework.Usage.kept_words(nil)
      "the main sessions' accounts are kept for them, and no other account can take it; no time is known"
  """
  @spec kept_words(integer | nil) :: String.t()
  def kept_words(retry_at) do
    "the main sessions' accounts are kept for them, and no other account " <>
      if retry_at,
        do:
          "has room until #{retry_at |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()}",
        else: "can take it; no time is known"
  end

  defp picked(readings, among, now, opts) do
    usable = Keyword.get(opts, :usable, fn _ -> :ok end)
    checked = for account <- Enum.uniq(among), do: {account, usable.(account)}
    ok = for {account, answer} <- checked, answer == :ok or match?({:ok, _}, answer), do: account

    rooms =
      for account <- ok,
          do: {account, Room.room(Map.get(readings, account), now, opts)}

    open = for {account, {:room, _}} <- rooms, do: account
    spent = for {_, {:spent, at}} <- rooms, do: at

    cond do
      open != [] ->
        # The first of the largest, so the first in `among` at a tie.
        {:ok, Enum.max_by(open, &Room.standing(Map.get(readings, &1), now, opts))}

      spent != [] ->
        {:refused, {:allowance, Enum.min(spent)}}

      Enum.any?(checked, &match?({_, {:unknown, _}}, &1)) ->
        {:unknown, {:none_usable, Map.new(checked)}}

      checked != [] ->
        {:refused, {:none_usable, Map.new(checked)}}

      true ->
        {:refused, :no_account}
    end
  end

  @doc """
  Starts `Usage`. Options: `accounts:` (an `Accounts`), `host:` (this host's name, for the
  topics), `db:` (this instance's SQLite path), and optionally `stream:` (`{module, server}`: the
  host's `CodingAgentFramework.Stream` and its process, whose `rows/2` it reads at each of its
  cues), `transcripts_db:` (the SQLite path of the host's `Transcripts`, whose rows of an
  account it reads at each of that account's cues), `notify:` (a function of one cue), `read_mark:` (`Reader.mark/3`), `interval:` (ms between reads
  of the files; without it, reads happen only on `read/2`) and `again_after:` (ms after a cue's
  read that failed or a busy store skipped until that cue comes again, #{@again_after} by
  default).
  """
  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc """
  The topics of the cues it writes, each as its whole shape, `*` for a word it fills in
  (`CodingAgentFramework.Cues`): `usage:<host>:<account>`.
  """
  @spec writes() :: [String.t()]
  def writes, do: ~w(usage:*:*)

  @doc """
  What `Usage` reads, for `Cues`: the host's stream (a headless session's readings and limit)
  and its transcripts (any session's limit).
  """
  @spec reads() :: %{topics: [String.t()], cue: (pid, map -> :ok)}
  def reads, do: %{topics: ~w(stream transcripts), cue: &cue/2}

  @doc """
  A cue of what `Usage` reads: it reads the `Stream`'s rows, or the account's `Transcripts`
  rows, again. Never waits.
  """
  @spec cue(GenServer.server(), map) :: :ok
  def cue(usage, %{topic: "stream:" <> _}), do: GenServer.cast(usage, :stream)

  def cue(usage, %{topic: "transcripts:" <> rest}) do
    case String.split(rest, ":") do
      [_host, account] -> GenServer.cast(usage, {:transcripts, account})
      _ -> :ok
    end
  end

  def cue(_usage, _cue), do: :ok

  @doc """
  Reads every account's file now. Returns `{:ok, %{readings: n, problems: n, ids: ids}}`, where
  `ids` are the `{account, id}` of the rows written.
  """
  @spec read(GenServer.server(), keyword) :: {:ok, map} | {:refused, term} | {:unknown, term}
  def read(usage, opts \\ []), do: call(usage, :read, opts)

  @doc """
  Takes one fact about `account`'s usage from a reader, `fact` a map of `at:` (when it was
  written, ms), `evidence:` (where it came from: a map of strings, such as `%{"source" =>
  "transcript", "session" => id}`), and either or both of `limit:` (a limit record, a decoded
  `quotaLimits` or `rate_limit_info` map) and `windows:` (a `rate_limit_event`'s
  `unifiedWindows`). A record that is not a rejection adds nothing, and so does a window older
  than the account's own of it. Answers `{:ok, %{ids: ids}}` (the rows written, none when nothing changed), or
  `{:refused, reason}` for an unknown account or a malformed fact.

      Usage.take(usage, "work", %{at: 1_795_243_405_000, evidence: %{"source" => "transcript"},
        limit: %{"status" => "rejected", "resetsAt" => 1_795_254_036, "rateLimitType" => "five_hour"}})
      #=> {:ok, %{ids: [{"work", 1}]}}
  """
  @spec take(GenServer.server(), String.t(), map, keyword) ::
          {:ok, map} | {:refused, term} | {:unknown, term}
  def take(usage, account, fact, opts \\ []), do: call(usage, {:take, account, fact}, opts)

  @doc """
  `:unread` before the first read; then when it last read and each account's reading by name:
  the weekly window's `used`, `resets_at`, `seen_at` (ms) and `source` (`"status_line"` or
  `"stream"`), the five-hour one's `five_used`, `five_resets_at`, `five_seen_at` and
  `five_source` (all nil once its reset has passed, `Reading.current/2`), `problem`, and its limit, `limited_until`, `limit_window`, `can_spend` (a
  boolean) and `evidence` (a map, or nil), and `model_limits`, each model family's limit in
  force (`Usage.Limit.models/1`). An account with no fact has no entry.
  """
  @spec readings(GenServer.server(), keyword) ::
          :unread | {:ok, map} | {:refused, term} | {:unknown, term}
  def readings(usage, opts \\ []), do: call(usage, :readings, opts)

  defp call(usage, request, opts),
    do: Reader.call(usage, request, Keyword.get(opts, :timeout, 10_000), :no_usage)

  @impl true
  def init(opts) do
    with {:ok, db} <- Table.open(Keyword.fetch!(opts, :db)),
         {:ok, transcripts} <- transcripts_db(opts[:transcripts_db]) do
      cache =
        case Table.rows(db) do
          :unread -> %{}
          {:ok, %{rows: rows}} -> Map.new(rows, &{&1.account, Map.take(&1, Table.data_columns())})
        end

      state = %{
        accounts: Keyword.fetch!(opts, :accounts),
        host: Keyword.fetch!(opts, :host),
        stream: Keyword.get(opts, :stream),
        transcripts: transcripts,
        clock: Keyword.get(opts, :clock, fn -> System.os_time(:second) end),
        db: db,
        cache: cache,
        # The stream's last event taken per session, so an unchanged one is not taken again;
        # and each transcript's last limit line taken, by its uuid.
        streamed: %{},
        # F-797: what each session's last status line said, by {account, session id}.
        told: %{},
        lines: %{},
        # F-860: each cue's pending timer after a read that failed (`Queued.again/4`).
        again: %{},
        again_after: Keyword.get(opts, :again_after, @again_after)
      }

      {:ok, Map.merge(state, Reader.loop(opts))}
    else
      {:refused, reason} -> {:stop, reason}
    end
  end

  @impl true
  def handle_call(request, from, state),
    do: Skip.call(state, fn -> handle_request(request, from, state) end)

  defp handle_request(:read, _from, state) do
    {reply, state} = read_now(state)
    {:reply, reply, state}
  end

  defp handle_request({:take, account, fact}, _from, state) do
    with true <- account in state.accounts.names or {:refused, {:unknown_account, account}},
         {:ok, row} <- taken(state.cache[account], fact, :unknown, state.clock.()) do
      {ids, state} = write(state, %{account => row}, false)
      {:reply, {:ok, %{ids: ids}}, state}
    else
      refused -> {:reply, refused, state}
    end
  end

  defp handle_request(:readings, _from, state) do
    now = state.clock.()

    reply =
      with {:ok, %{read_at: at, rows: rows}} <- Table.rows(state.db),
           do: {:ok, %{read_at: at, readings: Map.new(rows, &{&1.account, shown(&1, now)})}}

    {:reply, reply, state}
  end

  defp transcripts_db(nil), do: {:ok, nil}
  defp transcripts_db(path), do: Transcripts.Table.open(path)

  @impl true
  def handle_cast({:transcripts, _account}, %{transcripts: nil} = state), do: {:noreply, state}

  # F-860 (`CueMerge.tla`): each cue's read is afresh, so it answers the copies of that same
  # cue queued before it: one account's cues merge, and another account's stay queued. Taken,
  # they bring nothing more, so a read that fails or is skipped arms that cue again.
  def handle_cast({:transcripts, account} = cue, state) do
    Queued.take({:"$gen_cast", cue})

    with true <- account in state.accounts.names,
         {:ok, %{rows: rows}} <- Transcripts.Table.rows(state.transcripts, state.host, account) do
      {:noreply, __MODULE__ |> Skip.tick(state, &take_lines(&1, account, rows)) |> ran(cue)}
    else
      false -> {:noreply, state}
      unread -> {:noreply, again(state, cue, unread)}
    end
  end

  def handle_cast(:stream, %{stream: nil} = state), do: {:noreply, state}

  def handle_cast(:stream, state) do
    Queued.take({:"$gen_cast", :stream})
    {module, stream} = state.stream

    case module.rows(stream, timeout: 5_000) do
      {:ok, %{rows: rows}} ->
        {:noreply, __MODULE__ |> Skip.tick(state, &take_stream(&1, rows)) |> ran(:stream)}

      unread ->
        {:noreply, again(state, :stream, unread)}
    end
  end

  # A read a busy store skipped is a read that failed.
  defp ran(%{busy: %{streak: n}} = state, cue) when n > 0, do: again(state, cue, :busy)
  defp ran(state, cue), do: again(state, cue, {:ok, :read})

  defp again(state, cue, outcome) do
    ref = Queued.again(outcome, state.again[cue], {:"$gen_cast", cue}, state.again_after)
    %{state | again: Map.put(state.again, cue, ref)}
  end

  @impl true
  def handle_info(:tick, state), do: {:noreply, Reader.tick(__MODULE__, state, &read_now/1)}

  defp read_now(state) do
    now = state.clock.()

    {rows, told} =
      Enum.reduce(state.accounts.names, {%{}, state.told}, fn name, {rows, told} ->
        with {:ok, path} <- Accounts.usage_file(state.accounts, name),
             {row, told} when row != :none <- row(path, name, state.cache[name], told, now) do
          {Map.put(rows, name, row), told}
        else
          _ -> {rows, told}
        end
      end)

    state = %{state | told: told}
    {ids, state} = write(state, rows, true)
    problems = Enum.count(rows, fn {_, row} -> row.problem end)
    {{:ok, %{readings: map_size(rows), problems: problems, ids: ids}}, state}
  end

  # Writes `rows` (account to row) over the cache: all of them when `whole` (a read of the
  # files, which deletes a row it no longer finds), else only those named.
  defp write(state, rows, whole) do
    next = if whole, do: rows, else: Map.merge(state.cache, rows)

    at = System.os_time(:millisecond)
    {:ok, %{ids: ids, first: first}} = Table.write(state.db, Reader.diff(state.cache, next), at)

    for name <- state.accounts.names, mine <- [for({^name, id} <- ids, do: id)] do
      topic = "usage:#{state.host}:#{name}"
      Reader.cue(state.notify, topic, %{ids: mine, first: first})
      # Only a read of every file is a read of every account (F-712).
      if whole, do: Reader.mark(state, topic, at)
    end

    {ids, %{state | cache: next}}
  end

  # The file's change time first, then its bytes, so the age shown is never younger than them.
  # Both calls bypass the VM's file server. A window a newer stream reading gave is kept, so is
  # one the file lacks, and so is the limit; an account whose file is gone keeps a row while it
  # has a window from the stream or a limit.
  defp row(path, account, cached, told, now) do
    with {:ok, info} <- :prim_file.read_file_info(path, [{:time, :posix}]),
         {:ok, bytes} <- :prim_file.read_file(path) do
      mtime = File.Stat.from_record(info).mtime * 1000

      case Reading.parse(bytes) do
        {:ok, reading} ->
          {says, told} = says(told, account, Reading.answer(bytes), reading, mtime)
          row = take_newer(base(cached), reading, mtime, "status_line", says)
          {%{drop_foreign(row, now) | problem: nil}, told}

        {:malformed, reason} ->
          {%{base(cached) | problem: Store.text(reason)}, told}
      end
    else
      {:error, :enoent} -> {kept(cached), told}
      {:error, reason} -> {%{base(cached) | problem: Store.text({:unreadable, reason})}, told}
    end
  end

  # F-797: what a status line says of each window, against the same session's last one. Every
  # session rewrites the account's one file every few seconds with the figure of its own last
  # answer, so only a figure that differs from that session's last is `:news`. The same figure
  # after a new answer (its API time moved) is `:confirmed`, and with none it is `:repeated`, as
  # is a session's first: nothing tells how old that one is. A text that names no session is
  # `:unknown`.
  defp says(told, _account, %{session: nil}, _reading, _at), do: {fn _ -> :unknown end, told}

  defp says(told, account, %{session: session, api_ms: api_ms}, reading, at) do
    key = {account, session}
    last = told[key]

    says = fn {used, resets} ->
      cond do
        last == nil -> :repeated
        {last.reading[used], last.reading[resets]} != {reading[used], reading[resets]} -> :news
        last.api_ms != api_ms -> :confirmed
        true -> :repeated
      end
    end

    # A session silent for longer than any window has nothing left to be compared with.
    told =
      if last, do: told, else: Map.reject(told, fn {_, t} -> t.at < at - @ahead * 1000 end)

    {says, Map.put(told, key, %{reading: reading, api_ms: api_ms, at: at})}
  end

  # Each window `reading` has (its share not nil) replaces the row's unless the row's is newer or
  # `takes?/5` refuses it; each window it lacks stays as the row has it. `says` answers what the
  # reading says of a window. A row with a window has its time: one written before each window
  # kept its own gained it at `Table.open/1` (F-317).
  defp take_newer(row, reading, at, source, says) do
    Enum.reduce(@window_keys, row, fn {used, resets, seen, from}, row ->
      held = row[seen]

      if is_number(reading[used]) and not (is_integer(held) and held > at) and
           takes?(row, reading, {used, resets}, says.({used, resets}), div(at, 1000)),
         do:
           Map.merge(row, %{
             used => reading[used],
             resets => reading[resets],
             seen => at,
             from => source
           }),
         else: row
    end)
  end

  # Whether a window of `reading` replaces the row's, by `Reading.same_window?/2`.
  # A later window is taken whatever its figure. In the row's own window, or an earlier one:
  # - `:news`, a session's new answer, is taken whether it rose or fell (F-797), as a window may
  #   be reset before its time; not one whose reset has passed, which is of the last window;
  # - `:confirmed` only gives the row's own figure its time;
  # - `:repeated` is never taken: it may be any age;
  # - `:unknown` is taken only in the same window and when it does not fall (F-455).
  # A reset is believed only up to @ahead past the reading's time (the weekly window plus slack):
  # one wrong far-future reset would otherwise hold the row until it passed.
  defp takes?(row, reading, {used, resets}, says, now) do
    case {row[resets], reading[resets]} do
      {held, new} when is_integer(held) and is_integer(new) ->
        same = Reading.same_window?(new, held) and is_number(row[used])

        cond do
          # The row's own reset past belief: any reading replaces it.
          held > now + @ahead -> true
          new > now + @ahead -> false
          new > held and not Reading.same_window?(new, held) -> true
          says == :news -> new > now
          says == :confirmed -> same and not differs?(reading[used], row[used])
          says == :unknown -> same and not lower?(reading[used], row[used])
          true -> false
        end

      _no_reset ->
        true
    end
  end

  # Shares are compared to 1e-6, as a stream's fraction times 100 is not exact.
  defp lower?(new, held), do: new < held - 1.0e-6
  defp differs?(a, b), do: abs(a - b) > 1.0e-6

  defp kept(%{source: "stream"} = cached), do: %{cached | problem: nil}
  defp kept(%{five_source: "stream"} = cached), do: %{cached | problem: nil}
  defp kept(%{limited_until: at} = cached) when is_integer(at), do: %{cached | problem: nil}
  defp kept(%{model_limits: m} = cached) when is_binary(m), do: %{cached | problem: nil}
  defp kept(_cached), do: :none

  defp base(nil),
    do: Map.new(Table.data_columns(), &{&1, nil})

  defp base(row), do: row

  # A fact over the account's row: its windows where newer, its limit where it replaces.
  defp taken(cached, %{at: at, evidence: evidence} = fact, says, now)
       when is_integer(at) and is_map(evidence) do
    row = base(cached)

    with {:ok, row} <- take_windows(row, fact[:windows], at, says),
         {:ok, row} <- take_limit(row, fact[:limit], Map.put(evidence, "at", at), now),
         do: {:ok, drop_foreign(row, now)}
  end

  defp taken(_cached, _fact, _says, _now), do: {:refused, {:bad, :fact}}

  # F-498 (b): the account's own reading of the limit's current window, under its limit, decides
  # against a limit that names another reset (a record copied from another account) or that is
  # older than the reading (a line read late, as after a restart). Such a limit is not taken,
  # and one held is dropped (`AccountLimit.tla`'s Drops). A limit the account reached names its
  # own reset, and a reading after it shows the window full, so it stays.
  defp drop_foreign(row, now) do
    if foreign?(row, now),
      do: %{row | limited_until: nil, limit_window: nil, can_spend: nil, evidence: nil},
      else: row
  end

  defp foreign?(row, now) do
    with at when is_integer(at) <- row[:limited_until],
         {used, resets, seen} <- window_keys(row[:limit_window]),
         share when is_number(share) <- row[used],
         own when is_integer(own) <- row[resets],
         true <- own > now and share < 100 do
      not Reading.same_window?(own, at) or newer?(row[seen], row[:evidence])
    else
      _ -> false
    end
  end

  # The reading (ms) was seen after the limit was reached; a limit taken before this unit names
  # no time.
  defp newer?(seen, evidence) when is_integer(seen) and is_binary(evidence) do
    case JSON.decode(evidence) do
      {:ok, %{"at" => at}} when is_integer(at) -> seen > at
      _ -> false
    end
  end

  defp newer?(_seen, _evidence), do: false

  defp window_keys("seven_day"), do: {:used, :resets_at, :seen_at}
  defp window_keys("five_hour"), do: {:five_used, :five_resets_at, :five_seen_at}
  defp window_keys(_window), do: nil

  defp take_windows(row, nil, _at, _says), do: {:ok, row}

  defp take_windows(row, unified, at, says) do
    case Reading.windows(unified) do
      {:ok, w} -> {:ok, take_newer(row, w, at, "stream", fn _ -> says end)}
      {:malformed, reason} -> {:refused, {:malformed, reason}}
    end
  end

  defp take_limit(row, nil, _evidence, _now), do: {:ok, row}

  defp take_limit(row, record, evidence, now) do
    case Limit.parse(record) do
      {:ok, %{model: family} = limit} when is_binary(family) ->
        {:ok, take_model(row, family, limit, evidence, now)}

      {:ok, limit} ->
        new =
          Map.merge(row, %{
            limited_until: limit.limited_until,
            limit_window: limit.window,
            can_spend: if(limit.can_spend, do: 1, else: 0),
            evidence: JSON.encode!(evidence)
          })

        # A foreign limit never replaces the account's own.
        if Limit.replaces?(limit, row, now) and not foreign?(new, now),
          do: {:ok, new},
          else: {:ok, row}

      :none ->
        {:ok, row}

      {:malformed, reason} ->
        {:refused, {:malformed, reason}}
    end
  end

  # F-564: a model family's limit is kept under its family, by the account's rule, never as the
  # account's (`AccountLimit.tla`'s scope). Limits past their reset are dropped as it writes.
  defp take_model(row, family, limit, evidence, now) do
    models =
      for {f, m} <- Limit.models(row[:model_limits]), m["until"] > now, into: %{}, do: {f, m}

    held = with %{"until" => until} <- models[family], do: %{limited_until: until}

    entry = %{
      "until" => limit.limited_until,
      "window" => limit.window,
      "can_spend" => limit.can_spend,
      "evidence" => evidence
    }

    models =
      if Limit.replaces?(limit, held, now), do: Map.put(models, family, entry), else: models

    %{row | model_limits: if(models == %{}, do: nil, else: JSON.encode!(models))}
  end

  # Each headless session's latest `rate_limit_event`, once, on the account its transcript is
  # under. A row's write time stands for the event's.
  defp take_stream(state, rows) do
    Enum.reduce(rows, state, fn row, state ->
      info = Map.get(row, :rate_limit)

      with true <- is_map(info) and state.streamed[row.session] != info,
           {:ok, account} <- account_of(state.accounts, row.transcript),
           fact = %{
             at: row.written_at,
             evidence: %{"source" => "stream", "session" => row.session},
             limit: info,
             windows: info["unifiedWindows"]
           },
           # F-797: a session's next event is a new answer. Its first may be any age, as the row's
           # write time moves with the row's other columns.
           says = if(state.streamed[row.session], do: :news, else: :unknown),
           {:ok, new} <- taken(state.cache[account], fact, says, state.clock.()) do
        {_ids, state} = write(state, %{account => new}, false)
        %{state | streamed: Map.put(state.streamed, row.session, info)}
      else
        _ -> %{state | streamed: Map.put(state.streamed, row.session, info)}
      end
    end)
  end

  # Each transcript's last limit line, once, on the account it is under; its own time is the
  # fact's, or the row's write time where it has none.
  defp take_lines(state, account, rows) do
    Enum.reduce(rows, state, fn row, state ->
      key = {account, row.session_id}

      with %{record: %{} = record, uuid: uuid} = line <- Map.get(row, :limit),
           true <- state.lines[key] != uuid do
        evidence = %{"source" => "transcript", "session" => row.session_id, "line" => uuid}
        at = line_time(line.at, row.written_at)
        fact = %{at: at, evidence: evidence, limit: record}
        state = %{state | lines: Map.put(state.lines, key, uuid)}

        with false <- copied?(row, at),
             {:ok, new} <- taken(state.cache[account], fact, :unknown, state.clock.()) do
          state |> write(%{account => new}, false) |> elem(1)
        else
          _ -> state
        end
      else
        _ -> state
      end
    end)
  end

  defp line_time(at, written_at) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, time, _} -> DateTime.to_unix(time, :millisecond)
      _ -> written_at
    end
  end

  defp line_time(_at, written_at), do: written_at

  # F-498 (a): a line written up to the transcript's last copy here was written on another
  # account, or before the session left this one (`AccountLimit.tla`'s Marked).
  defp copied?(%{path: path}, at) when is_binary(path) do
    copied = Transcripts.Copy.copied_at(path)
    is_integer(copied) and at <= copied
  end

  defp copied?(_row, _at), do: false

  defp account_of(accounts, path) when is_binary(path) do
    Enum.find_value(accounts.names, {:refused, :no_account}, fn name ->
      {:ok, dir} = Accounts.config_dir(accounts, name)
      if String.starts_with?(path, dir <> "/"), do: {:ok, name}
    end)
  end

  defp account_of(_accounts, _path), do: {:refused, :no_account}

  defp shown(row, now) do
    evidence =
      case row.evidence && JSON.decode(row.evidence) do
        {:ok, map} -> map
        _ -> nil
      end

    row
    |> Map.take(@windows ++ @limit ++ [:problem])
    |> Map.merge(%{
      can_spend: row.can_spend in [1, true],
      evidence: evidence,
      model_limits:
        for({f, m} <- Limit.models(row.model_limits), m["until"] > now, into: %{}, do: {f, m})
    })
    |> Reading.current(now)
  end
end
