defmodule CodingAgentFramework.Sessions.Menu do
  @moduledoc """
  A numbered menu on a running interactive session's screen (F-198; `docs/design.md`,
  "Prompts"; `model/tla/Menu.tla`): what the agent row's `menu` column keeps of the menu its
  pane shows, read by `Screen` as kind `:menu`, and of the one answer to it. A pure module, so
  `Sessions`, which writes the column, and `Prompts`, which shows it as a `dialog` prompt, read
  one shape.

  The field is a map with string keys, as JSON gives it back: `start` (the row's `started_at`
  when it was read, so a later start never shows it), `at` (wall-clock ms of the read that
  found it: the prompt's key), `title`, `detail`, `count` (`"1 of 2"`, drawn for calls
  that run side by side, or nil), `options` (the labels, in order) and `selected` (the label
  the marker is on, as last read), and once answered `label` (an option's label, or `esc`), `by`, `act` (its row in `Acts`) and `mark`: `pressing` while its press is
  under way, then `sent` or `unknown`. An unknown press whose Enter never went keeps `keys:
  "marker"`, and may be answered again while the pane shows that menu with the marker on its
  first option (F-681, `again/2`); its press, while under way, keeps the unknown answer it
  follows in `after`. A menu is one menu by its title, detail, options and count, as read:
  a permission menu's detail alone may name its call (F-997), and the count alone tells equal
  calls that run side by side apart (F-1011). A resized pane wraps the detail
  anew, so its menu is a new one. A field with no `detail` is no menu shown. No key goes after
  an Enter or Escape of its press, and a restart makes a `pressing` one `unknown`.

      iex> alias CodingAgentFramework.Sessions.Menu
      iex> screen = %{state: :dialog, kind: :menu, title: "Pick one", detail: [],
      ...>   options: ["Yes", "No"], selected: "Yes"}
      iex> {:write, field} = Menu.seen(nil, screen, 7, 100)
      iex> {field["at"], Menu.choices(field), Menu.status(field)}
      {100, ["Yes", "No", "esc"], "open"}
      iex> Menu.seen(field, screen, 7, 200)
      :same
      iex> Menu.check(field, 100, "No")
      :ok
      iex> Menu.check(field, 99, "No")
      {:refused, :settled}
  """

  @doc "The field the row's `menu` column holds, or nil."
  @spec of(map | nil) :: map | nil
  def of(%{menu: text}) when is_binary(text) do
    case JSON.decode(text) do
      {:ok, %{"at" => at} = field} when is_integer(at) -> field
      _ -> nil
    end
  end

  def of(_), do: nil

  @doc """
  What a read of the pane makes of the row's field (`Menu.tla`'s Read), for a row of start
  `start` read at `now`: `{:write, field}` for a menu that is another than the field's (by its
  title, detail, options and count) or after the field's was sent, or the field's with the marker
  moved; `{:write, nil}` for a screen with no menu; `:same` when nothing changes. A field whose
  press is under way is not read: its press reads the pane itself.
  """
  @spec seen(map | nil, map, integer, integer) :: {:write, map | nil} | :same
  def seen(%{"mark" => "pressing"}, _screen, _start, _now), do: :same

  def seen(field, %{state: :dialog, kind: :menu} = screen, start, now) do
    cond do
      field == nil or field["mark"] == "sent" or not same?(field, screen) ->
        {:write, fresh(screen, start, now)}

      field["selected"] != screen.selected ->
        {:write, Map.put(field, "selected", screen.selected)}

      true ->
        :same
    end
  end

  def seen(nil, _screen, _start, _now), do: :same
  def seen(_field, _screen, _start, _now), do: {:write, nil}

  defp same?(field, screen) do
    field["title"] == screen.title and field["options"] == screen.options and
      field["detail"] == Map.get(screen, :detail, []) and field["count"] == screen[:count]
  end

  defp fresh(screen, start, now) do
    %{
      "start" => start,
      "at" => now,
      "title" => screen.title,
      "detail" => Map.get(screen, :detail, []),
      "count" => screen[:count],
      "options" => screen.options,
      "selected" => screen.selected
    }
  end

  @doc "What an answer may be: one of the options' labels, or `esc` (Escape)."
  @spec choices(map) :: [String.t()]
  def choices(field), do: field["options"] ++ ["esc"]

  @doc """
  Whether `choice` may answer the menu read at `at` now: the field is that read's, unmarked,
  and the choice one it offers. `:again` for one it offers on a field marked `unknown`, which
  `again/2` checks against the pane read now. Refusals: `:settled` (no menu now, or another),
  `{:answered, mark}`, `{:no_option, choice}`.
  """
  @spec check(map | nil, integer, term) :: :ok | :again | {:refused, term}
  def check(field, at, choice) do
    cond do
      field == nil or field["at"] != at -> {:refused, :settled}
      field["mark"] == "unknown" and choice in choices(field) -> :again
      field["mark"] != nil -> {:refused, {:answered, field["mark"]}}
      choice not in choices(field) -> {:refused, {:no_option, choice}}
      true -> :ok
    end
  end

  @doc """
  Whether a menu whose answer settled unknown may be answered again (F-681, `Menu.tla`'s
  Again): its press went no further than the keys that move the marker (`"keys": "marker"`,
  so no Enter or Escape of it went), and `screen`, the pane read now, shows that very menu
  (title, detail, options and count) with the marker on its first option. Answers
  `{:ok, act}`, the unknown answer's act, which the answer again's claim names. Refusals: `{:answered,
  "unknown"}` when an Enter or Escape may have gone, `{:shown, screen}` for another screen or
  menu, `{:moved, label}` for the marker off the first option.

      iex> alias CodingAgentFramework.Sessions.Menu
      iex> field = %{"at" => 1, "title" => "Bash command", "detail" => ["ls"],
      ...>   "options" => ["Yes", "No"], "mark" => "unknown", "keys" => "marker", "act" => 9}
      iex> screen = %{state: :dialog, kind: :menu, title: "Bash command", detail: ["ls"],
      ...>   options: ["Yes", "No"], selected: "Yes"}
      iex> Menu.again(field, screen)
      {:ok, 9}
      iex> Menu.again(field, %{screen | selected: "No"})
      {:refused, {:moved, "No"}}
      iex> {:refused, {:shown, %{title: "Read file"}}} =
      ...>   Menu.again(field, %{screen | title: "Read file"})
      iex> Menu.again(field, %{state: :idle})
      {:refused, {:shown, %{state: :idle}}}
      iex> Menu.again(Map.delete(field, "keys"), screen)
      {:refused, {:answered, "unknown"}}
  """
  @spec again(map, map) :: {:ok, term} | {:refused, term}
  def again(%{"mark" => "unknown", "keys" => "marker"} = field, screen) do
    with true <- shown?(field, screen) or {:refused, {:shown, screen}} do
      [first | _] = field["options"]

      if screen.selected == first,
        do: {:ok, field["act"]},
        else: {:refused, {:moved, screen.selected}}
    end
  end

  def again(field, _screen), do: {:refused, {:answered, field["mark"]}}

  defp shown?(field, %{state: :dialog, kind: :menu} = screen), do: same?(field, screen)
  defp shown?(_field, _screen), do: false

  @doc """
  Which keys of an unknown press may have gone, from the `Inlet`'s answer: `"marker"` when only
  the keys that move the marker went and no Enter (`{:not_selected, reading}`, or those keys'
  write unknown), else nil: its Enter or Escape may have gone.
  """
  @spec keys(term) :: String.t() | nil
  def keys({:unknown, {:not_selected, _}}), do: "marker"
  def keys({:unknown, {:keys, _}}), do: "marker"
  def keys(_answer), do: nil

  @doc """
  The field with its answer marked `mark`, with `fields` (`label`, `by`, `act`, and for an
  answer again `after`, the unknown answer it follows). A refusal (`nil`) takes the mark back;
  an answer again's refusal goes back to the unknown it answered (`Menu.tla`'s Pressed).
  """
  @spec mark(map, String.t() | nil, map) :: map
  def mark(%{"after" => prior} = field, nil, _fields),
    do: field |> Map.drop(~w(after)) |> Map.merge(prior) |> Map.put("mark", "unknown")

  def mark(field, nil, _fields), do: Map.drop(field, ~w(mark label by act keys))

  def mark(field, mark, fields),
    do: field |> Map.drop(~w(keys after)) |> Map.merge(fields) |> Map.put("mark", mark)

  @doc """
  The field a restart finds (`Menu.tla`'s Recover): a press marked `pressing` may have gone,
  so it is `unknown`, never pressed again. Nil when nothing changes.

      iex> CodingAgentFramework.Sessions.Menu.after_restart(%{"at" => 1, "mark" => "pressing"})
      %{"at" => 1, "mark" => "unknown"}
  """
  @spec after_restart(map | nil) :: map | nil
  def after_restart(%{"mark" => "pressing"} = field),
    do: field |> Map.delete("after") |> Map.put("mark", "unknown")

  def after_restart(_), do: nil

  @doc """
  The prompt's status for the field: `open` while no answer is marked, `answering` while its
  press is under way, `unknown` when its outcome is not known (a person answers it at the
  viewer), and nil once it was sent.
  """
  @spec status(map) :: String.t() | nil
  def status(%{"mark" => "pressing"}), do: "answering"
  def status(%{"mark" => "unknown"}), do: "unknown"
  def status(%{"mark" => "sent"}), do: nil
  def status(_), do: "open"

  @doc """
  The text a person reads for the menu: its title, its count and the lines under it.

      iex> field = %{"title" => "Bash command", "count" => "1 of 2", "detail" => ["ls"]}
      iex> CodingAgentFramework.Sessions.Menu.text(field)
      "Bash command (1 of 2) ls"

  Two menus also say what a refusal does to the turn, since their own lines do not (F-1007):
  the dialog whose one option is "Stay in auto mode", and the menu of "No" and "Yes" for a main
  agent's own call. A subagent's names its agent in the title ("Bash command · from the x
  agent"), and its No refuses the call only, so it says nothing more. Nor does a title cut short:

      iex> field = %{"title" => "Auto mode can't check", "options" => ["Stay in auto mode"]}
      iex> CodingAgentFramework.Sessions.Menu.text(field)
      "Auto mode can't check Here, esc refuses the waiting call and ends the turn."
      iex> field = %{"title" => "Bash command", "options" => ["No", "Yes"]}
      iex> CodingAgentFramework.Sessions.Menu.text(field)
      "Bash command Here, No and esc refuse the call and end the turn."
      iex> field = %{field | "title" => "Bash command · from the x agent"}
      iex> CodingAgentFramework.Sessions.Menu.text(field)
      "Bash command · from the x agent"
  """
  @spec text(map) :: String.t()
  def text(field) do
    count = if field["count"], do: ["(#{field["count"]})"], else: []
    Enum.join([field["title"] | count] ++ (field["detail"] || []) ++ refusing(field), " ")
  end

  defp refusing(%{"options" => ["Stay in auto mode"]}),
    do: ["Here, esc refuses the waiting call and ends the turn."]

  defp refusing(%{"options" => ["No", "Yes"], "title" => title}) do
    if String.contains?(title, [" · ", "…"]),
      do: [],
      else: ["Here, No and esc refuse the call and end the turn."]
  end

  defp refusing(_field), do: []
end
