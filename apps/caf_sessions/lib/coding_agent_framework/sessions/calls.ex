defmodule CodingAgentFramework.Sessions.Calls do
  @moduledoc """
  Tells whether the permission menu a session's pane shows is still the one a card was read from
  (F-1011; `docs/design.md`, "Prompts"; `model/tla/Menu.tla`'s Sign). Two equal calls one after
  another draw menus that read the same. Each call posts its `PreToolUse` before its menu is
  drawn, so an equal call posted since the card's read says that the menu may be another one.
  Two calls are equal by the hashes `Intake` keeps with them (`Intake.MenuHash.equal?/2`).

  It reads `Intake`'s rows read-only, in the caller's process, and starts none. Without the app's
  `pre_tool_use:` callback those posts are not kept, and no call says anything.

  A call's menu may stand though its row is not in the table: a busy store has it written later, or
  never (F-1031, `Intake.OwedCalls`). `stored/2` says whether the table has every call. Ask it after
  the pane is read and before the table is, or a row written between the two is missed.

  Not every call posted counts. A subagent posts its own under the same session's id, so a menu's
  every press would be refused while a subagent works.
  """

  alias CodingAgentFramework.Intake.{MenuHash, OwedCalls, Table}
  alias CodingAgentFramework.Sessions.{Fit, Shown}
  alias CodingAgentFramework.Store

  @typedoc "The host, the account and the session whose calls they are."
  @type session :: {String.t(), String.t(), String.t() | nil}

  @doc """
  Whether the table has every call and request of `session` that may have a menu. `{:unread,
  :store_busy}` while `Intake` still owes the row of one, and `{:unread, :call_not_stored}` when
  the row of one that has not ended was dropped. No other session's owed row counts. A file that
  can't be read answers `{:unread, {:owed_calls, reason}}`.
  """
  @spec stored(String.t(), session) :: :ok | {:unread, term}
  def stored(path, {host, account, id}) do
    with {:ok, [_ | _] = entries} <- OwedCalls.read(OwedCalls.path(path, host)),
         [_ | _] = own <-
           Enum.filter(entries, &(&1["account"] == account and &1["session"] == id)) do
      unstored(path, host, own)
    else
      {:unknown, reason} -> {:unread, {:owed_calls, reason}}
      _none -> :ok
    end
  end

  defp unstored(path, host, entries) do
    over = fn db ->
      upto = Table.last_id(db)
      Enum.all?(entries, &Table.entry_over?(db, host, &1, upto))
    end

    with false <- Enum.any?(entries, &(&1["state"] == "owed")),
         {:ok, ended?} <- read(path, false, over) do
      if ended?, do: :ok, else: {:unread, :call_not_stored}
    else
      true -> {:unread, :store_busy}
      unread -> unread
    end
  end

  @doc """
  Whether `Intake` holds a request of `session` that waits on a person (`Intake.Table.waiting/2`),
  so its dialog has a card whatever its screen shows (F-1095).
  """
  @spec held?(String.t(), session) :: {:ok, boolean} | {:unread, term}
  def held?(path, {host, account, id}) do
    read(path, false, fn db ->
      Enum.any?(Table.waiting(db, host), &(&1.account == account and &1.session_id == id))
    end)
  end

  @doc "The id of the last row in the file at `path`: a place among the posts."
  @spec last(String.t()) :: {:ok, non_neg_integer} | {:unread, term}
  def last(path), do: read(path, 0, &Table.last_id/1)

  @doc """
  Whether a call of `session` posted since the card's read may have drawn an equal menu.
  `place` is the ids of the last row before that read of the pane and after it, or nil for no
  card. With `upto` only the posts up to that id count, by default all.

  The card's menu is of a call posted by the end of its read that had not run at its start: one
  that ran during the read may have had its menu on the pane still. So a later post counts when
  it is equal to one of those before it. When none of those is stored, any later post counts.
  """
  @spec another(String.t(), session, {integer, integer} | nil, integer | nil) ::
          {:ok, boolean} | {:unread, term}
  def another(path, session, place, upto \\ nil)
  def another(_path, _session, nil, _upto), do: {:ok, false}

  def another(path, {host, account, id}, place, upto) do
    read(path, false, fn db ->
      %{posted: posted, asked: asked} =
        Table.calls(db, host, account, id, place, upto || Table.last_id(db))

      Enum.any?(posted, fn {n, post} ->
        asked == [] or Enum.any?(asked, fn {m, call} -> m < n and MenuHash.equal?(call, post) end)
      end)
    end)
  end

  @doc """
  Which calls and stored requests of `session` fit a menu that shows only `shown` of its text
  (`Sessions.Fit`; F-1014, `Menu.tla`'s `Tall`). Ask it only for such a menu: it reads the requests'
  whole text, which a menu that shows all does not need. As `another/4`, ask `stored/2` before it.
  `read` is `{from, upto}`, the table's last rows before and after the read of the pane
  (`Intake.Table.menu_calls/5`); without it, a press's check, both are its last row now. `over` has
  the ids of what a No of the framework's refused (`Menu.over/1`), which no row may say yet. The answer's
  `over` has those of them that a later read still needs: not one that a row says has ended by now,
  nor one that the table no longer has.
  """
  @spec fit(String.t(), session, Shown.t(), [integer], {integer, integer} | nil) ::
          {:ok, %{requests: list, unsure: list, over: [integer]}} | {:unread, term}
  def fit(path, {host, account, id}, shown, over \\ [], bounds \\ nil) do
    read(path, Map.put(Fit.of(shown, [], []), :over, []), fn db ->
      last = Table.last_id(db)
      read = Table.menu_calls(db, host, account, id, bounds || {last, last})
      calls = Enum.map(read.calls, &%{&1 | ended: &1.ended or &1.id in over})
      fit = Fit.of(shown, calls, Enum.reject(read.requests, &(&1.id in over)), read.all?)
      Map.put(fit, :over, needed(over, read))
    end)
  end

  # Of a read with more than it took, nobody knows which are gone.
  defp needed(over, %{all?: false}), do: over

  defp needed(over, read) do
    open = for %{ended: false, id: id} <- read.calls, do: id
    Enum.filter(over, &(&1 in open or Enum.any?(read.requests, fn r -> r.id == &1 end)))
  end

  @doc """
  The `tool_use_id` of the one call of `session` that a refused menu was of (`Menu.refused/1`), for
  `Intake.refused_by_press/5` (`Menu.tla`'s MarkRefused). `place` is that of the card's read, as
  `another/4` takes it, and `call` the row of a cut menu's one call, or nil for a menu that shows
  all. That one is of a call posted by the end of the read that had not ended at its start, so with
  two of them, or more than are read, it is `:none`: nobody knows which was refused.
  """
  @spec refused(String.t(), session, {integer, integer}, integer | nil) ::
          {:ok, String.t()} | :none | {:unread, term}
  def refused(path, {host, account, id}, place, call) do
    empty = %{calls: [], all?: true}

    with {:ok, read} <- read(path, empty, &Table.menu_calls(&1, host, account, id, place)) do
      open = Enum.reject(read.calls, & &1.ended)

      case {call, open} do
        {nil, [%{tool_use_id: one}]} when read.all? -> {:ok, one}
        {nil, _} -> :none
        _ -> Enum.find_value(read.calls, :none, &(&1.id == call && {:ok, &1.tool_use_id}))
      end
    end
  end

  # The press asks from the `Inlet`'s process, which a raise would end.
  defp read(path, empty, fun) do
    case Store.read_only(path, "intake_events", empty, fun) do
      {:ok, answer} -> {:ok, answer}
      {:refused, reason} -> {:unread, reason}
    end
  rescue
    error -> {:unread, error}
  end
end
