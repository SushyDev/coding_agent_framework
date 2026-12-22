defmodule CodingAgentFramework.Screen.Partial do
  @moduledoc """
  The last block above a pane's box, read for the reply being written (F-751,
  `model/tla/PanePartial.tla`). Pure: it reads a capture with its escapes (`capture-pane -e`),
  since only a line's color tells a folded tool call from a reply's further line.

  `read/3` places the capture as `Screen.read/2` does, then reads up from the box, past the
  spinner or the done line, to the last block. Its answer:

  - `{:ok, %{text: text, clipped: clipped}}`: the block is a reply, its first line the release's
    mark (`partial.marks`, drawn in `partial.mark`). `text` is the reply as drawn, lines that
    Claude Code wrapped joined again. `clipped` is true when the reply's first line has
    scrolled off the screen, so `text` is only its visible lines;
  - `{:ok, :past}`: the block is no reply: a prompt's echo, a tool call, a notice, an error, a
    dialog, or a screen with no box to read up from (a logged-out one);
  - `{:ok, :none}`: nothing is drawn above the box;
  - `{:unknown, why}`: `"unrecognized"`, a screen `read/2` cannot place, or `"unknown_release"`.

  A line is wrapped when the next line's first word would not have fit in what was left of the
  width. So a real line end before a word too long for the rest of the line reads as a wrap,
  and a word wider than the pane reads with a space where it was broken.

      iex> mark = "\\e[38;5;231m⏺\\e[39m "
      iex> rule = String.duplicate("─", 20)
      iex> capture = Enum.join(["", mark <> "Two lines", "  of text.", "", rule, "❯ ", rule], "\\n")
      iex> CodingAgentFramework.Screen.Partial.read(capture, "2.1.322", 20)
      {:ok, %{text: "Two lines\\nof text.", clipped: false}}
  """

  alias CodingAgentFramework.Screen

  @type answer ::
          {:ok, %{text: String.t(), clipped: boolean}}
          | {:ok, :past | :none}
          | {:unknown, String.t()}

  @spinners ~w(· ✢ ✳ ✶ ✻ ✽ *)

  @doc "Reads `capture`, a pane `width` columns wide, as `release` draws it. See the moduledoc."
  @spec read(String.t(), String.t(), pos_integer) :: answer
  def read(capture, release, width) when is_binary(capture) and width > 0 do
    case Screen.read(capture, release) do
      {:ok, %{state: state}} when state in [:idle, :running] ->
        {:ok, reading} = Screen.reading(release)
        lines = capture |> String.split("\n") |> Enum.map(&styled/1)
        block(lines, reading, width)

      {:ok, _other} ->
        {:ok, :past}

      {:unknown, {:unrecognized, _}} ->
        {:unknown, "unrecognized"}

      {:refused, {:unknown_release, _}} ->
        {:unknown, "unknown_release"}
    end
  end

  # The box is the last two rules; the block ends above the spinner or the done line over it.
  defp block(lines, reading, width) do
    rules = for {%{text: t}, i} <- Enum.with_index(lines), t =~ ~r/\A─{8,}\z/u, do: i

    case Enum.take(rules, -2) do
      [top, _bottom] ->
        above = lines |> Enum.take(top) |> Enum.reverse() |> past_status(reading)
        walk(above, [], reading, width)

      _ ->
        {:ok, :past}
    end
  end

  # Lines from the box up, past what is drawn under the block: blanks, a tip under the spinner
  # (`  ⎿  Tip: …`), a line drawn at the right (`◐ medium · /effort`), and the spinner or the
  # done line above them.
  defp past_status(up, reading) do
    case Enum.drop_while(up, &under?/1) do
      [line | more] ->
        if status?(line, reading), do: Enum.drop_while(more, &blank?/1), else: [line | more]

      [] ->
        []
    end
  end

  defp under?(%{text: text} = line),
    do: blank?(line) or text =~ ~r/\A  ⎿/u or text =~ ~r/\A {12}/u

  defp status?(%{text: text}, reading) do
    String.starts_with?(text, Enum.map(@spinners, &(&1 <> " "))) and
      (text =~ reading.done or text =~ reading.activity.spinner)
  end

  # Up through the block's further lines and blanks to its first line. `kept` is in screen
  # order.
  defp walk([], [], _reading, _width), do: {:ok, :none}

  defp walk([], kept, _reading, width),
    do: {:ok, %{text: unwrap(kept, width), clipped: true}}

  defp walk([line | up], kept, reading, width) do
    cond do
      blank?(line) -> walk(up, [line | kept], reading, width)
      further?(line, reading) -> walk(up, [line | kept], reading, width)
      mark?(line, reading) -> {:ok, %{text: unwrap([line | kept], width), clipped: false}}
      true -> {:ok, :past}
    end
  end

  defp blank?(%{text: text}), do: String.trim(text) == ""

  defp mark?(%{text: text, fg: fg}, %{partial: p}),
    do: fg == p.mark and Enum.any?(p.marks, &String.starts_with?(text, &1 <> " "))

  defp further?(%{text: "  " <> rest, fg: fg}, %{partial: p}),
    do: fg != p.tool and not String.starts_with?(rest, "⎿")

  defp further?(_line, _reading), do: false

  # Each line without its two columns (a mark and a space, or an indent), joined: a blank line
  # is a paragraph's end, and a line Claude Code wrapped joins the next with a space.
  defp unwrap(lines, width) do
    lines = Enum.drop_while(Enum.reverse(lines), &blank?/1) |> Enum.reverse()

    lines
    |> Enum.chunk_every(2, 1)
    |> Enum.map_join(fn
      [line, next] -> body(line) <> if(wrapped?(line, next, width), do: " ", else: "\n")
      [line] -> body(line)
    end)
  end

  defp body(%{text: text} = line),
    do: if(blank?(line), do: "", else: String.slice(text, 2..-1//1))

  defp wrapped?(line, next, width) do
    case String.split(body(next), " ", parts: 2) do
      [word | _] when word != "" ->
        not blank?(line) and String.length(line.text) + 1 + String.length(word) > width

      _ ->
        false
    end
  end

  # A line's text without its escapes, its trailing spaces dropped, and the 256-color
  # foreground of its first character that is not a space (nil for the default).
  @escape ~r{\e\[[0-?]*[ -/]*[@-~]|\e\][^\a\e]*(?:\a|\e\\)}

  defp styled(line) do
    {text, fg} =
      @escape
      |> Regex.split(line, include_captures: true)
      |> Enum.reduce({"", {nil, :unset}}, fn piece, {text, {now, first}} ->
        cond do
          String.starts_with?(piece, "\e[") and String.ends_with?(piece, "m") ->
            {text, {sgr(piece, now), first}}

          String.starts_with?(piece, "\e") ->
            {text, {now, first}}

          first == :unset and String.trim(piece) != "" ->
            {text <> piece, {now, now}}

          true ->
            {text <> piece, {now, first}}
        end
      end)
      |> then(fn {text, {_now, first}} -> {text, first} end)

    %{text: String.trim_trailing(text), fg: if(fg == :unset, do: nil, else: fg)}
  end

  defp sgr(code, now) do
    code
    |> String.slice(2..-2//1)
    |> String.split(";")
    |> colors(now)
  end

  defp colors(["38", "5", n | rest], _now), do: colors(rest, String.to_integer(n))
  defp colors(["38", "2", _, _, _ | rest], _now), do: colors(rest, :rgb)
  # A background's or an underline's color: its own numbers are no foreground codes.
  defp colors([code, "5", _ | rest], now) when code in ["48", "58"], do: colors(rest, now)
  defp colors([code, "2", _, _, _ | rest], now) when code in ["48", "58"], do: colors(rest, now)
  defp colors([code | rest], _now) when code in ["", "0", "39"], do: colors(rest, nil)
  defp colors([_code | rest], now), do: colors(rest, now)
  defp colors([], now), do: now
end
