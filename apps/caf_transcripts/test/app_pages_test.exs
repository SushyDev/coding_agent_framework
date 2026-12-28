defmodule CodingAgentFramework.AppPagesTest do
  # An agent's app widgets in its conversation (F-479): `Transcripts.conversation/3` with
  # `app_widgets:` over a real `AppWidgets` table and a real transcript file read through the
  # host's shell. Every page is checked for each widget once: none doubled, none dropped.
  use ExUnit.Case, async: true
  use ExUnitProperties

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{AppWidgets, Transcripts}

  # The first prompt's time; prompt `n` is `n` seconds after it.
  @base 1_795_251_600_000

  setup do
    dir = test_dir()
    opts = [programs: programs(), accounts: ["a"], db: Path.join(dir, "t.db")]
    {:ok, t} = Transcripts.start_link(opts)
    db = Path.join(dir, "caf.db")
    %{t: t, db: db, agent: "app-main", path: Path.join(dir, "s1.jsonl")}
  end

  defp ms(second), do: @base + round(second * 1000)

  defp prompt(n) do
    time = n |> ms() |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()

    JSON.encode!(%{type: "user", uuid: "p#{n}", timestamp: time, message: %{content: "#{n}"}}) <>
      "\n"
  end

  defp prompts(range), do: Enum.map_join(range, &prompt/1)

  defp post(ctx, second, fields \\ %{}) do
    widget = Map.merge(%{at: ms(second), kind: "show.event", data: %{"s" => second}}, fields)
    AppWidgets.post(ctx.db, ctx.agent, widget)
  end

  defp read(ctx, opts),
    do:
      Transcripts.conversation(
        ctx.t,
        ctx.path,
        [app_widgets: &AppWidgets.read(ctx.db, ctx.agent, &1)] ++ opts
      )

  defp shown(entries), do: for(%{kind: "widget", widget: w} <- entries, do: w.data["s"])
  defp names(entries), do: Enum.map(entries, &(&1[:uuid] || {:w, &1.widget.data["s"]}))

  # Every older page from `older` on, oldest page first.
  defp drain(_ctx, nil, _limit), do: []

  defp drain(ctx, older, limit) do
    {:ok, page} = read(ctx, before: older, limit: limit)
    drain(ctx, page.older, limit) ++ page.entries
  end

  # F-891: another host's reader read the page, and the posts are added here.
  test "posts added to a page after its read come out as if they were read with it", ctx do
    File.write!(ctx.path, prompts(1..9))
    for second <- [0.5, 2.5, 2.7, 5.5, 9.5], do: {:ok, :posted} = post(ctx, second)
    {:ok, whole} = read(ctx, limit: 2)

    after_it = fn opts ->
      {:ok, page} = Transcripts.conversation(ctx.t, ctx.path, opts)
      app = [app_widgets: &AppWidgets.read(ctx.db, ctx.agent, &1)]
      Transcripts.with_widgets(page, app ++ opts)
    end

    assert after_it.(limit: 2) == {:ok, whole}
    assert Enum.any?(whole.entries, &(&1.kind == "widget"))

    back = fn back, older, pages ->
      {:ok, page} = read(ctx, before: older, limit: 2)
      assert after_it.(before: older, limit: 2) == {:ok, page}
      if page.older, do: back.(back, page.older, [page | pages]), else: [page | pages]
    end

    entries = Enum.flat_map(back.(back, whole.older, []), & &1.entries) ++ whole.entries
    assert shown(entries) == [0.5, 2.5, 2.7, 5.5, 9.5]
    assert length(entries) == 14

    # What came since, in the file and by a post.
    File.write!(ctx.path, prompts(10..10), [:append])
    {:ok, :posted} = post(ctx, 1.5)
    {:ok, later} = read(ctx, from: whole.next)
    assert length(later.entries) == 2
    assert after_it.(from: whole.next) == {:ok, later}
    assert Transcripts.with_widgets(later, from: "no cursor") == {:refused, {:bad, :from}}
  end

  test "posts read back in order, merged by time with the transcript's entries", ctx do
    File.write!(ctx.path, prompts(1..3))
    assert {:ok, :posted} = post(ctx, 2.5, %{ref: "run-7", kind: "show.run_ended"})
    assert {:ok, :posted} = post(ctx, 0.5)
    assert {:ok, :posted} = post(ctx, 3)

    assert {:ok, %{entries: entries, next: next, older: nil}} = read(ctx, limit: 10)
    assert [{:w, 0.5}, "p1", "p2", {:w, 2.5}, "p3", {:w, 3}] = names(entries)

    assert %{kind: "widget", agent: nil, uuid: nil, widget: w} = Enum.at(entries, 3)
    assert %{kind: "show.run_ended", ref: "run-7", source: "app", v: 1, at: at} = w
    assert at == ms(2.5)

    # A widget posted since shows on the next forward read, among what came since.
    File.write!(ctx.path, prompt(4), [:append])
    assert {:ok, :posted} = post(ctx, 4.5)
    assert {:ok, %{entries: later, next: next}} = read(ctx, from: next)
    assert ["p4", {:w, 4.5}] = names(later)
    assert {:ok, %{entries: []}} = read(ctx, from: next)

    # A read without `app_widgets:` shows none.
    assert {:ok, %{entries: plain}} = Transcripts.conversation(ctx.t, ctx.path, limit: 10)
    assert shown(plain) == []
  end

  test "paging back and on shows each widget once, and a late older one on the next forward read",
       ctx do
    File.write!(ctx.path, prompts(1..12))
    for s <- [0.5, 3.5, 6.5, 6.5, 11.5, 20], do: {:ok, :posted} = post(ctx, s)

    assert {:ok, %{entries: newest, next: next, older: older}} = read(ctx, limit: 3)
    assert ["p10", "p11", {:w, 11.5}, "p12", {:w, 20}] = names(newest)

    # Posted after the first read, with a time inside the pages still to be read and inside the
    # page already read: both show on the next forward read and in no older page.
    {:ok, :posted} = post(ctx, 2)
    {:ok, :posted} = post(ctx, 10.5)

    past = drain(ctx, older, 3)
    assert Enum.map(1..9, &"p#{&1}") == for(%{kind: "prompt", uuid: u} <- past, do: u)
    assert [0.5, 3.5, 6.5, 6.5] = shown(past)

    assert {:ok, %{entries: since, next: next}} = read(ctx, from: next)
    assert [2, 10.5] = shown(since)
    assert {:ok, %{entries: []}} = read(ctx, from: next)
  end

  test "a page shows at most `limit` widgets, and the next older read shows the rest", ctx do
    File.write!(ctx.path, prompts(1..2))
    for s <- 1..5, do: {:ok, :posted} = post(ctx, s + 0.25)

    assert {:ok, %{entries: newest, older: older}} = read(ctx, limit: 2)
    assert ["p1", "p2", {:w, 4.25}, {:w, 5.25}] = names(newest)
    assert older != nil

    assert [1.25, 2.25, 3.25] = shown(drain(ctx, older, 2))
  end

  test "a forward cursor from a read without app widgets starts at the widgets posted since",
       ctx do
    File.write!(ctx.path, prompts(1..2))
    {:ok, :posted} = post(ctx, 1.5)
    assert {:ok, %{next: next}} = Transcripts.conversation(ctx.t, ctx.path, limit: 10)
    assert {:ok, %{entries: [], next: next}} = read(ctx, from: next)
    {:ok, :posted} = post(ctx, 1.75)
    assert {:ok, %{entries: since}} = read(ctx, from: next)
    assert [1.75] = shown(since)
  end

  test "an app_widgets function's refusal is the read's, and a bad one is refused", ctx do
    File.write!(ctx.path, prompts(1..2))
    refuse = fn _query -> {:refused, {:sqlite, :busy}} end

    assert {:refused, {:sqlite, :busy}} =
             Transcripts.conversation(ctx.t, ctx.path, app_widgets: refuse)

    assert {:refused, {:bad, :app_widgets}} =
             Transcripts.conversation(ctx.t, ctx.path, app_widgets: :nope)
  end

  # Any order of posts (at any time, before, inside or after the pages), appended prompts,
  # forward reads and older reads: once every older page and the newest are read, every
  # widget was shown exactly once.
  property "no widget is doubled or dropped across pages, whatever is posted when", ctx do
    op =
      one_of([
        tuple({constant(:post), integer(0..40)}),
        constant(:append),
        constant(:forward),
        constant(:backward)
      ])

    check all ops <- list_of(op, max_length: 10), limit <- integer(1..4), max_runs: 15 do
      File.write!(ctx.path, prompts(1..8))
      ctx = %{ctx | agent: "app-#{System.unique_integer([:positive])}"}

      {:ok, first} = read(ctx, limit: limit)

      start = %{
        next: first.next,
        older: first.older,
        n: 8,
        seen: shown(first.entries),
        posted: []
      }

      done =
        Enum.reduce(Enum.with_index(ops), start, fn
          {{:post, s}, i}, acc ->
            second = s + i / 100
            {:ok, :posted} = post(ctx, second)
            %{acc | posted: [second | acc.posted]}

          {:append, _}, acc ->
            File.write!(ctx.path, prompt(acc.n + 1), [:append])
            %{acc | n: acc.n + 1}

          {:forward, _}, acc ->
            {:ok, page} = read(ctx, from: acc.next, limit: limit)
            %{acc | next: page.next, seen: acc.seen ++ shown(page.entries)}

          {:backward, _}, %{older: nil} = acc ->
            acc

          {:backward, _}, acc ->
            {:ok, page} = read(ctx, before: acc.older, limit: limit)
            %{acc | older: page.older, seen: acc.seen ++ shown(page.entries)}
        end)

      rest = drain(ctx, done.older, limit)
      {:ok, last} = read(ctx, from: done.next, limit: 1_000)
      seen = done.seen ++ shown(rest) ++ shown(last.entries)

      assert Enum.sort(seen) == Enum.sort(done.posted)
    end
  end
end
