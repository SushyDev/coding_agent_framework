defmodule CodingAgentFramework.Cli.BackgroundCeilingTest do
  # Whether `CLAUDE_CODE_PRINT_BG_WAIT_CEILING_MS` ends the background work of a `-p` session whose
  # stdin stays open, as our delegates' does (F-893). A subagent in the background outlives a
  # ceiling of 5 s by far. The same session with its stdin at its end is the control: it shows
  # that the ceiling works at all in this release. Each case records every stream line with its
  # time, and a last line that says how the subagent ended. The test checks only that it ended.
  # Tagged `cli: :record`, so `mix test.cli` leaves it out; run it with
  #
  #     CAF_CLI_RECORDS=<dir> mix test --only cli:record \
  #       apps/caf_real/test/cli_background_ceiling_test.exs
  use CodingAgentFramework.CliCase, async: true

  alias CodingAgentFramework.TestHost

  @moduletag cli: :record

  @ceiling 5_000
  @wait 240_000

  # The subagent's prompt names its own scenario, whose one call takes 40 s.
  defp script do
    agent = %{
      "description" => "Wait a while",
      "prompt" => "go slow",
      "subagent_type" => "general-purpose",
      "run_in_background" => true
    }

    sleep = %{"command" => "sleep 40", "description" => "Wait forty seconds"}

    %{
      "ceiling" => [{:tool, "Agent", agent}, {:text, "It runs."}],
      "slow" => [{:tool, "Bash", sleep}, {:text, "Slept."}]
    }
  end

  for stdin <- [:open, :closed] do
    test "records how a background subagent ends past the ceiling, stdin #{stdin}" do
      stdin = unquote(stdin)
      env = [{"CLAUDE_CODE_PRINT_BG_WAIT_CEILING_MS", "#{@ceiling}"}]
      ctx = start_cli_home!(script(), env: env)
      port = session!(ctx, stdin)
      lines = until_ended(port, System.monotonic_time(:millisecond), "", [])
      save!(ctx, "background-ceiling-#{stdin}.jsonl", lines)

      assert {_, _, "ended " <> _} = List.last(lines), "the subagent's end was not seen"
    end
  end

  # The flags a delegate's stream has. The test's port holds an open stdin open; a closed one is a
  # file with the one message, so it ends after it.
  defp session!(ctx, stdin) do
    cwd = Path.join(ctx.home, "work")
    File.mkdir_p!(cwd)
    message = %{type: "user", message: %{role: "user", content: "go ceiling"}}
    line = JSON.encode!(message) <> "\n"
    file = Path.join(ctx.home, "message.jsonl")
    File.write!(file, line)

    args =
      ~w(-p --verbose --model sonnet --input-format stream-json --output-format stream-json
         --allowedTools Bash,Agent)

    {program, args} =
      case stdin do
        :open ->
          {ctx.claude, args}

        :closed ->
          {"/bin/sh", ["-c", ~s(f=$1; shift; exec "$@" < "$f"), "sh", file, ctx.claude | args]}
      end

    env = [
      {~c"CLAUDE_CONFIG_DIR", String.to_charlist(config_dir(ctx, "one"))},
      {~c"HOME", String.to_charlist(cwd)}
    ]

    port =
      Port.open({:spawn_executable, program}, [
        :binary,
        :exit_status,
        args: args,
        cd: cwd,
        env: env,
        line: 65_536
      ])

    {:os_pid, pid} = Port.info(port, :os_pid)
    on_exit(fn -> TestHost.kill("#{pid}") end)
    if stdin == :open, do: Port.command(port, line)
    port
  end

  # Every line as `{ms, kind, text}`, up to the subagent's end, the program's exit or the wait's
  # end, which is the last one.
  defp until_ended(port, t0, part, lines) do
    ms = System.monotonic_time(:millisecond) - t0

    receive do
      {^port, {:data, {:noeol, text}}} ->
        until_ended(port, t0, part <> text, lines)

      {^port, {:data, {:eol, text}}} ->
        text = part <> text
        lines = [{ms, "line", text} | lines]

        case JSON.decode(text) do
          {:ok, %{"type" => "system", "subtype" => "task_notification", "status" => status}} ->
            Enum.reverse([{ms, "end", "ended #{status}"} | lines])

          _ ->
            until_ended(port, t0, "", lines)
        end

      {^port, {:exit_status, status}} ->
        Enum.reverse([{ms, "end", "ended by the program's exit #{status}"} | lines])
    after
      max(@wait - ms, 0) -> Enum.reverse([{ms, "end", "not seen in #{@wait} ms"} | lines])
    end
  end

  defp save!(ctx, name, lines) do
    dir = System.get_env("CAF_CLI_RECORDS") || Path.join(ctx.home, "records")
    File.mkdir_p!(dir)
    text = Enum.map_join(lines, "\n", fn {ms, kind, text} -> "#{ms}\t#{kind}\t#{text}" end)
    File.write!(Path.join(dir, name), text <> "\n")
  end
end
