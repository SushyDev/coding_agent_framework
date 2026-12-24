defmodule CodingAgentFramework.LoginEvents do
  @moduledoc """
  The reader of lost logins in `Intake`'s rows (F-857, `model/tla/Login.tla`'s Take): a second
  source beside a session's screen, which a helper's notice drawn under the line once hid.

  **A failure.** A `StopFailure` whose `error` is `"authentication_failed"` (the hooks
  reference's value) marks the row's account through `Logins.failed/4`, with the row's session,
  its id and its `written_at`. The account is the row's, the one whose hooks posted it, so a
  session that moved since marks the account it ran on. The reason is
  `Stream.Fold.lost_reason/1`'s of the event's `last_assistant_message`; a line no table holds
  still marks, as expired, and its text is logged once. Any other `StopFailure` is passed.

  **A Stop.** Every `Stop` goes to `Logins.stopped/4`, which clears a mark only for a session
  that failed under it, after that failure.

  Rows are read oldest first by id, both events in one order, from its place: the row it has
  read up to. The place moves past a row only once `Logins` answered it. An answer that can never
  turn `:ok`, a refusal such as `{:unknown_account, name}`, is logged and passed. An unknown
  answer, or no `Logins` running, keeps the place, and the row is read again after `retry:` ms
  (30 s by default) or at the next cue, whichever comes first. So a mark a busy store refused is
  owed, not lost, and a restart reads from the stored place. A first start with no stored place
  begins past the last row: the rows before it are an earlier run's, read by the screen then.

  The place is stored through `Intake.place/5` once each row before it is answered, under two
  reader names, `login_events` for `StopFailure` and `login_events_stop` for `Stop`, so
  `Intake`'s prune never removes a row of either it has not read. It is given again each
  `place_every:` (a day), moved or not, as `Interventions`' is (F-351).

  The embedding app's tree starts one per host, after `Intake` and `Logins`. It reads at start,
  at each cue of `intake` (`reads/0`), after `retry:` when a row is owed, and by `check/2`.

      iex> CodingAgentFramework.LoginEvents.reads().topics
      ["intake"]
  """

  use GenServer

  require Logger

  alias CodingAgentFramework.{Intake, Logins}
  alias CodingAgentFramework.Intake.Table, as: IntakeTable
  alias CodingAgentFramework.Store.{Queued, Skip}
  alias CodingAgentFramework.Stream.Fold

  # Its names among the readers whose places `Intake` keeps, one per event it reads.
  @readers %{"StopFailure" => "login_events", "Stop" => "login_events_stop"}
  @retry 30_000
  @timeout 30_000
  @call 5_000
  @place_every 24 * 60 * 60 * 1000

  @doc """
  Starts the reader. Options: `intake:` (the host's `Intake`, which stores its places),
  `intake_db:` (the file of `Intake`'s table), `logins:` (the host's `Logins`), `host:`, and
  optionally `retry:` (ms before an owed row is read again), `call:` (ms each call to `Logins`
  may take) and `place_every:` (ms between gives of its places).
  """
  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc """
  Reads now. Answers `{:ok, %{read: n, owed: false}}` (the rows it moved past), or with `owed:
  true` when a row's answer was unknown and its place stays there.
  """
  @spec check(GenServer.server(), keyword) :: {:ok, map} | {:refused, term} | {:unknown, term}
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

  @doc "What it reads, for `Cues`: `Intake`'s rows."
  @spec reads() :: %{topics: [String.t()], cue: (pid, map -> :ok)}
  def reads, do: %{topics: ~w(intake), cue: &cue/2}

  @impl true
  def init(opts) do
    with {:ok, db} <- IntakeTable.open(Keyword.fetch!(opts, :intake_db)) do
      host = Keyword.fetch!(opts, :host)
      places = for {_event, reader} <- @readers, p = IntakeTable.place(db, host, reader), do: p
      past = if places == [], do: IntakeTable.last_id(db), else: Enum.min(places)

      s = %{
        intake: db,
        owner: Keyword.fetch!(opts, :intake),
        logins: Keyword.fetch!(opts, :logins),
        host: host,
        past: past,
        # The place `Intake` last stored, or nil before it took one.
        stored: nil,
        retry: Keyword.get(opts, :retry, @retry),
        call: Keyword.get(opts, :call, @call),
        place_every: Keyword.get(opts, :place_every, @place_every),
        # Whether a read after `retry:` is due, and the unknown lines already logged.
        retrying: false,
        logged: MapSet.new()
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
  def handle_call(:check, _from, s),
    do: Skip.call(s, fn -> with({reply, s} <- check_now(s), do: {:reply, reply, s}) end)

  @impl true
  def handle_info(:check, s) do
    Queued.take(:check)
    {:noreply, checked(s)}
  end

  def handle_info(:retry, s), do: {:noreply, checked(%{s | retrying: false})}

  def handle_info(:place, s) do
    Process.send_after(self(), :place, s.place_every)
    {:noreply, Skip.tick(__MODULE__, %{s | stored: nil}, &store/1)}
  end

  # F-261: one check answers every cue queued before it, since it reads afresh (`Queued.take/1`).
  # F-860: a check a busy store skipped gives the state from before, so `retry:` brings it
  # again, as it brings a row whose answer was unknown.
  defp checked(s) do
    s = Skip.tick(__MODULE__, s, &elem(check_now(&1), 1))
    if Skip.count(s).streak > 0, do: retry(s), else: s
  end

  defp check_now(s) do
    rows =
      @readers
      |> Map.keys()
      |> Enum.flat_map(&IntakeTable.events(s.intake, s.host, &1, s.past))
      |> Enum.sort_by(& &1.id)

    {s, read, owed} =
      Enum.reduce_while(rows, {s, 0, false}, fn row, {s, read, false} ->
        case take(s, row) do
          {:ok, s} -> {:cont, {%{s | past: row.id}, read + 1, false}}
          {:owed, s} -> {:halt, {s, read, true}}
        end
      end)

    s = if owed, do: retry(s), else: s
    {{:ok, %{read: read, owed: owed}}, store(s)}
  end

  defp take(s, %{event: "StopFailure"} = row) do
    case decode(row.data) do
      %{"error" => "authentication_failed"} = data ->
        text = data["last_assistant_message"]
        {known, reason} = Fold.lost_reason(if is_binary(text), do: text)
        s = if known == :unknown, do: unknown_line(s, row, text), else: s
        failure = %{session: row.session_id, id: row.id, at: row.written_at, reason: reason}
        answered(s, row, Logins.failed(s.logins, row.account, failure, timeout: s.call))

      _other ->
        {:ok, s}
    end
  end

  defp take(s, %{event: "Stop"} = row) do
    stop = %{session: row.session_id, id: row.id, at: row.written_at}
    answered(s, row, Logins.stopped(s.logins, row.account, stop, timeout: s.call))
  end

  defp answered(s, _row, {:ok, _}), do: {:ok, s}
  # No `Logins` running yet, or between its restarts: the row waits for it.
  defp answered(s, _row, {:refused, :no_logins}), do: {:owed, s}
  defp answered(s, _row, {:unknown, _}), do: {:owed, s}

  defp answered(s, row, {:refused, reason}) do
    Logger.warning("Login events passed #{row.event} row #{row.id}: #{inspect(reason)}")
    {:ok, s}
  end

  defp unknown_line(s, row, text) do
    if MapSet.member?(s.logged, text) do
      s
    else
      Logger.warning(
        "Account #{row.account} lost its login on a line no table holds: #{inspect(text)}"
      )

      %{s | logged: MapSet.put(s.logged, text)}
    end
  end

  defp decode(data) when is_binary(data) do
    case JSON.decode(data) do
      {:ok, %{} = map} -> map
      _ -> %{}
    end
  end

  defp decode(_data), do: %{}

  defp retry(%{retrying: true} = s), do: s

  defp retry(s) do
    Process.send_after(self(), :retry, s.retry)
    %{s | retrying: true}
  end

  # A place goes to `Intake` only after every row before it is answered. One it did not take
  # stays unstored and is given at the next read.
  defp store(%{past: past, stored: past} = s), do: s

  defp store(s) do
    stored =
      Enum.all?(@readers, fn {event, reader} ->
        match?({:ok, _}, Intake.place(s.owner, reader, event, s.past))
      end)

    if stored, do: %{s | stored: s.past}, else: s
  end
end
