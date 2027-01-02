defmodule CodingAgentFramework.Sessions.Turn do
  @moduledoc """
  A session's turn state, one function per kind of session, from the evidence its caller read
  (`docs/design.md`, "A session's life"). A pure module: it reads nothing itself, so `Mailbox`,
  the `Tracker` and `Sessions` judge one turn by one rule, each over what it has read.

  - **A headless session** (`headless/2`): `Stream`'s fold of its event log. The log is written
    in order and a `result` closes a turn, so one read of the fold decides. A background command
    of its own that still runs (the fold's `tasks`) keeps it `:running` after its `result`: the
    command's end wakes it (F-171).
  - **An interactive session** (`interactive/4`): its session file's `status`, as `Registry`
    reads it and `behind/3` takes it beside the row, and whether `Intake` holds its waiter (`Intake.waiter?/4`). The file alone is one
    read, and one read is never the only sign that a turn has ended when it decides a write
    (F-113's new-2): only the two together are `:ended`. The file alone that reads idle is
    `:idle`, which a write must check again by a second reading of its own (R8's box check).

  The states:

  - `:ended`: the turn has ended, by evidence enough to decide a write into the session;
  - `:idle`: an interactive session's file reads idle, and nothing else says so;
  - `:background`: an interactive session's turn has ended with a background command it started
    still running (the file's `shell`, F-406). Claude Code takes a typed line then as at `idle`,
    so `Mailbox`'s typed write reads it as `:idle` (`Mailbox.Transport.Typed.turn/2`), and with
    a waiter held it is `:ended`. A stop or a move never reads this state: `Sessions`' SIGTERM
    waits for the file's own `idle` (F-142), since it would end the command;
  - `:running`: a turn runs;
  - `:waiting`: a turn waits on a person (a held `can_use_tool` request, the file's `waiting`);
  - `:ending`: a headless session's `end_session` was written;
  - `:gone`: the process the evidence names is gone;
  - `:dialog`: an interactive session's row waits on a dialog its pane shows (`status`
    `dialog`, F-140): a person or the app answers it, and it is never idle (F-180);
  - `:limited`: the row's last turn ended at a usage limit (`Sessions.Agents.limit/1`, F-185):
    never idle, never stuck and never an ended turn, until a turn of it runs after the limit
    and the row says so. `Mailbox` reads its turn as for any row once the limit's reset passed
    (`Sessions.Agents.held?/2`), so the word to go on goes into an ended turn;
  - `:logged_out`: a headless session's last `result` reads the account's login lost
    (`Stream.Fold.logged_out/1`, F-570): its turn ended, but nothing may be written into it, as
    a screen that reads logged out takes nothing typed (`Login.tla`'s `Type`);
  - `:not_running`: the agent row is not `running`, so no turn is read;
  - `:unread`: nothing read names the session's process yet.

      iex> alias CodingAgentFramework.Sessions.Turn
      iex> row = %{status: "running", role: "parent", pid: 7, proc_start: "Tue Nov 17 09:00:00 2026"}
      iex> files = [%{pid: 7, proc_start: "Tue Nov 17  09:00:00 2026", alive: :live, status: "idle"}]
      iex> Turn.interactive(row, files, true, 1_795_000_000_000)
      :ended
      iex> Turn.interactive(row, files, false, 1_795_000_000_000)
      :idle
      iex> Turn.headless(%{status: "running", role: "delegate"}, %{idle: false, gone: false})
      :running
  """

  alias CodingAgentFramework.Holder
  alias CodingAgentFramework.Sessions.Agents
  alias CodingAgentFramework.Stream.Fold

  @type t ::
          :ended
          | :idle
          | :background
          | :running
          | :waiting
          | :ending
          | :gone
          | :dialog
          | :limited
          | :logged_out
          | :not_running
          | :unread

  @doc """
  The turn state of `row` by its kind: `headless/2` with `evidence.fold` for a headless
  session, `interactive/4` with `evidence.files`, `evidence.waiter` and `evidence.now` for the
  others.
  """
  @spec of(map, map) :: t
  def of(row, evidence) do
    if Agents.headless?(row) do
      headless(row, evidence[:fold])
    else
      waiter = Map.get(evidence, :waiter, :unread)
      interactive(row, evidence[:files] || [], waiter, Map.fetch!(evidence, :now))
    end
  end

  @doc """
  A headless session's turn: `:not_running` unless its row is `running`, `:limited` while it
  is; then `stream/1` of its `Stream` fold (nil when `Stream` follows none).
  """
  @spec headless(map, map | nil) :: t
  def headless(row, fold) do
    cond do
      not Agents.running?(row) -> :not_running
      Agents.limit(row) -> :limited
      true -> stream(fold)
    end
  end

  @doc """
  What a `Stream` fold alone says of the turn, whatever the row: `:unread` with no fold,
  `:gone`, `:ending`, `:logged_out` once the last `result` reads the login lost, `:ended` once
  the turn's `result` was read and no background command of its own runs, `:waiting` while a
  `can_use_tool` request is held, else `:running`. A fold as the `Tracker`'s view holds it is
  read the same way.

      iex> CodingAgentFramework.Sessions.Turn.stream(%{idle: true, gone: false, ending: false})
      :ended
      iex> lost = %{error: "authentication_failed", text: "Not logged in · Please run /login"}
      iex> CodingAgentFramework.Sessions.Turn.stream(%{idle: true, last_result: lost})
      :logged_out
      iex> CodingAgentFramework.Sessions.Turn.stream(%{idle: true, tasks: %{"b1" => %{}}})
      :running
  """
  @spec stream(map | nil) :: t
  def stream(nil), do: :unread

  def stream(%{} = fold) do
    cond do
      fold[:gone] == true -> :gone
      fold[:ending] == true -> :ending
      Fold.logged_out(fold[:last_result]) != nil -> :logged_out
      fold[:idle] == true and Enum.empty?(fold[:tasks] || %{}) -> :ended
      held?(fold[:requests]) -> :waiting
      true -> :running
    end
  end

  @doc """
  Why a headless session's last turn lost its login (F-589): `"expired"` or `"logged_out"` when
  its fold's last `result` reads the line, as `stream/1` reads `:logged_out`, whatever the row's
  status; else nil. So a reader still sees why a delegate ended once its row did.

      iex> lost = %{error: "authentication_failed", text: "Login expired · Please run /login"}
      iex> CodingAgentFramework.Sessions.Turn.lost_login(%{gone: true, last_result: lost})
      "expired"
      iex> CodingAgentFramework.Sessions.Turn.lost_login(nil)
      nil
  """
  @spec lost_login(map | nil) :: String.t() | nil
  def lost_login(%{} = fold) do
    case Fold.logged_out(fold[:last_result]) do
      nil -> nil
      reason -> Atom.to_string(reason)
    end
  end

  def lost_login(_fold), do: nil

  defp held?(%{} = requests), do: Enum.any?(requests, &match?({_, %{state: :held}}, &1))
  defp held?(_), do: false

  @doc """
  An interactive session's turn: `:dialog` while its row waits on a dialog, `:not_running` for
  any other row that is not `running`, `:limited` while it is; then its session file among `files`
  (`file/2`, as `behind/3` takes it at `now`, wall-clock ms) and `waiter`, `true` when `Intake` holds the session's waiter,
  `false` when it does not, `:unread` when it was not read. Only a file that reads idle, or
  `shell` (`:background`), with a waiter held is `:ended`; a waiter held while the file reads
  busy is a turn a person's prompt started, `:running`.

      iex> CodingAgentFramework.Sessions.Turn.interactive(%{status: "dialog"}, [], false, 0)
      :dialog
  """
  @spec interactive(map, [map], boolean | :unread, integer) :: t
  def interactive(row, files, waiter, now) do
    cond do
      Agents.running?(row) and Agents.limit(row) != nil ->
        :limited

      Agents.running?(row) ->
        case file_state(behind(row, file(row, files), now)) do
          ended when ended in [:idle, :background] and waiter == true -> :ended
          state -> state
        end

      # No session file exists while a startup dialog is shown, so the row is the evidence.
      row[:status] == "dialog" ->
        :dialog

      true ->
        :not_running
    end
  end

  @doc """
  What a session file alone says of the turn: `:running` (`busy`), `:background` (`shell`: the
  turn ended and a background command of it still runs, measured on Claude Code 2.1.322),
  `:waiting`, `:idle`, `:gone` for a file whose process is not live, `:unread` with no file or
  a status this build does not know (the field is not documented, and is checked per release).
  `:waiting` may be the framework's own side question: a caller that has the agent's row takes
  the file through `behind/3` first.

  Who reads `:background` how (F-406): `Mailbox`'s delivery as an ended turn, since Claude Code
  takes a typed line then (`Delivery.tla`'s `Ended`, `IntoShell`); the `Tracker` shows it as
  `working`; `Delegates`' read of an interactive delegate's turn end as not ended, as before
  (its report's turn is closed by the transcript's turn-end line whatever runs, F-269).
  The stop and the move do not read this function: `Sessions.stop/3` sends its SIGTERM only on
  the file's own `idle` and refuses `shell` as `{:not_idle, "shell"}`, so a background command
  is never ended by it (F-142, `Move.tla`'s `NothingLost`).

      iex> alias CodingAgentFramework.Sessions.Turn
      iex> Turn.file_state(%{alive: :live, status: "shell"})
      :background
      iex> Turn.file_state(%{alive: :live, status: "busy"})
      :running
  """
  @spec file_state(map | nil) :: t
  def file_state(%{alive: :live, status: "busy"}), do: :running
  def file_state(%{alive: :live, status: "shell"}), do: :background
  def file_state(%{alive: :live, status: "waiting"}), do: :waiting
  def file_state(%{alive: :live, status: "idle"}), do: :idle
  def file_state(%{alive: alive}) when alive in [:gone, :replaced], do: :gone
  def file_state(_), do: :unread

  @doc """
  Whether `file` says that a panel or dialog is open over the session (`waitingFor` `dialog open`):
  a side question's, the exit menu's. A turn's permission prompt says `permission prompt`.

      iex> file = %{status: "waiting", extra: %{"waitingFor" => "dialog open"}}
      iex> CodingAgentFramework.Sessions.Turn.panel?(file)
      true
      iex> CodingAgentFramework.Sessions.Turn.panel?(%{file | extra: nil})
      false
  """
  @spec panel?(map | nil) :: boolean
  def panel?(%{status: "waiting", extra: %{"waitingFor" => "dialog open"}}), do: true
  def panel?(_file), do: false

  @doc """
  `row`'s session file `file` as it reads behind the framework's own side question at `now` (F-1105,
  `model/tla/Aside.tla`'s Ours): with the status it had before the panel opened. Any other file is
  answered as it is, and so is one that waits at anything but an open panel, or that was written
  before the row's `aside`: that dialog is a person's to answer.

      iex> alias CodingAgentFramework.Sessions.Turn
      iex> row = %{started_at: 5, aside: ~s({"start":5,"status":"shell","at":10,"until":20})}
      iex> open = %{"waitingFor" => "dialog open"}
      iex> file = %{alive: :live, status: "waiting", status_updated_at: 12, extra: open}
      iex> Turn.file_state(Turn.behind(row, file, 15))
      :background
      iex> Turn.file_state(Turn.behind(row, file, 20))
      :waiting
  """
  @spec behind(map, map | nil, integer) :: map | nil
  def behind(row, file, now) do
    with true <- panel?(file),
         %{"status" => status, "at" => at} <- Agents.aside(row, now),
         written when is_integer(written) and written >= at <- file[:status_updated_at] do
      %{file | status: status}
    else
      _ -> file
    end
  end

  @doc """
  The session file among `files` (`Registry`'s rows) that names `row`'s process: its pid and
  its start time, compared with spaces made single. Nil when none does.
  """
  @spec file(map, [map]) :: map | nil
  def file(%{pid: pid} = row, files) when is_integer(pid) do
    own = process(row)
    Enum.find(files, &(&1[:pid] == pid and process(&1) == own))
  end

  def file(_row, _files), do: nil

  @doc """
  The process an agent's row or a session file names, as `file/2` compares it: its pid and its
  start time with spaces made single, `""` for none. Nil with no pid.

      iex> CodingAgentFramework.Sessions.Turn.process(%{pid: 7, proc_start: "Sat Nov  1"})
      {7, "Sat Nov 1"}
      iex> CodingAgentFramework.Sessions.Turn.process(%{pid: nil})
      nil
  """
  @spec process(map) :: {integer, String.t()} | nil
  def process(%{pid: pid} = row) when is_integer(pid) do
    start = Map.get(row, :proc_start)
    {pid, if(is_binary(start), do: Holder.Process.normal(start), else: "")}
  end

  def process(_row), do: nil
end
