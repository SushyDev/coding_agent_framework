defmodule CodingAgentFramework.Cli.CompactionStreamTest do
  # What a headless Claude Code writes on its stream and posts to its hooks around a compaction
  # (F-884): typed with and without instructions, automatic, failed, interrupted, blocked by a
  # hook, and cut by the process's death. It records the timeline, the transcript's lines and what
  # Claude Code's debug log says of compaction, and checks only that each case came to its end,
  # a failed one as a failure. Each way to end has a session of its own, so one that goes otherwise
  # spoils no other.
  # Tagged `cli: :record`, so `mix test.cli` leaves it out; run it with
  #
  #     CAF_CLI_RECORDS=<dir> mix test --only cli:record apps/caf_real/test/cli_compaction_stream_test.exs
  #
  # `CAF_CLAUDE=<path>` runs another release than the one devenv pins.
  use CodingAgentFramework.CliCase, async: true

  alias CodingAgentFramework.{ScriptedApi, StreamSession, TestHost, Timeline}

  @moduletag cli: :record

  @hold 120_000
  # The window the framework's own sessions have, and a context that is over its threshold, as in
  # `cli_compaction_pane_test.exs`.
  @window 300_000
  @full 290_000

  defp script do
    %{
      "work" => [{:text, "Noted."}],
      "full" => [{:usage, @full, {:text, "Full."}}],
      "after" => [{:text, "After."}]
    }
  end

  test "records a typed compaction, with and without instructions" do
    record!("typed", [{:hold, @hold, :summary}, :summary], fn ctx ->
      turn!(ctx, "go work")
      say(ctx, "/compact")
      # Claude Code says `compacting` again every 30 s: the answer is held until the second one,
      # or until the bound says there is none.
      again = await(ctx, fn new -> Enum.count(new, &compacting?/1) >= 2 end, 60_000)
      Timeline.add(ctx.timeline, :note, "the second compacting status", again)
      held(ctx)
      ScriptedApi.release(ctx.api)
      ended!(ctx)

      turn!(ctx, "go work")
      turn!(ctx, "/compact Keep the names.")
    end)
  end

  test "records an automatic compaction" do
    record!("auto", [{:hold, @hold, :summary}], fn ctx ->
      turn!(ctx, "go work")
      turn!(ctx, "go full")
      say(ctx, "go after")
      held(ctx)
      ScriptedApi.release(ctx.api)
      ended!(ctx)
    end)
  end

  test "records an automatic compaction that fails" do
    record!("auto-failed", [{:always, {:error, 400}}], fn ctx ->
      turn!(ctx, "go work")
      turn!(ctx, "go full")
      turn!(ctx, "go after")
      failed!(ctx)
    end)
  end

  # The first run asked for no summary after one full turn. This differs from the automatic one
  # above in the turn before alone; the debug log's lines say what Claude Code decided.
  test "records what a full context does after one turn alone" do
    record!("one-turn", [], fn ctx ->
      turn!(ctx, "go full")
      turn!(ctx, "go after")
    end)
  end

  test "records a typed compaction that fails" do
    record!("failed", [{:always, {:error, 400}}], fn ctx ->
      turn!(ctx, "go work")
      turn!(ctx, "/compact")
      failed!(ctx)
    end)
  end

  test "records a compaction an interrupt ends" do
    record!("interrupted", [{:hold, @hold, :summary}], fn ctx ->
      turn!(ctx, "go work")
      say(ctx, "/compact")
      held(ctx)
      request = %{subtype: "interrupt"}
      write(ctx, %{type: "control_request", request_id: "stop-1", request: request})
      ended!(ctx)
    end)
  end

  test "records a compaction a hook blocks" do
    record!("blocked", [], fn ctx ->
      turn!(ctx, "go work")
      turn!(ctx, "/compact BLOCKME")
    end)
  end

  test "records a compaction the process's death cuts" do
    record!("killed", [{:hold, @hold, :summary}], fn ctx ->
      turn!(ctx, "go work")
      say(ctx, "/compact")
      held(ctx)
      pid = StreamSession.os_pid(ctx.session)
      {_, 0} = System.cmd(TestHost.program!(:kill), ["-KILL", "#{pid}"])
      Timeline.add(ctx.timeline, :note, "killed", nil)
      assert await(ctx, fn new -> Enum.any?(new, &(&1.from == :exit)) end, 30_000)
    end)
  end

  # Runs `fun` on a session of its own, and prints the timeline however it ends.
  defp record!(name, compact, fun) do
    ctx = start!(name, compact)

    try do
      fun.(ctx)
    after
      finish(ctx)
    end
  end

  # A session in a folder of its own, its hooks posting to the test. `from` is the count of the
  # entries before the last line written: a wait reads only what came after it.
  defp start!(name, compact) do
    ctx = start_cli_home!(script(), compact: compact)
    timeline = start_supervised!(Timeline)
    hooks = Timeline.hooks(Timeline.listen!(timeline), "BLOCKME")
    settings = Path.join(ctx.home, "settings.json")
    File.write!(settings, JSON.encode!(%{hooks: hooks, autoCompactWindow: @window}))
    cwd = Path.join(ctx.home, "work")
    File.mkdir_p!(cwd)

    args =
      ~w(-p --verbose --input-format stream-json --output-format stream-json) ++
        ~w(--replay-user-messages --model sonnet --settings) ++
        [settings, "--debug-file", debug_file(ctx)]

    wrapper = Path.join(ctx.home, "bin/session")
    env = TestHost.program!(:env)

    vars =
      "'CLAUDE_CONFIG_DIR=#{config_dir(ctx, "one")}' 'HOME=#{cwd}' CLAUDE_CODE_MAX_RETRIES=1"

    File.write!(wrapper, "#!/bin/sh\nexec #{env} #{vars} '#{ctx.claude}' \"$@\"\n")
    File.chmod!(wrapper, 0o755)

    session =
      start_supervised!(
        {StreamSession, claude: wrapper, args: args, cwd: cwd, timeline: timeline}
      )

    Map.merge(ctx, %{name: name, timeline: timeline, session: session, project: "stream"})
  end

  defp say(ctx, text) do
    message = %{role: "user", content: [%{type: "text", text: text}]}
    write(ctx, %{type: "user", message: message, uuid: uuid()})
  end

  defp write(ctx, line) do
    Timeline.add(ctx.timeline, :stdin, line[:type], line)
    StreamSession.write(ctx.session, line)
  end

  defp turn!(ctx, text) do
    say(ctx, text)
    ended!(ctx)
  end

  # A line's end is its `result`; the bound is a loaded host's. The case stops where none comes:
  # the next line's wait would take a late one for its own.
  defp ended!(ctx) do
    result? = &String.starts_with?("#{&1.what}", "result")
    ended = await(ctx, fn new -> Enum.any?(new, result?) end, 120_000)
    Timeline.add(ctx.timeline, :note, "a result came", ended)
    assert ended, "no result within 120 s; the timeline is printed"
  end

  # The scripted failure ended the last line's compaction. On 2.1.322 a request the stand-in did
  # not know once turned it into a success.
  defp failed!(ctx) do
    results = for %{from: :stdout, data: %{"compact_result" => r}} <- since_said(ctx), do: r
    assert results == ["failed"]
  end

  # Waits until the model was asked for the summary, and notes the transcript's lines then.
  defp held(ctx) do
    asked = fn -> Enum.count(ScriptedApi.requests(ctx.api), &(&1.scenario == "compact")) end
    before = Process.get(:asked, 0)
    check = fn -> if asked.() > before, do: {:ok, asked.()}, else: {:not_yet, asked.()} end
    assert {:ok, n} = TestHost.await_or_timeout(check, TestHost.scaled(60_000))
    Process.put(:asked, n)

    Timeline.add(
      ctx.timeline,
      :note,
      "the summary is asked for; the transcript's lines",
      kinds(ctx)
    )
  end

  defp await(ctx, done?, ms) do
    check = fn ->
      if done?.(since_said(ctx)), do: {:ok, true}, else: {:not_yet, nil}
    end

    match?({:ok, true}, TestHost.await_or_timeout(check, ms))
  end

  # What came after the last user line was written.
  defp since_said(ctx) do
    ctx.timeline
    |> Timeline.entries()
    |> Enum.reverse()
    |> Enum.take_while(&(not (&1.from == :stdin and &1.what == "user")))
  end

  defp compacting?(entry), do: entry.from == :stdout and entry.data["status"] == "compacting"

  defp finish(ctx) do
    Timeline.add(ctx.timeline, :note, "the transcript's lines at the end", kinds(ctx))

    text =
      Timeline.text(ctx.timeline) <>
        "\n\n" <> asked(ctx) <> "\n\nthe debug log on compaction:\n" <> debug(ctx)

    path = record(ctx, "compaction-" <> ctx.name, text)
    IO.puts("\nF-884 #{ctx.name}: #{path}\n#{text}")
    if keep = System.get_env("CAF_CLI_RECORDS"), do: File.cp_r!(records_dir(ctx), keep)
  end

  defp debug_file(ctx), do: Path.join(ctx.home, "debug.txt")

  defp debug(ctx) do
    case File.read(debug_file(ctx)) do
      {:ok, text} ->
        for(
          line <- String.split(text, "\n"),
          line =~ ~r/compact/i,
          do: String.slice(line, 0, 400)
        )
        |> Enum.join("\n")

      {:error, reason} ->
        "not read: #{reason}"
    end
  end

  # Each transcript line's type, with a system line's or an attachment's own; a boundary's with
  # the names of what it says of the compaction.
  defp kinds(ctx) do
    for path <- Path.wildcard(Path.join(config_dir(ctx, "one"), "projects/*/*.jsonl")),
        line <- path |> File.read!() |> String.split("\n", trim: true),
        {:ok, %{} = e} <- [JSON.decode(line)],
        do:
          Enum.join(
            [e["type"] | List.wrap(e["subtype"] || get_in(e, ["attachment", "type"]))] ++
              Map.keys(e["compactMetadata"] || %{}),
            "/"
          )
  end

  defp uuid do
    <<a::32, b::16, _::4, c::12, _::2, d::14, e::48>> = :crypto.strong_rand_bytes(16)
    hex = &(&1 |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(&2, "0"))

    Enum.join(
      [hex.(a, 8), hex.(b, 4), hex.(0x4000 + c, 4), hex.(0x8000 + d, 4), hex.(e, 12)],
      "-"
    )
  end
end
