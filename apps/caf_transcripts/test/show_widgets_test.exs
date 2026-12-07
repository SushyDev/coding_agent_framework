defmodule CodingAgentFramework.ShowWidgetsTest do
  # The app's widget rules show a tool call as `show.*` widgets (F-478): a module's rules of
  # every call's pair, at read time, over real files under the test's directory read through a real
  # `Shell`.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Transcripts

  doctest CodingAgentFramework.Transcripts.Shows
  doctest CodingAgentFramework.WidgetRules

  defmodule Fun do
    # Rules whose options are a function of the pair and the context, so each test states its
    # own; `Transcripts` takes any options, and only the config asks for data.
    @behaviour CodingAgentFramework.WidgetRules
    def rules(pair, context, fun), do: fun.(pair, context)
    def version(_fun), do: 1
  end

  @tool "mcp__caf__show_image"
  @context %{agent: "app-unit", session: "s1", project: "app", cwd: "/w", rules_version: 1}

  setup do
    dir = test_dir()
    opts = [programs: programs(), accounts: ["a"], db: Path.join(dir, "t.db")]
    {:ok, t} = Transcripts.start_link(opts)
    %{t: t, path: Path.join(dir, "s1.jsonl")}
  end

  defp line(map), do: JSON.encode!(map) <> "\n"

  defp stamp(second), do: "2026-12-07T09:00:#{String.pad_leading("#{second}", 2, "0")}.000Z"

  defp ms(second),
    do: DateTime.to_unix(elem(DateTime.from_iso8601(stamp(second)), 1), :millisecond)

  defp prompt(uuid, text, second),
    do: line(%{type: "user", uuid: uuid, timestamp: stamp(second), message: %{content: text}})

  defp call(id, name, input, second) do
    block = %{type: "tool_use", id: id, name: name, input: input}

    line(%{
      type: "assistant",
      uuid: "a-" <> id,
      timestamp: stamp(second),
      message: %{id: "m-" <> id, content: [block]}
    })
  end

  defp result(id, text, second, error \\ false) do
    block = %{type: "tool_result", tool_use_id: id, content: text, is_error: error}

    line(%{
      type: "user",
      uuid: "r-" <> id,
      timestamp: stamp(second),
      message: %{content: [block]}
    })
  end

  # The app's rules: an image per show call that did not fail, nothing for any other call.
  defp image(%{tool: @tool, is_error: false, input: input, result: r}, _context),
    do: {:ok, [%{kind: "show.image", data: %{path: input["path"], said: r}}]}

  defp image(_pair, _context), do: {:ok, []}

  defp read(ctx, opts \\ []) do
    opts = Keyword.merge([widget_rules: {Fun, &image/2}, widget_context: @context], opts)
    Transcripts.conversation(ctx.t, ctx.path, opts)
  end

  defp shows(entries), do: for(%{widgets: ws} <- entries, w <- ws, do: w)

  test "a call with its result gives its show widget in its place, its id as ref", ctx do
    test = self()

    rules = fn pair, context ->
      send(test, {:asked, pair, context})
      image(pair, context)
    end

    File.write!(
      ctx.path,
      prompt("u1", "Show it.", 0) <>
        call("tu-1", @tool, %{path: "a.png"}, 1) <>
        result("tu-1", "shown", 3) <>
        call("tu-2", "Bash", %{command: "ls"}, 4) <> result("tu-2", "a.png", 5)
    )

    {:ok, %{entries: [_prompt, shown, bash]}} = read(ctx, widget_rules: {Fun, rules})

    assert %{kind: "tool_call", id: "tu-1", done: true, widgets: [widget]} = shown

    assert widget == %{
             v: 1,
             kind: "show.image",
             ref: "tu-1:0",
             at: ms(3),
             source: "app",
             data: %{path: "a.png", said: "shown"}
           }

    # The rules see every pair, with the context the caller gave.
    assert_received {:asked, pair, @context}

    assert pair == %{
             tool: @tool,
             input: %{"path" => "a.png"},
             result: "shown",
             is_error: false,
             tool_use_id: "tu-1",
             at: ms(3)
           }

    assert_received {:asked, %{tool: "Bash", tool_use_id: "tu-2"}, @context}
    # A call the rules give nothing stays a plain call.
    refute Map.has_key?(bash, :widgets)
    refute Map.has_key?(bash, :widget_problems)

    # With no rules, the same call is a plain call too.
    {:ok, %{entries: entries}} = Transcripts.conversation(ctx.t, ctx.path)
    assert shows(entries) == []
  end

  test "several specs give several widgets, each ref numbered, a bad one by name", ctx do
    File.write!(ctx.path, call("tu-1", @tool, %{path: "a.png"}, 1) <> result("tu-1", "shown", 2))

    rules = fn _pair, _context ->
      {:ok,
       [
         %{kind: "show.before", data: %{path: "a.png"}},
         %{kind: "delivery.msg", data: %{}},
         %{kind: "show.after", data: %{path: "b.png"}}
       ]}
    end

    {:ok, %{entries: [entry]}} = read(ctx, widget_rules: {Fun, rules})

    assert Enum.map(entry.widgets, &{&1.kind, &1.ref}) == [
             {"show.before", "tu-1:0"},
             {"show.after", "tu-1:2"}
           ]

    assert entry.widget_problems == [{1, {:not_show, "delivery.msg"}}]
  end

  test "an error result the rules give nothing gives no widget and no problem", ctx do
    File.write!(
      ctx.path,
      call("tu-1", @tool, %{path: "a.png"}, 1) <> result("tu-1", "No file.", 2, true)
    )

    {:ok, %{entries: [entry]}} = read(ctx)
    assert %{is_error: true, done: true} = entry
    refute Map.has_key?(entry, :widgets)
    refute Map.has_key?(entry, :widget_problems)
  end

  test "an answer out of shape, a raise or a slow rule is a problem by name, no widget", ctx do
    File.write!(ctx.path, call("tu-1", @tool, %{path: "a.png"}, 1) <> result("tu-1", "shown", 2))
    spec = &{:ok, [%{kind: "show.image", data: &1}]}

    cases = [
      {fn _, _ -> {:ok, [%{kind: "delivery.msg", data: %{}}]} end,
       [{0, {:not_show, "delivery.msg"}}]},
      {fn _, _ -> {:ok, [%{kind: "show.image"}]} end, [{0, {:bad_spec, %{kind: "show.image"}}}]},
      {fn _, _ -> :shown end, [{:bad_answer, :shown}]},
      {fn _, _ -> {:refused, :no_image} end, [{:refused, :no_image}]},
      {fn _, _ -> {:ok, List.duplicate(%{kind: "show.image", data: %{}}, 9)} end,
       [{:too_many, 9}]},
      {fn _, _ -> spec.(%{at: {1, 2}}) end, [{0, {:bad_data, :not_json}}]},
      {fn _, _ -> spec.(%{d: Date.utc_today()}) end, [{0, {:bad_data, :not_json}}]},
      {fn _, _ -> spec.(%{b: String.duplicate("x", 5_000)}) end,
       [{0, {:bad_data, {:too_big, 5_008}}}]},
      {fn _, _ -> raise "no image" end, [{:raised, "no image"}]}
    ]

    for {rules, problems} <- cases do
      # A new version for each rule, so no case reads another's kept answer.
      version = make_ref()
      context = %{@context | rules_version: version}
      {:ok, %{entries: [entry]}} = read(ctx, widget_rules: {Fun, rules}, widget_context: context)
      assert entry.widget_problems == problems
      refute Map.has_key?(entry, :widgets)
    end

    assert read(ctx, widget_rules: fn _, _ -> :skip end) == {:refused, {:bad, :widget_rules}}
    assert read(ctx, widget_context: nil) == {:refused, {:bad, :widget_context}}
    assert read(ctx, widget_bound: 0) == {:refused, {:bad, :widget_bound}}
    assert read(ctx, widget_budget: -1) == {:refused, {:bad, :widget_budget}}
  end

  test "a slow rule stops at its bound; past the budget the rest show no widget", ctx do
    lines =
      for n <- 1..4, into: "" do
        call("tu-#{n}", @tool, %{path: "#{n}.png"}, n * 2) <>
          result("tu-#{n}", "shown", n * 2 + 1)
      end

    File.write!(ctx.path, lines)
    test = self()

    # The first two calls never answer; the rest would answer at once.
    slow = fn pair, context ->
      if pair.tool_use_id in ["tu-1", "tu-2"] do
        send(test, {:running, self()})
        receive do: (:never -> :ok)
      else
        image(pair, context)
      end
    end

    opts = [widget_rules: {Fun, slow}, widget_bound: 100, widget_budget: 150]
    {:ok, %{entries: entries}} = read(ctx, opts)

    assert Enum.map(entries, & &1[:widget_problems]) == [
             [:timeout],
             [:timeout],
             [:over_budget],
             [:over_budget]
           ]

    assert_received {:running, first}
    assert_received {:running, second}
    refute Process.alive?(first) or Process.alive?(second)

    # Neither is kept: a read with time for them asks again, and the fast ones answer.
    {:ok, %{entries: entries}} = read(ctx, widget_rules: {Fun, &image/2})
    assert Enum.map(shows(entries), & &1.ref) == ~w(tu-1:0 tu-2:0 tu-3:0 tu-4:0)
  end

  test "an answer is kept by call and rules version; a new version asks again", ctx do
    File.write!(ctx.path, call("tu-1", @tool, %{path: "a.png"}, 1) <> result("tu-1", "shown", 2))
    test = self()

    rules = fn pair, context ->
      send(test, {:asked, context.rules_version})
      image(pair, context)
    end

    {:ok, %{entries: [first]}} = read(ctx, widget_rules: {Fun, rules})
    {:ok, %{entries: [again]}} = read(ctx, widget_rules: {Fun, rules})
    assert first.widgets == again.widgets
    assert_received {:asked, 1}
    refute_received {:asked, _}

    # An edit of the rules is a new version: the same call shows what the new rules say.
    edited = fn _pair, context ->
      send(test, {:asked, context.rules_version})
      {:ok, [%{kind: "show.file", data: %{name: "a.png"}}]}
    end

    {:ok, %{entries: [edit]}} =
      read(ctx, widget_rules: {Fun, edited}, widget_context: %{@context | rules_version: 2})

    assert [%{kind: "show.file"}] = edit.widgets
    assert_received {:asked, 2}
  end

  test "a call with no result gives none, then one once its result lands", ctx do
    File.write!(ctx.path, prompt("u1", "Show it.", 0) <> call("tu-1", @tool, %{path: "a.png"}, 1))

    {:ok, %{entries: [_prompt, running], next: next}} = read(ctx)
    assert %{done: false} = running
    refute Map.has_key?(running, :widgets)

    File.write!(ctx.path, result("tu-1", "shown", 2), [:append])
    {:ok, %{entries: [ended]}} = read(ctx, from: next)

    # The call came in the earlier read, so its input is nil, and the rules still had it.
    assert %{done: true, input: nil, widgets: [%{ref: "tu-1:0", data: %{path: "a.png"}}]} = ended
    refute Map.has_key?(ended, :kept_input)
  end

  test "paging back and on never doubles or drops a show widget", ctx do
    lines =
      for n <- 1..6, into: "" do
        id = "tu-#{n}"

        prompt("u#{n}", "Show #{n}.", n * 5) <>
          call(id, @tool, %{path: "#{n}.png"}, n * 5 + 1) <> result(id, "shown", n * 5 + 2)
      end

    File.write!(ctx.path, lines)

    # From the end, one entry a page: the newest page is a result alone, its call re-read.
    {:ok, first} = read(ctx, limit: 1)
    back = pages(ctx, first, [])
    all = shows(first.entries ++ back)
    assert Enum.sort(Enum.map(all, & &1.ref)) == for(n <- 1..6, do: "tu-#{n}:0")
    assert Enum.sort(Enum.map(all, & &1.data.path)) == for(n <- 1..6, do: "#{n}.png")

    # On from the newest: a call and its result in two reads give one widget, in the later.
    File.write!(ctx.path, call("tu-7", @tool, %{path: "7.png"}, 50), [:append])
    {:ok, on} = read(ctx, from: first.next)
    assert shows(on.entries) == []
    File.write!(ctx.path, result("tu-7", "shown", 51), [:append])
    {:ok, last} = read(ctx, from: on.next)
    assert [%{ref: "tu-7:0", data: %{path: "7.png"}}] = shows(last.entries)
    {:ok, none} = read(ctx, from: last.next)
    assert none.entries == []
  end

  defp pages(_ctx, %{older: nil}, got), do: got

  defp pages(ctx, %{older: older}, got) do
    {:ok, page} = read(ctx, before: older, limit: 1)
    pages(ctx, page, page.entries ++ got)
  end
end
