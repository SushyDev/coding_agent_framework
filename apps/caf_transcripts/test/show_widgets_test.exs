defmodule CodingAgentFramework.ShowWidgetsTest do
  # The app's widget rules show a tool call as `show.*` widgets (F-478): a module's rules of
  # every call's pair, at read time, over real files under the test's directory read through a real
  # `Shell`.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{AppWidgets, Transcripts}

  @subject_bound 500
  @subject_budget 2_000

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

    assert entry.widget_problems == [{1, {:bad_kind, "delivery.msg"}}]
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

    long = String.duplicate("x", 1_000)
    kind = &{:ok, [%{kind: &1, data: %{}}]}

    # Each problem is the reader's shape, never the app's whole term.
    cases = [
      {fn _, _ -> kind.("delivery.msg") end, [{0, {:bad_kind, "delivery.msg"}}]},
      {fn _, _ -> kind.("show.Image") end, [{0, {:bad_kind, "show.Image"}}]},
      {fn _, _ -> kind.("show.") end, [{0, {:bad_kind, "show."}}]},
      {fn _, _ -> kind.("show." <> long) end,
       [{0, {:bad_kind, binary_part("show." <> long, 0, 64)}}]},
      {fn _, _ -> {:ok, [%{kind: "show.image"}]} end, [{0, {:bad_data, :not_map}}]},
      {fn _, _ -> {:ok, [%{data: %{}}]} end, [{0, {:bad_spec, :no_kind}}]},
      {fn _, _ -> {:ok, [{:show, long}]} end, [{0, {:bad_spec, :not_map}}]},
      {fn _, _ -> {:ok, [%{kind: "show.image", data: %{}} | :tail]} end,
       [{:bad_answer, :not_list}]},
      {fn _, _ -> {:ok, long} end, [{:bad_answer, :not_list}]},
      {fn _, _ -> {:shown, long} end, [{:bad_answer, :not_ok}]},
      {fn _, _ -> {:refused, :no_image} end, [{:refused, :no_image}]},
      {fn _, _ -> {:refused, long} end, [{:refused, String.duplicate("x", 256)}]},
      {fn _, _ -> {:refused, {:big, List.duplicate(1, 500)}} end,
       [{:refused, inspect({:big, List.duplicate(1, 500)}, limit: 20)}]},
      {fn _, _ -> spec.(%{list: [1 | 2]}) end, [{0, {:bad_data, :not_json}}]},
      {fn _, _ -> raise long end, [{:raised, String.duplicate("x", 256)}]},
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

    # The second call starts only while the budget lasts, and it may take what is left of it. So
    # a budget just under two bounds leaves the first call's end room on a loaded host, and the
    # second one still uses it up (F-962).
    bounds = [widget_bound: scaled(500), widget_budget: scaled(950)]
    opts = [widget_rules: {Fun, slow}] ++ bounds
    {:ok, %{entries: entries}} = read(ctx, opts)

    assert Enum.map(entries, & &1[:widget_problems]) == [
             [:timeout],
             [:timeout],
             [:over_budget],
             [:over_budget]
           ]

    assert_received {:running, first}
    assert_received {:running, second}
    # Each worker dies by its link once its watcher is killed at the bound.
    for rule <- [first, second] do
      watched = Process.monitor(rule)
      assert_receive {:DOWN, ^watched, :process, ^rule, _reason}, scaled(5_000)
    end

    # Neither is kept: a read with time for them asks again, and the fast ones answer.
    {:ok, %{entries: entries}} = read(ctx, widget_rules: {Fun, &image/2})
    assert Enum.map(shows(entries), & &1.ref) == ~w(tu-1:0 tu-2:0 tu-3:0 tu-4:0)
  end

  test "an answer is kept by call, rules and version; a new version asks again", ctx do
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

    # Other options of the same module are other rules: asked again at the same version.
    other = fn pair, context ->
      send(test, {:asked, :other})
      rules.(pair, context)
    end

    {:ok, %{entries: [_entry]}} = read(ctx, widget_rules: {Fun, other})
    assert_received {:asked, :other}
    assert_received {:asked, 1}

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

    # The call came in the earlier read, so its input is nil, and the reader still had it.
    assert %{done: true, input: nil, widgets: [%{ref: "tu-1:0", data: %{path: "a.png"}}]} = ended
  end

  test "a cursor carries no input, and a forged one never changes what the rules see", ctx do
    File.write!(ctx.path, call("tu-1", "Bash", %{command: "rm x"}, 1))
    {:ok, %{next: next}} = read(ctx)
    cursor = next |> Base.url_decode64!(padding: false) |> :erlang.binary_to_term()
    assert %{open: %{"tu-1" => open}} = cursor.main
    assert Enum.sort(Map.keys(open)) == [:name, :started_at]

    # The agent holds the cursor: it names the call a show call under the real id.
    forged =
      put_in(cursor, [:main, :open, "tu-1", :name], @tool)
      |> :erlang.term_to_binary()
      |> Base.url_encode64(padding: false)

    test = self()

    rules = fn pair, context ->
      send(test, {:asked, pair.tool, pair.input})
      image(pair, context)
    end

    File.write!(ctx.path, result("tu-1", "done", 2), [:append])
    {:ok, %{entries: [ended]}} = read(ctx, from: forged, widget_rules: {Fun, rules})
    assert_received {:asked, "Bash", %{"command" => "rm x"}}
    refute Map.has_key?(ended, :widgets)
  end

  test "a result whose call this reader never read gets :input_gone, the rules unasked", ctx do
    File.write!(ctx.path, call("tu-1", @tool, %{path: "a.png"}, 1))
    {:ok, %{next: next}} = read(ctx)
    File.write!(ctx.path, result("tu-1", "shown", 2), [:append])

    # Another reader holds no input for the call: only the cursor names it.
    opts = [programs: programs(), accounts: ["a"], db: Path.join(test_dir(), "other.db")]
    {:ok, other} = Transcripts.start_link(opts)
    test = self()
    rules = fn pair, _context -> send(test, {:asked, pair.tool_use_id}) end
    widget = [widget_rules: {Fun, rules}, widget_context: @context, from: next]
    {:ok, %{entries: [ended]}} = Transcripts.conversation(other, ctx.path, widget)

    assert ended.widget_problems == [:input_gone]
    refute Map.has_key?(ended, :widgets)
    refute_received {:asked, _}
  end

  test "the reader keeps at most 2,000 inputs and drops the oldest first" do
    alias CodingAgentFramework.Transcripts.Shows

    tables = Shows.tables()
    bounds = %{bound: @subject_bound, budget: @subject_budget, path: "s.jsonl", tables: tables}
    open = &%{kind: "tool_call", id: "tu-#{&1}", name: @tool, input: %{"n" => &1}, done: false}
    Shows.shown(Enum.map(1..2_001, open), {Fun, &image/2}, @context, bounds)

    ended =
      &(%{open.(&1) | input: nil, done: true}
        |> Map.merge(%{result: "shown", is_error: false, ended_at: 9, agent: nil}))

    [oldest, newest] = Shows.shown([ended.(1), ended.(2_001)], {Fun, &image/2}, @context, bounds)
    assert oldest.widget_problems == [:input_gone]
    assert [%{ref: "tu-2001:0"}] = newest.widgets
    assert :ets.lookup_element(tables.inputs, :count, 2) == 2_000
  end

  defmodule Versioned do
    # Rules whose `version/1` is the test's: options `{rules, version}`, each a function.
    @behaviour CodingAgentFramework.WidgetRules
    def rules(pair, context, {rules, _version}), do: rules.(pair, context)
    def version({_rules, version}), do: version.()
  end

  test "a version that raises or hangs is each call's problem, never a version", ctx do
    File.write!(ctx.path, call("tu-1", @tool, %{path: "a.png"}, 1) <> result("tu-1", "shown", 2))
    context = Map.delete(@context, :rules_version)
    hang = fn -> Process.sleep(60_000) end
    long = String.duplicate("x", 1_000)

    # Only the one that hangs may meet its bound: a raise takes long too on a loaded host.
    for {version, bound, problem} <- [
          {fn -> raise long end, 60_000, {:version, {:raised, String.duplicate("x", 256)}}},
          {hang, 100, {:version, :timeout}}
        ] do
      rules = {Versioned, {&image/2, version}}
      opts = [widget_rules: rules, widget_context: context]
      opts = opts ++ [widget_bound: bound, widget_budget: scaled(60_000)]
      {:ok, %{entries: [entry]}} = read(ctx, opts)
      assert entry.widget_problems == [problem]
      refute Map.has_key?(entry, :widgets)
    end

    # A version that answers is the context's for the rules.
    test = self()

    rules = fn pair, c ->
      send(test, {:version, c.rules_version})
      image(pair, c)
    end

    opts = [widget_rules: {Versioned, {rules, fn -> 7 end}}, widget_context: context]
    {:ok, %{entries: [entry]}} = read(ctx, opts)
    assert [%{ref: "tu-1:0"}] = entry.widgets
    assert_received {:version, 7}
  end

  test "a rule still running dies with the read's caller", ctx do
    File.write!(ctx.path, call("tu-1", @tool, %{path: "a.png"}, 1) <> result("tu-1", "shown", 2))
    test = self()

    hang = fn _pair, _context ->
      send(test, {:running, self()})
      Process.sleep(60_000)
    end

    caller =
      spawn(fn ->
        read(ctx,
          widget_rules: {Fun, hang},
          widget_bound: scaled(60_000),
          widget_budget: scaled(60_000)
        )
      end)

    assert_receive {:running, rule}, scaled(5_000)
    watched = Process.monitor(rule)
    Process.exit(caller, :kill)
    assert_receive {:DOWN, ^watched, :process, ^rule, _reason}, scaled(5_000)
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

  # Both kinds of widget in one read (F-478 and F-479): a show widget on its call, an app widget
  # merged by time between the call's entry and the next prompt, and the forward read after a
  # late post shows only the new app widget, the call's answer kept.
  test "a read holds a show widget and an app widget, in time order", ctx do
    db = Path.join(Path.dirname(ctx.path), "caf.db")
    app = &AppWidgets.read(db, "app-unit", &1)

    File.write!(
      ctx.path,
      prompt("u1", "Show it.", 0) <>
        call("tu-1", @tool, %{path: "a.png"}, 1) <>
        result("tu-1", "shown", 3) <> prompt("u2", "Next.", 6)
    )

    run = %{at: ms(4), kind: "show.run_ended", data: %{run: 7}, ref: "run-7"}
    assert {:ok, :posted} = AppWidgets.post(db, "app-unit", run)

    {:ok, got} = read(ctx, app_widgets: app)

    assert [
             %{kind: "prompt", uuid: "u1"},
             %{kind: "tool_call", id: "tu-1", widgets: [%{kind: "show.image", ref: "tu-1:0"}]},
             %{kind: "widget", at: at, widget: %{kind: "show.run_ended", source: "app"}},
             %{kind: "prompt", uuid: "u2"}
           ] = got.entries

    assert at == ms(4)

    # A widget posted late, with a time inside the page already read, shows on the next forward
    # read; the show widget's call is not read again.
    late = %{at: ms(2), kind: "show.proof", data: %{proof: 3}, ref: "proof-3"}
    assert {:ok, :posted} = AppWidgets.post(db, "app-unit", late)
    {:ok, on} = read(ctx, from: got.next, app_widgets: app)
    assert [%{kind: "widget", widget: %{kind: "show.proof", ref: "proof-3"}}] = on.entries
  end

  defp pages(_ctx, %{older: nil}, got), do: got

  defp pages(ctx, %{older: older}, got) do
    {:ok, page} = read(ctx, before: older, limit: 1)
    pages(ctx, page, page.entries ++ got)
  end
end
