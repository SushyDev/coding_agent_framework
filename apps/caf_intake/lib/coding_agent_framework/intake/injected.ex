defmodule CodingAgentFramework.Intake.Injected do
  @moduledoc """
  Finds the text a person typed in a prompt by removing every block Claude Code writes into a
  user turn itself (F-430c; `docs/design.md`, "Which prompt is a request"; read by
  `Records.Requests` and `Interventions`). A pure module.

  A block is removed only when it is the exact text of the pinned release, 2.1.322
  (`CodingAgentFramework.Intake.Injected.Release`); everything else is kept, so an operator's
  words are never lost:

  - **An envelope**: `<tag …>` to its `</tag>`, for each of the release's envelope tags
    (`task-notification`, `cross-session-message`, `system-reminder`, …). Nested envelopes go
    with the outer one. An opening with no close is kept as text.
  - **A notification's trailing text**: after `</task-notification>`, a background command's
    check-in, or its last output with the advice for a command waiting on input. A cloud
    review's findings run to the turn's end, since the release writes nothing after them.
  - **A peer's frame**: a line `Another Claude session sent a message:` (or one of its forms) at
    a line's start, directly followed by an envelope or a hand-back, with the release's guidance
    paragraph after it when it is there. A lead line followed by anything else is kept.
  - **A subagent's hand-back**: the frame line `[Subagent hand-back] …`, word for word, with the
    report's lines indented by two spaces under it and its notes indented above it. A frame line
    with no indented line under it is kept.

  Line endings are read as `\\n`. A prompt past `limit/0` bytes is taken whole as typed: the
  read stays bounded and nothing is lost.

      iex> alias CodingAgentFramework.Intake.Injected
      iex> Injected.typed("Add dark mode.")
      "Add dark mode."
      iex> Injected.typed("<task-notification>\\n<status>completed</status>\\n</task-notification>")
      ""
      iex> Injected.typed("<task-notification>\\n</task-notification>\\nNow deploy it.")
      "Now deploy it."
  """

  alias CodingAgentFramework.Intake.Injected.Release

  # Past this, a prompt is read as typed whole: no scan, and nothing lost.
  @limit 256 * 1024

  @tag Regex.compile!(
         "<(/?)(#{Enum.map_join(Release.envelopes(), "|", &Regex.escape/1)})(?:[ \\t][^>\\n]*)?>"
       )

  @doc "The largest prompt that is scanned, in bytes."
  @spec limit() :: pos_integer
  def limit, do: @limit

  @doc """
  The prompt's text with every block Claude Code writes removed, trimmed: `""` when nothing a
  person typed is left.

      iex> CodingAgentFramework.Intake.Injected.typed("<system-reminder>\\nA note.\\n</system-reminder>\\nShip it.")
      "Ship it."
  """
  @spec typed(String.t()) :: String.t()
  def typed(prompt) when is_binary(prompt) do
    text = String.replace(prompt, "\r\n", "\n")

    if byte_size(text) > @limit do
      String.trim(text)
    else
      text |> cut(blocks(text)) |> String.trim()
    end
  end

  # Every block to remove, as `{start, stop}` byte ranges, merged and in order.
  defp blocks(text) do
    envelopes = envelopes(text)
    handbacks = handbacks(text)
    bodies = Map.new(envelopes ++ handbacks, fn {start, stop} -> {start, stop} end)
    merge(envelopes ++ handbacks ++ frames(text, bodies))
  end

  # Each outermost envelope, with a notification's trailing text. One scan of the tags and a
  # stack: a close pops back to its own opening, and the openings it passes are gone for good.
  defp envelopes(text) do
    advice = advice_positions(text)

    {_stack, _open, found} =
      @tag
      |> Regex.scan(text, return: :index, capture: :all)
      |> Enum.reduce({[], %{}, []}, fn [{at, len}, {_, slash}, {ns, nl}], {stack, open, found} ->
        name = binary_part(text, ns, nl)

        cond do
          slash == 0 ->
            {[{name, at} | stack], Map.update(open, name, 1, &(&1 + 1)), found}

          Map.get(open, name, 0) > 0 ->
            {start, stack, open} = pop(stack, open, name)
            stop = trailing(text, name, at + len, advice)
            {stack, open, [{start, stop} | found]}

          true ->
            {stack, open, found}
        end
      end)

    found
  end

  defp pop([{name, start} | rest], open, name),
    do: {start, rest, Map.update!(open, name, &(&1 - 1))}

  defp pop([{other, _} | rest], open, name),
    do: pop(rest, Map.update!(open, other, &(&1 - 1)), name)

  defp trailing(text, "task-notification", stop, advice) do
    {stall, _} = Release.stall()

    cond do
      run = Regex.run(Release.checkin(), text, offset: stop, return: :index) ->
        [{at, len}] = run
        at + len

      starts?(text, stop, Release.findings()) ->
        byte_size(text)

      starts?(text, stop, stall) ->
        case Enum.find(advice, fn {at, _} -> at > stop end) do
          {at, len} -> at + len
          nil -> stop
        end

      true ->
        stop
    end
  end

  defp trailing(_text, _name, stop, _advice), do: stop

  defp advice_positions(text) do
    {_, advice} = Release.stall()
    :binary.matches(text, advice)
  end

  # Each hand-back frame line at a line's start with an indented line under it, the lines
  # indented under it, and the notes indented above it.
  defp handbacks(text) do
    frame = Release.handback()

    for {at, len} <- :binary.matches(text, frame),
        line_start?(text, at),
        starts?(text, at + len, "\n  ") do
      {above(text, at), below(text, at + len)}
    end
  end

  defp below(text, at) do
    if starts?(text, at, "\n  ") do
      case :binary.match(text, "\n", scope: {at + 1, byte_size(text) - at - 1}) do
        {next, _} -> below(text, next)
        :nomatch -> byte_size(text)
      end
    else
      at
    end
  end

  defp above(_text, at) when at < 3, do: at

  defp above(text, at) do
    start = line_start(text, at - 1)
    if starts?(text, start, "  "), do: above(text, start), else: at
  end

  defp line_start(_text, 0), do: 0

  defp line_start(text, at) do
    if :binary.at(text, at - 1) == ?\n, do: at, else: line_start(text, at - 1)
  end

  # Each lead line at a line's start directly followed by an envelope or a hand-back, with the
  # release's guidance paragraph after that body when it is there.
  defp frames(text, bodies) do
    for {leads, guidance} <- Release.frames(),
        lead <- leads,
        {at, len} <- :binary.matches(text, lead <> "\n"),
        line_start?(text, at),
        stop = bodies[at + len],
        stop != nil do
      case Enum.find(guidance, &starts?(text, stop, "\n\n" <> &1)) do
        nil -> {at, stop}
        found -> {at, stop + 2 + byte_size(found)}
      end
    end
  end

  defp line_start?(_text, 0), do: true
  defp line_start?(text, at), do: :binary.at(text, at - 1) == ?\n

  defp starts?(text, at, prefix) do
    size = byte_size(prefix)
    at + size <= byte_size(text) and binary_part(text, at, size) == prefix
  end

  defp merge(ranges) do
    ranges
    |> Enum.sort()
    |> Enum.reduce([], fn
      {start, stop}, [{s, e} | rest] when start <= e -> [{s, max(e, stop)} | rest]
      range, acc -> [range | acc]
    end)
    |> Enum.reverse()
  end

  defp cut(text, ranges) do
    {parts, at} =
      Enum.reduce(ranges, {[], 0}, fn {start, stop}, {parts, at} ->
        {[binary_part(text, at, start - at) | parts], stop}
      end)

    IO.iodata_to_binary(Enum.reverse([binary_part(text, at, byte_size(text) - at) | parts]))
  end
end
