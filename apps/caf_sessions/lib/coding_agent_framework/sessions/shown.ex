defmodule CodingAgentFramework.Sessions.Shown do
  @moduledoc """
  Compares what a permission menu shows of its call's text with the text of a stored
  `PermissionRequest` (F-1014, `Menu.tla`'s Part). Pure. A menu taller than its pane shows only the
  end of the text, its question and its options.

  Only what a recorded menu shows of `Bash`, `Write` and `Edit` is compared. All else is `:unknown`.
  Nothing is guessed: a request whose text is `:unknown` may be the menu's, and is never taken as it.
  """

  alias CodingAgentFramework.Intake.MenuEnd

  @typedoc """
  What the pane shows of a menu: `rows`, the rows of the text as they are drawn, their gutter and
  line numbers among them, and `question`, its words. `rows` is empty when the pane shows no end of
  the text, so that no row of a description or a hook's reason is taken for the text's.
  """
  @type t :: %{rows: [String.t()], question: String.t()}

  # Both releases cut a long line so.
  @cut ~r/… \[\+\d+ chars\]\s*$/

  @doc """
  Whether the menu shows the end of `input`, the input of a call of `tool`: `:fits`, `:other` when it
  surely does not, or `:unknown`.

  White space does not count, so the pane's width does not either.

      iex> fits = &CodingAgentFramework.Sessions.Shown.compare/3
      iex> menu = %{rows: [" │ b 2 && ec", " │ ho 3"], question: "Do you want to proceed?"}
      iex> fits.(menu, "Bash", %{"command" => "echo 1\\nb 2 && echo 3"})
      :fits
      iex> fits.(menu, "Bash", %{"command" => "echo 4"})
      :other
      iex> fits.(menu, "mcp__a__b", %{"command" => "echo 1"})
      :unknown

  No recorded menu of a file asks to proceed, but nothing says that none ever does:

      iex> fits = &CodingAgentFramework.Sessions.Shown.compare/3
      iex> menu = %{rows: [" │ echo 3"], question: "Do you want to proceed?"}
      iex> fits.(menu, "Write", %{"file_path" => "/w/a.txt", "content" => "x"})
      :unknown
      iex> fits.(%{menu | rows: []}, "Bash", %{"command" => "echo 4"})
      :unknown

  A `Write`'s rows have line numbers, and its question names the file:

      iex> fits = &CodingAgentFramework.Sessions.Shown.compare/3
      iex> menu = %{rows: ["   9 nine", "  10 te", "     n"], question: "Do you want to create a.txt?"}
      iex> text = Enum.map_join(1..8, "\\n", &"line \#{&1}") <> "\\nnine\\nten\\n"
      iex> fits.(menu, "Write", %{"file_path" => "/w/a.txt", "content" => text})
      :fits
      iex> fits.(menu, "Write", %{"file_path" => "/w/a.txt", "content" => "nine\\nten"})
      :other
      iex> fits.(menu, "Write", %{"file_path" => "/w/b.txt", "content" => text})
      :other
      iex> fits.(menu, "Bash", %{"command" => "ls"})
      :other

  An `Edit`'s rows are a diff, which has whole lines of the file where the input may have parts of
  them. So its rows can say that it fits, and only its file's name that it does not:

      iex> fits = &CodingAgentFramework.Sessions.Shown.compare/3
      iex> menu = %{
      ...>   rows: ["  8 +let a", "  9 +let b", " 10  end"],
      ...>   question: "Do you want to make this edit to a.txt?"
      ...> }
      iex> edit = %{"file_path" => "/w/a.txt", "old_string" => "x", "new_string" => "let a\\nlet b"}
      iex> fits.(menu, "Edit", edit)
      :fits
      iex> fits.(menu, "Edit", %{edit | "new_string" => "y"})
      :unknown
      iex> fits.(menu, "Edit", %{edit | "file_path" => "/w/b.txt"})
      :other
  """
  @spec compare(t, String.t(), map) :: :fits | :other | :unknown
  def compare(shown, tool, input) do
    case {asks(shown.question), tool, input} do
      {:proceed, "Bash", %{"command" => text}} when is_binary(text) ->
        command(shown.rows, text)

      {{_, _file}, "Bash", _} ->
        :other

      {{does, file}, tool, %{"file_path" => path}} when tool in ["Write", "Edit"] ->
        if named?(file, path), do: file(does, tool, shown.rows, input), else: :other

      _ ->
        :unknown
    end
  end

  @doc """
  Whether the pane shows as much of the text's end as `Intake.MenuEnd` hashes, so that two calls
  whose ends differ can't both be the menu's.

      iex> row = " │ " <> String.duplicate("a", 79)
      iex> end? = &CodingAgentFramework.Sessions.Shown.end?/1
      iex> menu = %{rows: [row], question: "Do you want to proceed?"}
      iex> {end?.(menu), end?.(%{menu | rows: [row, " │ a"]})}
      {false, true}
      iex> end?.(%{menu | rows: [row, " │ a … [+995 chars]"]})
      false
  """
  @spec end?(t) :: boolean
  def end?(shown) do
    drawn =
      case asks(shown.question) do
        :proceed -> Enum.map(shown.rows, &ungutter/1)
        {:create, _file} -> Enum.map(shown.rows, &String.replace(&1, ~r/^\s*\d+\s/, ""))
        _ -> []
      end

    not cut?(shown.rows) and
      drawn |> Enum.map(&(&1 |> MenuEnd.squeeze() |> String.length())) |> Enum.sum() >=
        MenuEnd.letters()
  end

  defp asks(question) do
    case Regex.run(
           ~r/^Doyouwantto(proceed|create|makethiseditto)(.*)\?$/u,
           MenuEnd.squeeze(question)
         ) do
      [_, "proceed", ""] -> :proceed
      [_, "create", file] -> {:create, file}
      [_, "makethiseditto", file] -> {:edit, file}
      _ -> nil
    end
  end

  # A name that a menu may draw in another way, or cut, is not known to differ.
  defp named?(file, path) when is_binary(path) do
    name = path |> Path.basename() |> MenuEnd.plain()
    name == nil or String.contains?(file, "…") or file == name
  end

  defp named?(_file, _path), do: true

  defp file(:create, "Write", rows, %{"content" => text}) when is_binary(text),
    do: content(rows, text)

  defp file(:edit, "Edit", rows, %{"new_string" => new, "old_string" => old})
       when is_binary(new) and is_binary(old),
       do: diff(rows, new, old)

  defp file(_does, _tool, _rows, _input), do: :unknown

  defp command(rows, text) do
    drawn = rows |> Enum.map_join(&ungutter/1) |> MenuEnd.squeeze()
    text = MenuEnd.plain(text)

    cond do
      drawn == "" or text == nil or cut?(rows) -> :unknown
      String.ends_with?(ungutter(text), drawn) -> :fits
      true -> :other
    end
  end

  # The gutter's sign is left out of the text too, as a row that starts with it can't tell.
  defp ungutter(row), do: String.replace(row, "│", "")

  # The last line may have a new line at its end, which is no line. How more empty ones are drawn is
  # not recorded.
  defp content(rows, text) do
    text = String.replace_suffix(text, "\n", "")
    lines = String.split(text, "\n")
    rows = rows |> Enum.map(&MenuEnd.squeeze/1) |> Enum.reject(&(&1 == ""))

    cond do
      rows == [] or cut?(rows) or MenuEnd.plain(text) == nil or List.last(lines) == "" -> :unknown
      lines?(Enum.reverse(rows), numbered(lines)) -> :fits
      true -> :other
    end
  end

  defp numbered(lines) do
    lines
    |> Enum.with_index(1)
    |> Enum.reverse()
    |> Enum.map(fn {line, n} -> {Integer.to_string(n), MenuEnd.squeeze(line)} end)
  end

  # From the last row up: a row is the first of its line, with the line's number, or a later part.
  # The rows are told by the text, as a later part may itself begin with digits.
  defp lines?([], _lines), do: true
  defp lines?(_rows, []), do: false

  defp lines?([row | above], [{n, left} | lines]) do
    cond do
      row == n <> left ->
        lines?(above, lines)

      String.ends_with?(left, row) ->
        lines?(above, [{n, String.replace_suffix(left, row, "")} | lines])

      true ->
        false
    end
  end

  # The last lines that were added, or that were taken out when none was. The input's last line may
  # be a part of the file's, so all lines but that one count as well.
  defp diff(rows, new, old) do
    added = last_of(rows, "+")
    {lines, text} = if added == [], do: {last_of(rows, "-"), old}, else: {added, new}
    text = MenuEnd.plain(text)

    fits? = fn lines ->
      drawn = Enum.join(lines)
      drawn != "" and String.contains?(text, drawn)
    end

    if text != nil and not cut?(rows) and (fits?.(lines) or fits?.(Enum.drop(lines, -1))),
      do: :fits,
      else: :unknown
  end

  # The last lines next to each other that have `sign`, each with its later parts. Every row of a
  # line has the sign, and only its first the line's number.
  defp last_of(rows, sign) do
    rows
    |> Enum.map(&Regex.run(~r/^\s*(\d*)\s*([+-])(.*)$/u, &1))
    |> Enum.reverse()
    |> Enum.drop_while(&(not match?([_, _, ^sign, _], &1)))
    |> Enum.take_while(&match?([_, _, ^sign, _], &1))
    |> Enum.reverse()
    |> Enum.chunk_while([], &line/2, &{:cont, Enum.join(&1), []})
    |> Enum.reject(&(&1 == ""))
  end

  defp line([_, "", _, text], parts), do: {:cont, parts ++ [MenuEnd.squeeze(text)]}
  defp line([_, _n, _, text], parts), do: {:cont, Enum.join(parts), [MenuEnd.squeeze(text)]}

  defp cut?(rows), do: Enum.any?(rows, &Regex.match?(@cut, &1))
end
