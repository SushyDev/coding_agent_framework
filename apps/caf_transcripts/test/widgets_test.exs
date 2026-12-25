defmodule CodingAgentFramework.TranscriptWidgetsTest do
  # The widgets a conversation's entries carry (F-449): a compact summary's, a prompt's injected
  # blocks, and a delivered message's, joined at read time. Real files under the test's
  # directory, read through a real `Shell`.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{InjectedTurns, Transcripts}

  setup do
    dir = test_dir()
    opts = [programs: programs(), accounts: ["a"], db: Path.join(dir, "t.db")]
    {:ok, t} = Transcripts.start_link(opts)
    %{t: t, path: Path.join(dir, "s1.jsonl")}
  end

  defp line(map), do: JSON.encode!(map) <> "\n"

  defp prompt(uuid, text),
    do: line(%{type: "user", uuid: uuid, message: %{role: "user", content: text}})

  defp boundary(trigger, tokens, more \\ %{}) do
    line(%{
      type: "system",
      uuid: "b1",
      subtype: "compact_boundary",
      content: "Conversation compacted",
      compactMetadata: Map.merge(%{trigger: trigger, preTokens: tokens}, more)
    })
  end

  defp summary(body) do
    text =
      "This session is being continued from a previous conversation that ran out of context. " <>
        "The summary below covers the earlier portion of the conversation.\n\nSummary:\n" <>
        body <>
        "\n\nIf you need specific details from before compaction (like exact code snippets, " <>
        "error messages, or content you generated), read the full transcript at: /t/s1.jsonl"

    line(%{
      type: "user",
      uuid: "c1",
      isCompactSummary: true,
      isVisibleInTranscriptOnly: true,
      message: %{role: "user", content: text}
    })
  end

  @titles [
    "Primary Request and Intent",
    "Key Technical Concepts",
    "Files and Code Sections",
    "Errors and fixes",
    "Problem Solving",
    "All user messages",
    "Pending Tasks",
    "Current Work",
    "Optional Next Step"
  ]

  defp body(titles),
    do:
      titles
      |> Enum.with_index(1)
      |> Enum.map_join("\n\n", fn {t, n} -> "#{n}. #{t}:\n   S#{n}." end)

  test "a compact summary is its widget, with its boundary's trigger, size and sections", ctx do
    File.write!(ctx.path, boundary("auto", 167_000) <> summary(body(@titles)))

    {:ok, %{entries: [_boundary, entry]}} = Transcripts.conversation(ctx.t, ctx.path)
    assert %{kind: "prompt", typed: "", injected: [], widget: widget} = entry
    assert %{v: 1, kind: "compact.summary", source: "framework", data: data} = widget
    assert widget.at == entry.at
    assert {data.trigger, data.pre_tokens, data.text} == {"auto", 167_000, entry.text}
    assert length(data.sections) == 9
    assert hd(data.sections) == %{title: "Primary Request and Intent", text: "S1."}
    # The release's lines after the summary are no part of its last section.
    assert List.last(data.sections) == %{title: "Optional Next Step", text: "S9."}

    # A part's summary has its own last two titles.
    part = List.replace_at(@titles, 7, "Work Completed")
    part = List.replace_at(part, 8, "Context for Continuing Work")
    File.write!(ctx.path, summary(body(part)))
    {:ok, %{entries: [entry]}} = Transcripts.conversation(ctx.t, ctx.path)
    assert %{trigger: nil, pre_tokens: nil, sections: [_ | _]} = entry.widget.data
  end

  test "a boundary's size after and its length are kept, nil when absent or no integer", ctx do
    for {more, kept} <- [
          {%{postTokens: 2_743, durationMs: 30_039}, {2_743, 30_039}},
          {%{}, {nil, nil}},
          {%{postTokens: "2743", durationMs: 1.5}, {nil, nil}}
        ] do
      File.write!(ctx.path, boundary("manual", 1_220, more) <> summary(body(@titles)))
      {:ok, %{entries: [line, entry]}} = Transcripts.conversation(ctx.t, ctx.path)

      for data <- [line.compact, entry.widget.data] do
        assert {data.post_tokens, data.duration_ms} == kept
        assert {data.trigger, data.pre_tokens} == {"manual", 1_220}
      end
    end
  end

  test "a summary with other titles splits; one with a broken numbering is shown whole", ctx do
    File.write!(ctx.path, summary(body(["Goal", "Errors and Fixes", "Next"])))
    {:ok, %{entries: [entry]}} = Transcripts.conversation(ctx.t, ctx.path)

    assert Enum.map(entry.widget.data.sections, & &1.title) == [
             "Goal",
             "Errors and Fixes",
             "Next"
           ]

    whole = [
      "No headings at all.",
      String.replace(body(@titles), "2. Key", "3. Key"),
      String.replace(body(@titles), "1. Primary", "0. Primary")
    ]

    for text <- whole do
      File.write!(ctx.path, summary(text))
      {:ok, %{entries: [entry]}} = Transcripts.conversation(ctx.t, ctx.path)
      assert %{kind: "compact.summary", data: %{sections: nil}} = entry.widget, text
    end
  end

  test "a prompt splits into typed text and a widget per injected block", ctx do
    text =
      InjectedTurns.read("task_notification") <>
        "\nFix the footer too.\n" <>
        InjectedTurns.read("subagent_handback") <>
        "\n<system-reminder>\nThe date changed.\n</system-reminder>"

    File.write!(ctx.path, prompt("u1", text) <> prompt("u2", "Plain."))

    {:ok, %{entries: [mixed, plain]}} = Transcripts.conversation(ctx.t, ctx.path)
    assert mixed.typed == "Fix the footer too."

    assert Enum.map(mixed.injected, & &1.kind) ==
             ~w(injected.task_notification injected.subagent_handback injected.system_reminder)

    assert {plain.typed, plain.injected} == {"Plain.", []}
    refute Map.has_key?(plain, :widget)
  end

  test "a summary that quotes a delivered message keeps its own widget", ctx do
    File.write!(ctx.path, summary(body(@titles) <> "\n   Done.\n\n[delivery d-1]"))
    delivery = %{v: 1, kind: "delivery.report", ref: "d-1", at: 5, source: "framework", data: %{}}
    widgets = fn uuids -> {:ok, Map.new(uuids, &{&1, delivery})} end

    {:ok, %{entries: [entry]}} = Transcripts.conversation(ctx.t, ctx.path, widgets: widgets)
    assert %{message: nil, widget: %{kind: "compact.summary"}} = entry
    # A joined entry that has a widget keeps it, whatever its `message`.
    kept = %{kind: "prompt", message: "d-1", widget: entry.widget}
    assert Transcripts.Fold.join([kept], %{"d-1" => delivery}) == [kept]
  end

  test "a delivered message's prompt gets its row's widget from the join", ctx do
    # The mark is the text's own last line; a mark the body quotes is no mark.
    text = "From app-api (report): Done, as [delivery d-0] asked.\n\n[delivery d-1]"
    File.write!(ctx.path, prompt("u1", text) <> prompt("u2", "See [delivery d-0]."))
    widget = %{v: 1, kind: "delivery.report", ref: "d-1", at: 5, source: "framework", data: %{}}
    test = self()

    widgets = fn uuids ->
      send(test, {:asked, uuids})
      {:ok, %{"d-1" => widget}}
    end

    {:ok, %{entries: [entry, quoted]}} =
      Transcripts.conversation(ctx.t, ctx.path, widgets: widgets)

    assert {entry.message, entry.widget} == {"d-1", widget}
    assert {quoted.message, Map.has_key?(quoted, :widget)} == {nil, false}
    assert_received {:asked, ["d-1"]}

    # The lookup's own outcome is the read's, and a bad option is refused by name.
    failed = fn _ -> {:unknown, :timeout} end
    assert Transcripts.conversation(ctx.t, ctx.path, widgets: failed) == {:unknown, :timeout}
    assert Transcripts.conversation(ctx.t, ctx.path, widgets: :no) == {:refused, {:bad, :widgets}}
  end
end
