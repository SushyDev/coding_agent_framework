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

  A menu taller than its pane (F-1014, `Screen`'s kind `:cut_menu`) has its question as `title`, the
  rows that stand as `detail`, and `cut`: `calls`, every call that may be the menu's
  (`Sessions.Fit`), `fits`, those of them with a stored text that shows those rows, and, when one
  call alone may be it, `request`, its stored request's row, and `whole`, that request's text. Else
  `why` says why there is no text, and no Yes is taken. Its rows don't say whose menu it is, so its
  calls do: `seen/4` keeps the card by them, and `still/4` checks a press by them. `over` has the
  calls that a No of the framework's refused. It outlives its card, since no row may say so yet, and loses
  a call at the look that finds it ended or no longer stored (`Sessions.Calls.fit/5`).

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

  # The longest text a card has. The row is read whole by each reader of the agents.
  @longest 65_536
  @codes "hidden characters written as their codes:"
  @whole "Its whole input, #{@codes}"
  @start "The start of it, #{@codes}"
  @rest "The rest of it, #{@codes}"

  # What a person can't see, or what changes how the text around it is seen: control, format and
  # bidirectional characters, marks, spaces other than " ", and the letters that are drawn blank.
  @hidden ~r/[^\P{C}\n\t]|[^\P{Z} ]|\p{M}|[\x{115F}\x{1160}\x{2800}\x{3164}\x{FFA0}]/u

  alias CodingAgentFramework.Sessions.Fit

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
        {:write, screen |> fresh(start, now) |> refused(over(field))}

      again = read_again(field, screen) ->
        {:write, again}

      true ->
        :same
    end
  end

  def seen(_field, %{kind: :cut_menu, calls: {:unread, _}}, _start, _now), do: :same

  # `Menu.tla`'s SeenTall: the card stays while every call whose text it showed still fits and no
  # other call came to fit. One whose press is unknown stays until none of its calls fits.
  def seen(field, %{state: :dialog, kind: :cut_menu} = screen, start, now) do
    cut = cut(screen.calls.fit)
    over = screen.calls.fit.over

    if field["cut"] == nil or field["mark"] == "sent" or moved?(field, cut) do
      {:write, screen |> fresh(start, now) |> Map.put("cut", cut) |> refused(over)}
    else
      next =
        field
        |> Map.merge(%{"title" => screen.title, "detail" => screen.detail, "cut" => cut})
        |> Map.merge(%{"options" => screen.options, "selected" => screen.selected})
        |> Map.merge(withheld(screen))
        |> Map.delete("over")
        |> refused(over)

      if next == field, do: :same, else: {:write, next}
    end
  end

  def seen(field, _screen, _start, _now) do
    left = gone(field)
    if left == field, do: :same, else: {:write, left}
  end

  defp moved?(%{"mark" => "unknown", "cut" => old}, cut), do: apart?(old["calls"], cut["calls"])

  defp moved?(%{"cut" => old}, cut),
    do: old["fits"] -- cut["fits"] != [] or cut["calls"] -- old["calls"] != []

  defp apart?(one, other), do: one -- other == one

  defp cut(fit) do
    text =
      with {:ok, request} <- Fit.one(fit) do
        whole = whole(request.input)

        if byte_size(whole) > @longest,
          do: %{"why" => "long"},
          else: %{"request" => request.id, "whole" => whole}
      else
        why -> %{"why" => Atom.to_string(why)}
      end

    Map.merge(%{"fits" => Enum.map(fit.requests, & &1.call), "calls" => calls(fit)}, text)
  end

  # Every call that may be the menu's, as the card keeps them.
  defp calls(fit) do
    unsure = Enum.map(fit.unsure, &if(&1 == :not_read, do: "not_read", else: &1))
    Enum.uniq(Enum.map(fit.requests, & &1.call) ++ unsure)
  end

  # Every key of the input, since each may change what a Yes allows (an `Edit`'s `replace_all`). A
  # value's later lines are indented, so none can pass as a key.
  defp whole(input), do: Enum.map_join(parts(input), "\n", fn {_key, text} -> indented(text) end)

  defp parts(input) do
    first =
      Enum.filter(~w(file_path command content old_string new_string), &is_map_key(input, &1))

    Enum.map(first ++ Enum.sort(Map.keys(input) -- first), fn key ->
      value = input[key]
      {key, "#{key}: #{if is_binary(value), do: value, else: JSON.encode!(value)}"}
    end)
  end

  defp indented(text), do: text |> seeable() |> String.replace("\n", "\n  ")

  @doc """
  What the card of a held call says of its input, as a cut menu's card has it (F-1049): `:whole`, or
  `:part` when a person can't read all of it there, so that nobody may allow the call. It has every key.
  Over 65,536 bytes it leaves out whole keys, and names each. `{:cut, text}` is what another host sent of
  an input that it cut.

      iex> alias CodingAgentFramework.Sessions.Menu
      iex> Menu.input(%{"timeout" => 9, "command" => "ls"})
      {:whole, "Its whole input, hidden characters written as their codes:" <>
        "\\n\\n```\\ncommand: ls\\ntimeout: 9\\n```"}
      iex> {:part, text} = Menu.input(%{"command" => String.duplicate("a", 70_000)})
      iex> text
      "Its input is too long for this card, which leaves out \\"command\\" (70009 bytes), so nobody can allow it here."
      iex> Menu.input(nil)
      {:part, "Its input is not known, so nobody can allow it here."}
  """
  @spec input(term) :: {:whole | :part, String.t()}
  def input(input) do
    case shown(input) do
      {:whole, text} -> {:whole, text}
      {:part, why, ""} -> {:part, why}
      {:part, why, rest} -> {:part, why <> " " <> rest}
    end
  end

  # All of it, or why it is not and what is left of it to show.
  defp shown(nil), do: {:part, "Its input is not known, so nobody can allow it here.", ""}
  defp shown(input) when input == %{}, do: {:whole, "It has no input."}

  defp shown({:cut, text}) do
    {:part, "Its input was cut on its host, so nobody can allow it here.",
     @start <> block(start(seeable(text)))}
  end

  defp shown(%{} = input) do
    {shown, left, _room} = Enum.reduce(parts(input), {[], [], @longest + 1}, &fit/2)
    shown = shown |> Enum.reverse() |> Enum.join("\n")

    if left == [] do
      {:whole, @whole <> block(shown)}
    else
      why =
        "Its input is too long for this card, which leaves out #{names(Enum.reverse(left))}, so nobody can allow it here."

      {:part, why, if(shown == "", do: "", else: @rest <> block(shown))}
    end
  end

  defp shown(other), do: shown(%{"input" => other})

  @doc """
  The held calls of `calls`, `{id, input}` each, that take a deny alone, as the state of a fix names them:
  `%{withheld: %{id => why}}`, or `%{}` for none (F-1050). `why` says that a card has not all of the input.

      iex> alias CodingAgentFramework.Sessions.Menu
      iex> Menu.deny_only([{"41", %{"command" => "ls"}}])
      %{}
      iex> Menu.deny_only([{"41", nil}, {"42", %{}}])
      %{withheld: %{"41" => "Its input is not known, so nobody can allow it here."}}
  """
  @spec deny_only([{String.t(), term}]) :: %{optional(:withheld) => %{String.t() => String.t()}}
  def deny_only(calls) do
    held =
      for {id, input} <- calls, {:part, why, _rest} <- [shown(input)], into: %{}, do: {id, why}

    if held == %{}, do: %{}, else: %{withheld: held}
  end

  # The most of a cut input that a card shows, ended on a character's boundary.
  defp start(text) when byte_size(text) <= @longest, do: text

  defp start(text) do
    case :unicode.characters_to_binary(binary_part(text, 0, @longest)) do
      {:incomplete, start, _rest} -> start
      start -> start
    end
  end

  # A code is longer than its character, so a text that is too long as it came stays so.
  defp fit({key, text}, {shown, left, room}) do
    line = if byte_size(text) < room, do: indented(text)

    if line && byte_size(line) < room,
      do: {[line | shown], left, room - byte_size(line) - 1},
      else: {shown, [{key, byte_size(text)} | left], room}
  end

  # An input may have any number of keys, and a key any length.
  defp names(left) do
    {named, more} = Enum.split(left, 20)

    names =
      Enum.map_join(named, ", ", fn {key, size} ->
        "#{key |> String.slice(0, 100) |> JSON.encode!() |> seeable()} (#{size} bytes)"
      end)

    if more == [], do: names, else: "#{names} and #{length(more)} more"
  end

  @doc """
  The text with each character that a person can't see, or that changes how others are seen, written
  as its code (F-1014). What a Yes rests on is shown so. A key or a comparison takes the text itself.

      iex> CodingAgentFramework.Sessions.Menu.seeable("ls\\u200B é\\r")
      "ls\\\\u200B é\\\\u000D"
  """
  @spec seeable(String.t()) :: String.t()
  def seeable(text) do
    Regex.replace(@hidden, text, fn <<char::utf8>> ->
      code = char |> Integer.to_string(16) |> String.pad_leading(4, "0")
      if char > 0xFFFF, do: "\\u{#{code}}", else: "\\u" <> code
    end)
  end

  # In a block that a reader of Markdown shows as it is: it would else leave out a comment, say. The
  # fence is longer than any in the text.
  defp block(text) do
    ticks = for [run] <- Regex.scan(~r/`{3,}/, text), do: byte_size(run)
    fence = String.duplicate("`", Enum.max(ticks, fn -> 2 end) + 1)
    "\n\n#{fence}\n#{text}\n#{fence}"
  end

  @doc """
  The calls a No of the framework's refused, by their rows, for `Sessions.Calls.fit/5` (F-1014).

      iex> CodingAgentFramework.Sessions.Menu.over(%{"at" => 1, "over" => [7]})
      [7]
      iex> CodingAgentFramework.Sessions.Menu.over(nil)
      []
  """
  @spec over(map | nil) :: [integer]
  def over(field), do: (field || %{})["over"] || []

  @doc """
  What a press that refused this menu's call was of, once it was read as sent: `{place, call}` for
  `Sessions.Calls.refused/4`, or nil when it refused no call, or nobody knows which. `call` is the
  row of a cut menu's one call, and nil for a menu that shows all. A menu with no No among its
  options may be no call's: `esc` leaves the agent's own pickers too.

      iex> alias CodingAgentFramework.Sessions.Menu
      iex> field = %{"place" => [4, 5], "options" => ["Yes", "No"], "label" => "No"}
      iex> Menu.refused(field)
      {{4, 5}, nil}
      iex> {Menu.refused(%{field | "label" => "Yes"}), Menu.refused(%{field | "options" => ["Stay"]})}
      {nil, nil}
      iex> cut = &Map.put(field, "cut", %{"calls" => &1})
      iex> {Menu.refused(cut.([4])), Menu.refused(cut.([4, 7]))}
      {{{4, 5}, 4}, nil}
  """
  @spec refused(map) :: {{integer, integer}, integer | nil} | nil
  def refused(%{"label" => label, "options" => options} = field) do
    place = place(field)

    if place && refusal?(label) && Enum.any?(options, &refusal?/1) do
      case field["cut"] do
        nil -> {place, nil}
        %{"calls" => [call]} when is_integer(call) -> {place, call}
        _several -> nil
      end
    end
  end

  def refused(_field), do: nil

  defp refused(field, []), do: field
  defp refused(field, over), do: Map.put(field, "over", over)

  @doc """
  What is left of the field once its menu is gone: nil, or no menu shown that keeps `over/1`.

      iex> CodingAgentFramework.Sessions.Menu.gone(%{"at" => 1, "start" => 2, "title" => "a"})
      nil
      iex> CodingAgentFramework.Sessions.Menu.gone(%{"at" => 1, "start" => 2, "over" => [7]})
      %{"at" => 1, "start" => 2, "over" => [7], "mark" => "sent"}
  """
  @spec gone(map | nil) :: map | nil
  def gone(field) do
    if over(field) != [],
      do: field |> Map.take(~w(at start over)) |> Map.put("mark", "sent")
  end

  @doc """
  Whether a press of `choice` on a cut menu's card may go on, by what fits the pane read now
  (`Menu.tla`'s Fits and Left), as `Inlet.choose/5` asks it: `{:ok, false}` when it may.

  At `:press` a Yes needs the card's own request to be the one that fits, with no other call that
  may be the menu's. A No or `esc` needs a call that fits, and none the card was not read with. At
  `:left`, after the Enter, the menu is gone once none of the card's calls fits.

      iex> alias CodingAgentFramework.Sessions.Menu
      iex> field = %{"cut" => %{"calls" => [4], "fits" => [4], "request" => 5}}
      iex> one = %{requests: [%{id: 5, call: 4}], unsure: []}
      iex> two = %{one | unsure: [6]}
      iex> for fit <- [one, two], choice <- ["Yes", "No"], do: Menu.still(field, choice, :press, fit)
      [{:ok, false}, {:ok, false}, {:ok, true}, {:ok, true}]
      iex> {Menu.still(field, "Yes", :left, one), Menu.still(field, "Yes", :left, %{one | requests: []})}
      {{:ok, false}, {:ok, true}}
  """
  @spec still(map, String.t(), :press | :left, Fit.t()) :: {:ok, boolean}
  def still(%{"cut" => card}, choice, step, fit) do
    now = calls(fit)

    stands? =
      cond do
        step == :left -> not apart?(card["calls"], now)
        refusal?(choice) -> now != [] and now -- card["calls"] == []
        true -> with({:ok, one} <- Fit.one(fit), do: one.id == card["request"]) == true
      end

    {:ok, not stands?}
  end

  defp refusal?(choice), do: choice in ["No", "esc"] or String.starts_with?(choice, "No,")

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
  Code withholds takes only its No and `esc`: nobody allows what they can't read (F-1014). So does a
  cut one with no text, and with no call that may be its own it takes neither.

      iex> field = %{"options" => ["Yes", "Yes, and don't ask again", "No"], "withheld" => "all"}
      iex> CodingAgentFramework.Sessions.Menu.choices(field)
      ["No", "esc"]
  """
  @spec choices(map) :: [String.t()]
  def choices(%{"cut" => %{"calls" => []}}), do: []
  def choices(%{"withheld" => how} = field) when how in ["all", "part"], do: refusals(field)
  def choices(%{"cut" => %{"why" => _}} = field), do: refusals(field)

  def choices(field), do: field["options"] ++ ["esc"]

  defp refusals(field), do: Enum.filter(field["options"], &refusal?/1) ++ ["esc"]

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
  def not_taken(field, choice) do
    how = how(field)

    if how != nil and choice in field["options"] and choice not in choices(field),
      do: {:withheld, words(how)}
  end

  # Why a card has no text to say Yes to, or that it may not have all of it.
  defp how(%{"cut" => %{"calls" => []}}), do: "no_call"
  defp how(%{"withheld" => how}), do: how
  defp how(%{"cut" => cut}), do: cut["why"]
  defp how(_field), do: nil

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
  defp words("none"), do: "The text of its call is not known, #{@no_yes}"

  defp words("several"),
    do:
      "More than one call may be this menu's, #{@no_yes} " <>
        "A No or esc refuses one of these calls, and nobody can tell here which one."

  defp words("long"), do: "The text of its call is too long for this card, #{@no_yes}"

  defp words("no_call"),
    do: "No call is known that may be this menu's. Answer at the agent's terminal."

  defp words("part"), do: "Claude Code shows only the first part of this text, #{@no_yes}"

  @doc """
  Whether `choice` may answer the menu read at `at` now: the field is that read's, unmarked,
  and the choice one it offers. `:again` for one it offers on a field marked `unknown`, which
  `again/2` checks against the pane read now, but never for a cut menu's. Refusals: `:settled` (no menu now, or another),
  `{:withheld, words}` (`not_taken/2`), `{:answered, mark}`, `{:no_option, choice}`.
  """
  @spec check(map | nil, integer, term) :: :ok | :again | {:refused, term}
  def check(field, at, choice) do
    cond do
      field == nil or field["at"] != at or unplaced?(field) -> {:refused, :settled}
      why = not_taken(field, choice) -> {:refused, why}
      field["mark"] == "unknown" and field["cut"] == nil and choice in choices(field) -> :again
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

  def mark(field, mark, fields) do
    field = field |> Map.drop(~w(keys after)) |> Map.merge(fields) |> Map.put("mark", mark)

    # `Menu.tla`'s KeepNo: of several calls nobody knows which one the No refused.
    case field do
      %{"mark" => "sent", "cut" => %{"calls" => [call]}, "label" => label}
      when is_integer(call) ->
        if refusal?(label), do: refused(field, Enum.uniq(over(field) ++ [call])), else: field

      _ ->
        field
    end
  end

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

  A character that nobody can see, or that changes how others are seen, is written as its code
  (`seeable/1`). A host draws this text whole and as plain text, or offers no Yes.

  One whose text is withheld says so, and why it takes no Yes (F-1014). A cut menu's card has the
  stored text of its call, whole, in place of the rows that stand:

      iex> field = %{"title" => "Do you want to proceed?", "detail" => ["b"],
      ...>   "options" => ["Yes", "No"], "cut" => %{"calls" => [1], "whole" => "command: a\\nb"}}
      iex> CodingAgentFramework.Sessions.Menu.text(field)
      "Do you want to proceed? This menu is taller than its pane. The whole text of its call, " <>
        "hidden characters written as their codes:\\n\\n```\\ncommand: a\\nb\\n```"
  """
  @spec text(map) :: String.t()
  def text(%{"cut" => %{"whole" => whole}} = field) do
    Enum.join(
      [seeable(field["title"]), "This menu is taller than its pane."] ++
        withholding(field) ++
        ["The whole text of its call, hidden characters written as their codes:" <> block(whole)],
      " "
    )
  end

  def text(%{"cut" => _} = field) do
    Enum.join(
      [field["title"], "This menu is taller than its pane."] ++
        withholding(field) ++ ["It shows:\n" <> Enum.join(field["detail"], "\n")],
      " "
    )
    |> seeable()
  end

  def text(field) do
    count = if field["count"], do: ["(#{field["count"]})"], else: []

    Enum.join(
      [field["title"] | count] ++ (field["detail"] || []) ++ refusing(field) ++ withholding(field),
      " "
    )
    |> seeable()
  end

  defp refusing(%{"options" => ["Stay in auto mode"]}),
    do: ["Here, esc refuses the waiting call and ends the turn."]

  defp refusing(%{"options" => ["No", "Yes"], "title" => title}) do
    if String.contains?(title, [" · ", "…"]),
      do: [],
      else: ["Here, No and esc refuse the call and end the turn."]
  end

  defp refusing(_field), do: []

  defp withholding(field), do: if(how = how(field), do: [words(how)], else: [])
end
