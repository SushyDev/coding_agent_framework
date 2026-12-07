defmodule CodingAgentFramework.Transcripts.AppPages do
  @moduledoc """
  Merges an agent's app widgets into a page of its conversation (F-479): the widgets an app
  posted for events outside the transcript (`CodingAgentFramework.AppWidgets`), each an entry
  `%{kind: "widget", at, uuid: nil, offset: nil, agent: nil, row, widget}` placed among the
  session's own entries by `at`. A pure module: `Transcripts.conversation/3` calls it after its
  file read, with the cursor it was given and the page it read.

  The cursors page the widgets with no gap and no repeat, by the row's id and its `at`:

  - A first read (or one that began the file again) notes `split`, the highest id now. It
    shows the widgets of id up to `split` whose `at` is no older than the page's oldest
    entry of the session's own file (every one, once that file's start is read).
  - Its `older` cursor keeps `split` and `upper`, the `{at, id}` below which no widget of id
    up to `split` was shown yet. Each `before:` read shows those down to its own oldest entry,
    so the pages split the time line between them, each widget in exactly one.
  - Its `next` cursor keeps the highest id it has shown or passed. A `from:` read shows every
    widget with a higher id, whatever its `at`, by id: a widget posted late with a time inside
    a page already read shows on the next forward read, never in an older page, since its id
    is above `split`.

  A page shows at most `limit` widgets beside its entries; the rest wait for the next read the
  same way, `upper` then the oldest widget shown. Ids are never given twice and commit in
  order (`AppWidgets`), so a read that has seen an id has seen every lower one.
  """

  @doc """
  Adds the app widgets to `got`, a page `Transcripts.conversation/3` read with `cursor`, and
  their state to its `next` and `older` cursors (still maps). `app` is the
  `app_widgets:` function (`AppWidgets.read/3` on the agent), or nil for none. Answers
  `{:ok, got}`, or the function's own answer when it is not `{:ok, _}`.
  """
  @spec merge(map, map | nil, String.t(), pos_integer, (tuple -> term) | nil) :: {:ok, map} | term
  def merge(got, _cursor, _path, _limit, nil), do: {:ok, got}

  def merge(got, cursor, path, limit, app) do
    case cursor do
      _ when got.reset != nil or cursor == nil -> first(got, path, limit, app)
      %{older: _} -> backward(got, path, Map.get(cursor, :app), limit, app)
      %{main: _} -> forward(got, Map.get(cursor, :app), limit, app)
    end
  end

  # The newest page: every widget of an id up to now's highest, down to the page's oldest entry.
  defp first(got, path, limit, app) do
    lower = lower(got)

    with {:ok, %{widgets: shown, top: top}} <- before(app, nil, nil, lower, limit) do
      state = rest(top, nil, lower, shown, limit)
      {:ok, put(got, path, shown, top, state)}
    end
  end

  # An older page: what is left below `upper`, down to the page's oldest entry.
  defp backward(got, _path, nil, _limit, _app), do: {:ok, got}

  defp backward(got, path, %{split: split, upper: upper}, limit, app) do
    lower = lower(got)

    with {:ok, %{widgets: shown}} <- before(app, split, upper, lower, limit) do
      {:ok, put(got, path, shown, nil, rest(split, upper, lower, shown, limit))}
    end
  end

  # A newer page: every widget posted since, by id. A cursor from before the app's widgets were
  # read starts at now's highest id.
  defp forward(got, nil, _limit, app) do
    with {:ok, %{top: top}} <- answer(app.({:before, nil, nil, nil, 0})),
         do: {:ok, %{got | next: Map.put(got.next, :app, top)}}
  end

  defp forward(got, seen, limit, app) do
    with {:ok, %{widgets: shown}} <- answer(app.({:after, seen, limit})) do
      seen = shown |> Enum.map(& &1.id) |> Enum.max(fn -> seen end)

      {:ok, %{got | entries: merged(got.entries, shown), next: Map.put(got.next, :app, seen)}}
    end
  end

  defp before(_app, split, _upper, :none, _limit) when split != nil,
    do: {:ok, %{widgets: [], top: split}}

  defp before(app, split, upper, :none, _limit),
    do: answer(app.({:before, split, upper, nil, 0}))

  defp before(app, split, upper, lower, limit),
    do: answer(app.({:before, split, upper, lower, limit}))

  defp answer({:ok, %{widgets: widgets, top: top}} = ok)
       when is_list(widgets) and is_integer(top),
       do: ok

  defp answer({:ok, _} = other), do: {:unknown, {:app_widgets, other}}
  defp answer(other), do: other

  # The oldest time this page reaches back to: nil once the session's file is read from its
  # start, else its oldest entry's `at`, or `:none` when no entry of it has a time.
  defp lower(got) do
    start = got.older == nil or got.older.older == nil

    times = for %{agent: nil, at: at} <- got.entries, is_integer(at), do: at

    cond do
      start -> nil
      times == [] -> :none
      true -> Enum.min(times)
    end
  end

  # What is left below this page for the next older read, or nil when nothing is.
  defp rest(split, upper, lower, shown, limit) do
    cond do
      lower != :none and length(shown) == limit ->
        last = List.last(shown)
        %{split: split, upper: {last.widget.at, last.id}}

      lower == :none ->
        %{split: split, upper: upper}

      lower == nil ->
        nil

      upper == nil ->
        %{split: split, upper: {lower, 0}}

      true ->
        %{split: split, upper: min(upper, {lower, 0})}
    end
  end

  defp put(got, path, shown, top, state) do
    next = if top != nil and got.next != nil, do: Map.put(got.next, :app, top), else: got.next

    older =
      case {got.older, state} do
        {nil, nil} -> nil
        {nil, state} -> %{path: path, older: nil, agents: %{}, app: state}
        {older, state} -> Map.put(older, :app, state)
      end

    %{got | entries: merged(got.entries, shown), next: next, older: older}
  end

  # The widgets among the session's own entries by time, a widget after an entry of its time;
  # a subagent's entries stay after them, as the read gave them.
  defp merged(entries, []), do: entries

  defp merged(entries, shown) do
    {own, others} = Enum.split_with(entries, &(&1.agent == nil))
    widgets = shown |> Enum.map(&entry/1) |> Enum.sort_by(&{&1.at, &1.row})
    by_time(own, widgets, []) ++ others
  end

  defp by_time([], widgets, acc), do: Enum.reverse(acc, widgets)
  defp by_time(entries, [], acc), do: Enum.reverse(acc, entries)

  defp by_time([e | es] = entries, [w | ws] = widgets, acc) do
    if e.at == nil or e.at <= w.at,
      do: by_time(es, widgets, [e | acc]),
      else: by_time(entries, ws, [w | acc])
  end

  defp entry(%{id: id, widget: widget}),
    do: %{
      kind: "widget",
      at: widget.at,
      uuid: nil,
      offset: nil,
      agent: nil,
      row: id,
      widget: widget
    }

  @doc """
  Whether a decoded cursor's app state is in shape: none (a cursor from a read without
  `app_widgets:`), a `from:` cursor's highest id seen, or a `before:` cursor's `%{split,
  upper}`.
  """
  @spec cursor?(map, :from | :before) :: boolean
  def cursor?(cursor, key) do
    case {key, Map.get(cursor, :app)} do
      {_key, nil} ->
        true

      {:from, seen} ->
        is_integer(seen) and seen >= 0

      {:before, %{split: s, upper: nil}} ->
        is_integer(s)

      {:before, %{split: s, upper: {at, id}}} ->
        is_integer(s) and is_integer(at) and is_integer(id)

      _ ->
        false
    end
  end
end
