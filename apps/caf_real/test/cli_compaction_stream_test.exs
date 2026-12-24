defmodule CodingAgentFramework.Cli.CompactionStreamTest do
  # What a headless Claude Code writes on its stream and posts to its hooks around a compaction
  # (F-884): typed with and without instructions, automatic, failed, interrupted, blocked by a
  # hook, and cut by the process's death. It records the timeline and the transcript's lines, and
  # checks only that each case came to its end. Tagged `cli: :record`, so `mix test.cli` leaves it
  # out; run it with
  #
  #     CAF_CLI_RECORDS=<dir> mix test --only cli:record apps/caf_real/test/cli_compaction_stream_test.exs
  #
  # `CAF_CLAUDE=<path>` runs another release than the one devenv pins.
  use CodingAgentFramework.CliCase, async: true

  alias CodingAgentFramework.{ScriptedApi, StreamSession, TestHost, Timeline}

  @moduletag cli: :record

  @hold 120_000
  # Over the threshold of every window a session here can have (the setting below asks for 200k).
  @full 190_000

  defp script do
    %{
      "work" => [{:text, "Noted."}],
      "full" => [{:usage, @full, {:text, "Full."}}],
      "after" => [{:text, "After."}]
    }
  end

  test "records a typed compaction, with and without instructions" do
    ctx = start!("typed", [{:hold, @hold, :summary}, :summary])
    turn!(ctx, "go work")
    say(ctx, "/compact")
    # Claude Code says `compacting` again every 30 s (read in 2.1.322's bundle): the answer is
    # held until the second one, or until the bound says there is none.
    again = await(ctx, fn new -> Enum.count(new, &compacting?/1) >= 2 end, 60_000)
    Timeline.add(ctx.timeline, :note, "the second compacting status", again)
    held(ctx)
    ScriptedApi.release(ctx.api)
    ended(ctx)

    turn!(ctx, "go work")
    say(ctx, "/compact Keep the names.")
    ended(ctx)
    finish(ctx)
  end

  test "records an automatic compaction, and one that fails" do
    ctx = start!("auto", [{:hold, @hold, :summary}, {:error, 400}, {:error, 400}, {:error, 400}])
    turn!(ctx, "go full")
    say(ctx, "go after")
    held(ctx)
    ScriptedApi.release(ctx.api)
    ended(ctx)

    turn!(ctx, "go full")
    say(ctx, "go after")
    ended(ctx)
    finish(ctx)
  end

  test "records a compaction that fails, one interrupted and one a hook blocks" do
    ctx = start!("ends", [{:error, 400}, {:hold, @hold, :summary}])
    turn!(ctx, "go work")
    say(ctx, "/compact")
    ended(ctx)

    turn!(ctx, "go work")
    say(ctx, "/compact")
    held(ctx)

    write(ctx, %{
      type: "control_request",
      request_id: "stop-1",
      request: %{subtype: "interrupt"}
    })

    ended(ctx)
    ScriptedApi.release(ctx.api)

    turn!(ctx, "go work")
    say(ctx, "/compact BLOCKME")
    ended(ctx)
    finish(ctx)
  end

  test "records a compaction the process's death cuts" do
    ctx = start!("killed", [{:hold, @hold, :summary}])
    turn!(ctx, "go work")
    say(ctx, "/compact")
    held(ctx)
    pid = StreamSession.os_pid(ctx.session)
    {_, 0} = System.cmd(TestHost.program!(:kill), ["-KILL", "#{pid}"])
    Timeline.add(ctx.timeline, :note, "killed", nil)
    assert await(ctx, fn new -> Enum.any?(new, &(&1.from == :exit)) end, 30_000)
    finish(ctx)
  end

  # A session in a folder of its own, its hooks posting to the test. `from` is the count of the
  # entries before the last line written: a wait reads only what came after it.
  defp start!(name, compact) do
    ctx = start_cli_home!(script(), compact: compact)
    timeline = start_supervised!(Timeline)
    hooks = Timeline.hooks(Timeline.listen!(timeline), "BLOCKME")
    settings = Path.join(ctx.home, "settings.json")
    File.write!(settings, JSON.encode!(%{hooks: hooks, autoCompactWindow: 200_000}))
    cwd = Path.join(ctx.home, "work")
    File.mkdir_p!(cwd)

    args =
      ~w(-p --verbose --input-format stream-json --output-format stream-json) ++
        ~w(--replay-user-messages --model sonnet --settings) ++ [settings]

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
    assert ended(ctx), "no result:\n" <> Timeline.text(ctx.timeline)
  end

  # A turn's end is its `result`; the bound is a loaded host's. A compaction may end with none:
  # the timeline then says so, and the recording goes on.
  defp ended(ctx) do
    result? = &String.starts_with?("#{&1.what}", "result")
    ended = await(ctx, fn new -> Enum.any?(new, result?) end, 120_000)
    Timeline.add(ctx.timeline, :note, "a result came", ended)
    ended
  end

  # Waits until the model was asked for the summary, and notes the transcript's lines then.
  defp held(ctx) do
    asked = fn -> Enum.count(ScriptedApi.requests(ctx.api), &(&1.scenario == "compact")) end
    before = Process.get(:asked, 0)
    check = fn -> if asked.() > before, do: {:ok, asked.()}, else: {:not_yet, asked.()} end
    assert {:ok, n} = TestHost.await_or_timeout(check, 60_000), Timeline.text(ctx.timeline)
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
    text = Timeline.text(ctx.timeline)
    path = record(ctx, "compaction-" <> ctx.name, text)
    IO.puts("\nF-884 #{ctx.name}: #{path}\n#{text}")
    if keep = System.get_env("CAF_CLI_RECORDS"), do: File.cp_r!(records_dir(ctx), keep)
  end

  # Each transcript line's type, with a system line's or an attachment's own.
  defp kinds(ctx) do
    for path <- Path.wildcard(Path.join(config_dir(ctx, "one"), "projects/*/*.jsonl")),
        line <- path |> File.read!() |> String.split("\n", trim: true),
        {:ok, %{} = e} <- [JSON.decode(line)],
        do:
          Enum.join(
            [e["type"] | List.wrap(e["subtype"] || get_in(e, ["attachment", "type"]))],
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
