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
  the marker is on, as last read), and once answered `label` (an option's label, or `esc`), `by`,
  `act` (its row in `Acts`) and `mark`: `pressing` while its press is under way, then `sent` or
  `unknown`. An unknown press whose Enter never went keeps `keys: "marker"`, and may be answered
  again while the pane shows that menu with the marker on its first option (F-681, `again/2`); its
  press, while under way, keeps the unknown answer it follows in `after`. `withheld` is there when
  Claude Code says that it does not show all of the call's text (F-1014): `all` when it shows none
  of it, `part` when it cut a line. Such a menu takes no Yes (`choices/1`, `check/3`). `maybe` is
  a text that may go on: it takes every option. `place` is where its read stands among `Intake`'s
  rows (`place/1`), so a call posted since can tell that an equal menu is another call's (F-1011,
  `Sessions.Calls`).
  A menu is one menu by its title, detail, options and count, as read:
  a permission menu's detail alone may name its call (F-997), and the count alone tells equal
  calls that run side by side apart (F-1011). A resized pane wraps the detail
  anew, so its menu is a new one. A field with no `detail` is no menu shown. No key goes after
  an Enter or Escape of its press, and a restart makes a `pressing` one `unknown`.

      iex> alias CodingAgentFramework.Sessions.Menu
      iex> screen = %{state: :dialog, kind: :menu, title: "Pick one", detail: [],
      ...>   options: ["Yes", "No"], selected: "Yes", calls: %{place: {4, 5}, another: false}}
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

  # What follows on a card whose text is withheld (F-1014).
  @no_yes "so no Yes is taken here: nobody can read all that it would allow. " <>
            "Answer No or esc here, or answer at the agent's terminal."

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

  A menu's screen carries `calls`, what the look read of `Intake`'s rows (F-1011): `%{place:
  place, another: another?}`, or `{:unread, reason}`, which leaves the field as it is until the
  next look. With `another` true the menu is a new one, though it reads the same.

  While the box under the menu holds a person's text (F-1025), the field stays, with
  `"text_in_box" => true` and the option marked before.
  """
  @spec seen(map | nil, map, integer, integer) :: {:write, map | nil} | :same
  def seen(%{"mark" => "pressing"}, _screen, _start, _now), do: :same

  def seen(field, %{state: :dialog, kind: :menu} = screen, start, now) do
    cond do
      match?({:unread, _}, screen.calls) ->
        :same

      field == nil or field["mark"] == "sent" or not same?(field, screen) or
        screen.calls.another or unplaced?(field) ->
        {:write, fresh(screen, start, now)}

      again = read_again(field, screen) ->
        {:write, again}

      true ->
        :same
    end
  end

  def seen(nil, _screen, _start, _now), do: :same
  def seen(_field, _screen, _start, _now), do: {:write, nil}

  # The field with what this read of the same menu changes, or nil for nothing. `withheld` stays
  # once read, since a release may draw its hint only with the marker on some options (F-1014). A
  # menu with text in its box marks no option, so the one read before stays (F-1025).
  defp read_again(field, screen) do
    again =
      field
      |> Map.put("selected", screen.selected || field["selected"])
      |> Map.delete("text_in_box")
      |> Map.merge(withheld(screen))
      |> Map.merge(text_in_box(screen))

    if again != field, do: again
  end

  defp text_in_box(%{text_in_box: true}), do: %{"text_in_box" => true}
  defp text_in_box(_screen), do: %{}

  defp withheld(%{withheld: how}), do: %{"withheld" => Atom.to_string(how)}
  defp withheld(_screen), do: %{}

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
      "selected" => screen.selected,
      "place" => Tuple.to_list(screen.calls.place)
    }
    |> Map.merge(withheld(screen))
    |> Map.merge(text_in_box(screen))
  end

  # A field written before its place was kept, and not answered: no menu shown.
  defp unplaced?(field), do: field["mark"] == nil and place(field) == nil

  @doc """
  The field's place among `Intake`'s rows, as `Sessions.Calls.another/4` takes it, or nil for a
  field written before it was kept.

      iex> CodingAgentFramework.Sessions.Menu.place(%{"at" => 1, "place" => [4, 5]})
      {4, 5}
      iex> CodingAgentFramework.Sessions.Menu.place(%{"at" => 1})
      nil
  """
  @spec place(map | nil) :: {integer, integer} | nil
  def place(%{"place" => [from, read]}), do: {from, read}
  def place(_field), do: nil

  @doc """
  What an answer may be: one of the options' labels, or `esc` (Escape). A menu whose text Claude
  Code withholds takes only its No and `esc`: nobody allows what they can't read (F-1014).

      iex> field = %{"options" => ["Yes", "Yes, and don't ask again", "No"], "withheld" => "all"}
      iex> CodingAgentFramework.Sessions.Menu.choices(field)
      ["No", "esc"]
  """
  @spec choices(map) :: [String.t()]
  def choices(%{"withheld" => how} = field) when how in ["all", "part"],
    do: Enum.filter(field["options"], &(&1 == "No" or String.starts_with?(&1, "No,"))) ++ ["esc"]

  def choices(field), do: field["options"] ++ ["esc"]

  @doc """
  Why `choice`, an option of the menu, is not taken: `{:withheld, words}` with the words of its
  card, or nil when it is taken or is no option of it.

      iex> field = %{"options" => ["Yes", "No"], "withheld" => "part"}
      iex> {:withheld, "Claude Code shows only the first part" <> _} =
      ...>   CodingAgentFramework.Sessions.Menu.not_taken(field, "Yes")
      iex> CodingAgentFramework.Sessions.Menu.not_taken(field, "No")
      nil
  """
  @spec not_taken(map, term) :: {:withheld, String.t()} | nil
  def not_taken(%{"withheld" => how} = field, choice) do
    if choice in field["options"] and choice not in choices(field), do: {:withheld, words(how)}
  end

  def not_taken(_field, _choice), do: nil

  @doc """
  The options of the menu that no answer may be, each with the words that say why (F-1014); empty
  for a menu that shows all.

      iex> field = %{"options" => ["Yes", "No"], "withheld" => "all"}
      iex> field |> CodingAgentFramework.Sessions.Menu.refuses() |> Map.keys()
      ["Yes"]
  """
  @spec refuses(map) :: %{String.t() => String.t()}
  def refuses(field) do
    for label <- field["options"],
        {:withheld, why} <- [not_taken(field, label)],
        into: %{},
        do: {label, why}
  end

  defp words("all"), do: "Claude Code shows none of this text, #{@no_yes}"
  defp words("maybe"), do: "The end of this text may not be shown."
  defp words("part"), do: "Claude Code shows only the first part of this text, #{@no_yes}"

  @doc """
  Whether `choice` may answer the menu read at `at` now: the field is that read's, unmarked,
  and the choice one it offers. `:again` for one it offers on a field marked `unknown`, which
  `again/2` checks against the pane read now. Refusals: `:settled` (no menu now, or another),
  `{:withheld, words}` (`not_taken/2`), `{:answered, mark}`, `{:no_option, choice}`.
  """
  @spec check(map | nil, integer, term) :: :ok | :again | {:refused, term}
  def check(field, at, choice) do
    cond do
      field == nil or field["at"] != at or unplaced?(field) -> {:refused, :settled}
      why = not_taken(field, choice) -> {:refused, why}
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
  menu, `{:moved, label}` for the marker off the first option, `:text_in_box` for a menu that takes
  no key while its box holds a person's text (F-1025).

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

      cond do
        screen[:text_in_box] -> {:refused, :text_in_box}
        screen.selected == first -> {:ok, field["act"]}
        true -> {:refused, {:moved, screen.selected}}
      end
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

  One whose text is withheld says so, and why it takes no Yes (F-1014).
  """
  @spec text(map) :: String.t()
  def text(field) do
    count = if field["count"], do: ["(#{field["count"]})"], else: []

    Enum.join(
      [field["title"] | count] ++ (field["detail"] || []) ++ refusing(field) ++ withholding(field),
      " "
    )
  end

  defp refusing(%{"options" => ["Stay in auto mode"]}),
    do: ["Here, esc refuses the waiting call and ends the turn."]

  defp refusing(%{"options" => ["No", "Yes"], "title" => title}) do
    if String.contains?(title, [" · ", "…"]),
      do: [],
      else: ["Here, No and esc refuse the call and end the turn."]
  end

  defp refusing(_field), do: []

  defp withholding(%{"withheld" => how}), do: [words(how)]
  defp withholding(_field), do: []
end
