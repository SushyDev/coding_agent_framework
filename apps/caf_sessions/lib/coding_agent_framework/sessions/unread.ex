defmodule CodingAgentFramework.Sessions.Unread do
  @moduledoc """
  What a look at a running session's pane does to its `unreadable` prompt when it reads the
  screen unrecognized (F-1095, `model/tla/Inlet.tla`'s LookUnread). A pure module: `Sessions`
  reads the pane, the session file and the row, and keeps what `seen/5` answers.

  A dialog that holds the turn gets its card from the screen alone, so one that `Screen` cannot
  read would wait with nobody asked. Two looks in a row open the prompt when each finds all of:

  - the screen unrecognized, by a read that succeeded;
  - the session file `waiting`, at a dialog (`waits/2`);
  - no prompt open that may be of that dialog, and no move or end of the agent under way.

  The prompt's field then has `"by" => "look"`. A look closes such a prompt once the file no longer
  waits. It never closes one that `Mailbox` asked for: that write's redraw key is spent, so no
  later write would open it again. A recognized screen closes both (`Sessions`).

      iex> alias CodingAgentFramework.Sessions.Unread
      iex> row = %{status: "running", started_at: 5}
      iex> {:keep, 1_000} = Unread.seen(row, nil, true, 1_000, 5_000)
      iex> Unread.seen(row, 1_000, true, 6_000, 5_000)
      {:open, nil}
  """

  alias CodingAgentFramework.Sessions.{Agents, Menu, Turn}

  # The file's `waitingFor` while a panel that a person opened covers the screen, `/btw`'s or the
  # exit menu. A permission dialog says `permission prompt`.
  @panel "dialog open"

  @doc """
  Whether the session file of `row` among `files` (`Registry`'s rows) waits at a dialog that holds
  the turn. Nil when no file says anything of the row's process, which decides nothing. A panel
  that a person opened is no such dialog.

      iex> file = %{pid: 7, proc_start: "Sat", alive: :live, status: "waiting", extra: %{}}
      iex> CodingAgentFramework.Sessions.Unread.waits(%{pid: 7, proc_start: "Sat"}, [file])
      true
      iex> panel = %{file | extra: %{"waitingFor" => "dialog open"}}
      iex> CodingAgentFramework.Sessions.Unread.waits(%{pid: 7, proc_start: "Sat"}, [panel])
      false
      iex> CodingAgentFramework.Sessions.Unread.waits(%{pid: 7, proc_start: "Sat"}, [])
      nil
  """
  @spec waits(map, [map]) :: boolean | nil
  def waits(row, files) do
    file = Turn.file(row, files)

    case Turn.file_state(file) do
      :waiting -> file.extra["waitingFor"] != @panel
      :unread -> nil
      _ -> false
    end
  end

  @doc """
  What a look that read the screen of `row` unrecognized does to its prompt, and what to remember
  for the next look. `first` is when the first look in a row that found the wait was asked, or nil,
  and `asked` when this one was, both on one monotonic clock in ms. `waits` is `waits/2`'s answer.
  Two looks less than `every` ms apart count as one: a press's answer has the pane read at once,
  maybe while it is drawn.

  Answers `{:open | :close | :keep, first}`.
  """
  @spec seen(map, integer | nil, boolean | nil, integer, non_neg_integer) ::
          {:open | :close | :keep, integer | nil}
  def seen(row, first, waits, asked, every) do
    field = Agents.unreadable(row)

    cond do
      waits == nil -> {:keep, first}
      not waits and match?(%{"by" => "look"}, field) -> {:close, nil}
      not waits or field != nil or other?(row) -> {:keep, nil}
      first == nil -> {:keep, asked}
      asked - first < every -> {:keep, first}
      true -> {:open, nil}
    end
  end

  # A menu's card stays on the row while its screen is not read, and a limit has its own prompts.
  # The `Mover` names a dialog that a move waits on, and tells of it.
  defp other?(row) do
    menu = Agents.menu(row)

    (menu != nil and Menu.status(menu) != nil) or Agents.limit(row) != nil or
      Agents.moving?(row) or row[:end_asked] != nil
  end
end
