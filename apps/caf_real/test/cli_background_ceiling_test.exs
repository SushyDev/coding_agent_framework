defmodule CodingAgentFramework.Cli.BackgroundCeilingTest do
  # Whether `CLAUDE_CODE_PRINT_BG_WAIT_CEILING_MS` ends the background work of a `-p` session whose
  # stdin stays open, as our delegates' does (F-893). A subagent in the background outlives a
  # ceiling of 5 s by far. The same session with its stdin at its end is the control: it shows
  # that the ceiling works at all in this release. Each case records every stream line with its
  # time, and a last line that says how the subagent ended. The test checks that it ended, and not
  # before the ceiling could act: a case that ends sooner shows nothing of the ceiling, so it
  # fails and prints the end of its stream.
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

    # 2.1.322 refuses a `sleep` that stands alone, and the subagent would end at once.
    slow = %{
      "command" => "timeout 40 tail -f /dev/null || true",
      "description" => "Wait forty seconds"
    }

    %{
      "ceiling" => [{:tool, "Agent", agent}, {:text, "It runs."}],
      "slow" => [{:tool, "Bash", slow}, {:text, "Slept."}]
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

      {ms, "end", how} = List.last(lines)
      assert "ended " <> _ = how, "the subagent's end was not seen: #{how}\n#{tail(lines)}"

      assert ms >= @ceiling,
             "#{how} after #{ms} ms, before the ceiling of #{@ceiling} ms could act\n#{tail(lines)}"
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
  # end, which is the last one. A subagent that ends before its session's first result line is
  # followed up to that line, which may say why; the end keeps its own time.
  defp until_ended(port, t0, part, lines, ended \\ nil) do
    receive do
      {^port, {:data, {:noeol, text}}} ->
        until_ended(port, t0, part <> text, lines, ended)

      {^port, {:data, {:eol, text}}} ->
        ms = since(t0)
        text = part <> text
        lines = [{ms, "line", text} | lines]

        ended =
          case event(text) do
            %{"subtype" => "task_notification", "task_id" => id, "status" => status} ->
              ended || if(id == subagent(lines), do: {ms, "end", "ended #{status}"})

            _ ->
              ended
          end

        if ended && Enum.any?(lines, &result?/1),
          do: Enum.reverse([ended | lines]),
          else: until_ended(port, t0, "", lines, ended)

      {^port, {:exit_status, status}} ->
        Enum.reverse([
          ended || {since(t0), "end", "ended by the program's exit #{status}"} | lines
        ])
    after
      max(@wait - since(t0), 0) ->
        Enum.reverse([ended || {since(t0), "end", "not seen in #{@wait} ms"} | lines])
    end
  end

  # Read once a line is here: read before the wait, it would be the time of the line before.
  defp since(t0), do: System.monotonic_time(:millisecond) - t0

  defp event(text) do
    case JSON.decode(text) do
      {:ok, %{} = event} -> event
      _ -> %{}
    end
  end

  # The subagent's task. Its own `Bash` call is a task too, which ends before it does.
  defp subagent(lines) do
    Enum.find_value(lines, fn {_ms, _kind, text} ->
      case event(text) do
        %{"subtype" => "task_started", "task_type" => "local_agent", "task_id" => id} -> id
        _ -> nil
      end
    end)
  end

  defp result?({_ms, _kind, text}), do: match?(%{"type" => "result"}, event(text))

  # The last 20 lines that can say why: the turn's and the subagent's messages, what the stream
  # says of the task, the results, and any line that is no JSON.
  defp tail(lines) do
    lines
    |> Enum.filter(fn {_ms, _kind, text} -> says_why?(event(text)) end)
    |> Enum.take(-20)
    |> Enum.map_join("\n", fn {ms, _kind, text} -> "#{ms} ms  #{String.slice(text, 0, 1_500)}" end)
  end

  defp says_why?(%{"type" => type}) when type in ~w(assistant user result), do: true
  defp says_why?(%{"subtype" => "task_" <> _}), do: true
  defp says_why?(event), do: event == %{}

  defp save!(ctx, name, lines) do
    dir = System.get_env("CAF_CLI_RECORDS") || Path.join(ctx.home, "records")
    File.mkdir_p!(dir)
    text = Enum.map_join(lines, "\n", fn {ms, kind, text} -> "#{ms}\t#{kind}\t#{text}" end)
    File.write!(Path.join(dir, name), text <> "\n")
  end
end
