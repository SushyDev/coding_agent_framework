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

  **Widgets** (F-449): `split/1` answers the same typed text and each removed block as one
  `CodingAgentFramework.Widget`, read from the block's own tags:

  - `injected.task_notification`: `task_id`, `status`, `summary`, `usage` (its
    `subagent_tokens`, `total_tokens`, `tool_uses` and `duration_ms` as integers, nil
    without a `<usage>`) and `result` (a finished agent's last text, as it is, up to the last
    `</result>`; nil without a `<result>`);
  - `injected.subagent_handback`: `report` and `note` (the lines under and above the frame,
    their indent removed), with `agent_id` and `description` from the `from` and `from-name`
    of the `<cross-session-message>` it came in, nil when it came bare;
  - `injected.hook_feedback`: `hook`, `command` and `text`, for a `<system-reminder>` whose body
    is the release's hook feedback (`Release.hook_feedback/0`);
  - `injected.system_reminder`: `text`, any other `<system-reminder>`'s body;
  - `injected.<tag>` (its `-` as `_`): `text`, the body of any other envelope of the release.

  A peer's frame and its guidance go with the block they frame. A block that is no release
  shape is never a widget: it stays in `typed`.
  """

  alias CodingAgentFramework.Intake.Injected.Release
  alias CodingAgentFramework.Widget

  # A notification's usage counts, by their tags.
  @usage ~w(subagent_tokens total_tokens tool_uses duration_ms)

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
  def typed(prompt) when is_binary(prompt), do: split(prompt).typed

  @doc """
  The prompt split into the text a person typed (`typed/1`) and `injected`, one widget per
  block Claude Code wrote, in order.

      iex> alias CodingAgentFramework.Intake.Injected
      iex> %{typed: typed, injected: [w]} =
      ...>   Injected.split("<system-reminder>\\nA note.\\n</system-reminder>\\nShip it.")
      iex> {typed, w.kind, w.data}
      {"Ship it.", "injected.system_reminder", %{text: "A note."}}
  """
  @spec split(String.t()) :: %{typed: String.t(), injected: [Widget.t()]}
  def split(prompt) when is_binary(prompt) do
    text = String.replace(prompt, "\r\n", "\n")

    if byte_size(text) > @limit do
      %{typed: String.trim(text), injected: []}
    else
      ranges = blocks(text)
      typed = text |> cut(ranges) |> String.trim()
      %{typed: typed, injected: for({_, _, block} <- ranges, do: widget(block))}
    end
  end

  # Every block to remove, as `{start, stop, block}` byte ranges, merged and in order; a merged
  # range is the block it holds that is no frame.
  defp blocks(text) do
    envelopes = envelopes(text)
    handbacks = handbacks(text)
    bodies = Map.new(envelopes ++ handbacks, fn {start, stop, _} -> {start, stop} end)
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
            {[{name, at, len} | stack], Map.update(open, name, 1, &(&1 + 1)), found}

          Map.get(open, name, 0) > 0 ->
            {{start, opening}, stack, open} = pop(stack, open, name)
            stop = trailing(text, name, at + len, advice)
            body = binary_part(text, start + opening, at - start - opening)
            tag = binary_part(text, start, opening)
            {stack, open, [{start, stop, {:envelope, name, tag, body}} | found]}

          true ->
            {stack, open, found}
        end
      end)

    found
  end

  defp pop([{name, start, len} | rest], open, name),
    do: {{start, len}, rest, Map.update!(open, name, &(&1 - 1))}

  defp pop([{other, _, _} | rest], open, name),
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
      {start, stop} = {above(text, at), below(text, at + len)}
      note = binary_part(text, start, at - start)
      report = binary_part(text, at + len + 1, stop - at - len - 1)
      {start, stop, {:handback, unindent(note), unindent(report)}}
    end
  end

  defp unindent(lines) do
    case lines |> String.trim_trailing("\n") |> String.split("\n") do
      [""] -> nil
      split -> Enum.map_join(split, "\n", &String.replace_prefix(&1, "  ", ""))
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
        nil -> {at, stop, :frame}
        found -> {at, stop + 2 + byte_size(found), :frame}
      end
    end
  end

  defp line_start?(_text, 0), do: true
  defp line_start?(text, at), do: :binary.at(text, at - 1) == ?\n

  defp starts?(text, at, prefix) do
    size = byte_size(prefix)
    at + size <= byte_size(text) and binary_part(text, at, size) == prefix
  end

  # Ranges in order of their start; one that starts inside another joins it, and one that starts
  # where another stops does not, so each of two blocks side by side keeps its widget. A merged
  # range is its first block that is no frame: a frame always merges with the body after it.
  defp merge(ranges) do
    ranges
    |> Enum.sort_by(fn {start, stop, _} -> {start, stop} end)
    |> Enum.reduce([], fn
      {start, stop, block}, [{s, e, b} | rest] when start < e ->
        [{s, max(e, stop), if(b == :frame, do: block, else: b)} | rest]

      range, acc ->
        [range | acc]
    end)
    |> Enum.reverse()
  end

  defp cut(text, ranges) do
    {parts, at} =
      Enum.reduce(ranges, {[], 0}, fn {start, stop, _}, {parts, at} ->
        {[binary_part(text, at, start - at) | parts], stop}
      end)

    IO.iodata_to_binary(Enum.reverse([binary_part(text, at, byte_size(text) - at) | parts]))
  end

  defp widget({:handback, note, report}),
    do: handback(%{agent_id: nil, description: nil}, note, report)

  # The result is an agent's free text, which may hold any of the other tags: it is cut out
  # before they are read (F-873).
  defp widget({:envelope, "task-notification", _tag, body}) do
    {body, result} = cut_result(body)
    usage = inner(body, "usage")

    data = %{
      task_id: inner(body, "task-id"),
      status: inner(body, "status"),
      summary: inner(body, "summary"),
      usage: usage && Map.new(@usage, &{String.to_atom(&1), count(inner(usage, &1))}),
      result: result
    }

    Widget.new("injected.task_notification", nil, nil, data)
  end

  # A hand-back the release sends in a peer's envelope: the envelope holds the hand-back alone.
  defp widget({:envelope, "cross-session-message", tag, body} = block) do
    with [{start, stop, {:handback, note, report}}] <- handbacks(body),
         "" <- String.trim(binary_part(body, 0, start)),
         "" <- String.trim(binary_part(body, stop, byte_size(body) - stop)) do
      from = %{agent_id: attribute(tag, "from"), description: attribute(tag, "from-name")}
      handback(from, note, report)
    else
      _ -> other(block)
    end
  end

  defp widget({:envelope, "system-reminder", _tag, body} = block) do
    case Enum.find_value(Release.hook_feedback(), &Regex.run(&1, String.trim(body))) do
      [_, hook, command, said] ->
        data = %{hook: hook, command: if(command != "", do: command), text: said}
        Widget.new("injected.hook_feedback", nil, nil, data)

      nil ->
        other(block)
    end
  end

  defp widget(block), do: other(block)

  defp other({:envelope, name, _tag, body}) do
    kind = "injected." <> String.replace(name, "-", "_")
    Widget.new(kind, nil, nil, %{text: String.trim(body)})
  end

  defp handback(from, note, report) do
    data = Map.merge(from, %{note: note, report: report})
    Widget.new("injected.subagent_handback", nil, nil, data)
  end

  # `body` without its `<result>`, and that one's text: from the first tag to the last closing one.
  defp cut_result(body) do
    case Regex.run(~r/\A([\s\S]*?)<result>([\s\S]*)<\/result>([\s\S]*)\z/, body) do
      [_, before, result, rest] -> {before <> rest, result}
      nil -> {body, nil}
    end
  end

  # The text of the first `<name>…</name>` in `body`, nil without one.
  defp inner(body, name) do
    case Regex.run(~r/<#{name}>([\s\S]*?)<\/#{name}>/, body) do
      [_, value] -> String.trim(value)
      nil -> nil
    end
  end

  defp count(nil), do: nil

  defp count(value) do
    case Integer.parse(value) do
      {n, ""} -> n
      _ -> nil
    end
  end

  defp attribute(tag, name) do
    case Regex.run(~r/[ \t]#{name}="([^"]*)"/, tag) do
      [_, value] -> value
      nil -> nil
    end
  end
end
