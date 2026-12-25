defmodule CodingAgentFramework.Cli.BackgroundOwnerTest do
  # Who started a background command, and what is left of it once its subagent ended (F-888).
  # A background subagent starts a `Bash` command and a `Monitor`, each a `sleep` far longer
  # than the test, and ends its own turn. It records:
  #
  #   - every hook body of the session, ordered to the second (`hooks-*`);
  #   - each process under the session's, with its group, start, and the file its output goes to
  #     (`processes-*`), read while the subagent runs and after its end;
  #   - the session file (`session-*`), and the subagent's own transcript (`subagent-*`).
  #
  # The checks hold only what the recording is for: the hook names the subagent and the task,
  # and the output file ties the task to a pid. Whether the command outlives the subagent is
  # recorded, not checked. The test's end ends the session, and its commands with it. Tagged
  # `cli: :record`, so `mix test.cli` leaves it out; run it with
  #
  #     CAF_CLI_RECORDS=<dir> mix test --only cli:record apps/caf_real/test/cli_background_owner_test.exs
  use CodingAgentFramework.CliCase, async: true

  alias CodingAgentFramework.Example.Run
  alias CodingAgentFramework.TestHost

  @moduletag cli: :record

  # Its stdin at end of file, as the framework asks of every background command.
  @command "exec </dev/null; sleep 1800"

  # Each request's scenario is its last `go <name>` text: the subagent's prompt names its own.
  defp script do
    agent = %{
      "description" => "Start two commands",
      "prompt" => "go worker",
      "subagent_type" => "general-purpose",
      "run_in_background" => true
    }

    bash = %{"command" => @command, "description" => "Sleep long", "run_in_background" => true}

    monitor = %{
      "command" => @command,
      "description" => "Watch nothing",
      "timeout_ms" => 1_800_000,
      "persistent" => false
    }

    %{
      "parked" => [{:tool, "Agent", agent}, {:text, "Agent started."}],
      "worker" => [{:tool, "Bash", bash}, {:tool, "Monitor", monitor}, {:text, "Worker done."}],
      "after" => [{:text, "After."}]
    }
  end

  test "records whose a background command is, and what its subagent's end leaves" do
    ctx = start_cli_tree!("owner", script())
    dir = Path.join(ctx.home, "bodies")
    File.mkdir_p!(dir)

    own = Path.join(config_dir(ctx, "one"), "settings.json")
    settings = JSON.decode!(File.read!(own))
    File.write!(own, JSON.encode!(Map.put(settings, "hooks", hooks(dir))))

    await_checkout!(ctx)
    op(ctx, :start_main, [ctx.project, ctx.main, "go parked", "sonnet"])
    answer_trust(ctx, ctx.main)

    # The subagent's Bash call, answered: its hook names the subagent, its response the task.
    started =
      await_body!(ctx, dir, "the subagent's Bash call answered", fn body ->
        body["hook_event_name"] == "PostToolUse" and body["tool_name"] == "Bash" and
          is_binary(body["agent_id"])
      end)

    record(ctx, "bash-answered", JSON.encode!(started))
    record(ctx, "processes-running", processes(ctx))

    await_body!(ctx, dir, "the subagent's end", fn body ->
      body["hook_event_name"] == "SubagentStop" and body["agent_id"] == started["agent_id"]
    end)

    # The subagent's end starts a turn of the session, so its second Stop is the parked state.
    # The main never reads idle meanwhile: a running command reads `working` (F-888, new-3).
    await_stops!(ctx, dir, 2)
    record_state(ctx, dir, "parked")

    # A turn of the session's own after that: its Stop lists what still runs.
    stops = stops(dir)
    type!(ctx, ctx.main, "go after")
    await_screen!(ctx, ctx.main, "After.", 180_000)

    await_stops!(ctx, dir, stops + 1)
    record_state(ctx, dir, "after")
    for {name, text} <- subagents(ctx), do: record(ctx, "subagent-#{name}", text)

    task = get_in(started, ["tool_response", "backgroundTaskId"])
    assert is_binary(task), "the call's response names no task: #{inspect(started)}"
    running = File.read!(Path.join(records_dir(ctx), "#{ctx.project}-processes-running.txt"))
    assert running =~ "#{task}.output", "no process writes to #{task}'s file:\n#{running}"
  end

  # Each hook keeps its body in a file of its own, so two at once never mix. `PreToolUse` also
  # allows the call, so no permission dialog asks. caf's own hooks run beside these.
  defp hooks(dir) do
    keep = "cat > \"$(mktemp '#{dir}/XXXXXXXX')\""
    allow = ~s|{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"allow"}}|
    hook = fn command -> [%{"hooks" => [%{"type" => "command", "command" => command}]}] end

    ~w(PostToolUse SubagentStart SubagentStop Stop)
    |> Map.new(&{&1, hook.(keep)})
    |> Map.put("PreToolUse", hook.(keep <> "; printf '%s' '#{allow}'"))
  end

  # The bodies kept so far, oldest first, each with the second its file was written as `at`. A file
  # still being written does not decode yet, and the next read takes it.
  defp bodies(dir) do
    for name <- File.ls!(dir),
        path = Path.join(dir, name),
        {:ok, body} <- [JSON.decode(File.read!(path))] do
      Map.put(body, "at", File.stat!(path, time: :posix).mtime)
    end
    |> Enum.sort_by(& &1["at"])
  end

  # The processes, the session file and every hook body so far, as the state `what` left them.
  defp record_state(ctx, dir, what) do
    record(ctx, "processes-#{what}", processes(ctx))
    record(ctx, "session-#{what}", session_file(ctx))
    record(ctx, "hooks-#{what}", Enum.map_join(bodies(dir), "\n", &JSON.encode!/1))
  end

  defp await_stops!(ctx, dir, count) do
    read = fn -> if stops(dir) >= count, do: {:ok, true}, else: {:not_yet, stops(dir)} end
    await!(ctx, "Stop number #{count}", read, 180_000)
  end

  defp stops(dir), do: Enum.count(bodies(dir), &(&1["hook_event_name"] == "Stop"))

  defp await_body!(ctx, dir, what, match) do
    await!(
      ctx,
      what,
      fn ->
        case Enum.find(bodies(dir), match) do
          nil -> {:not_yet, Enum.map(bodies(dir), & &1["hook_event_name"])}
          body -> {:ok, body}
        end
      end,
      180_000
    )
  end

  # Every process under the session's: pid, parent, group, start and command line, then where
  # its output goes (`lsof`, which reads it on Linux and on macOS alike).
  defp processes(ctx) do
    %{pid: root} = row(ctx, ctx.main)
    args = ["-A", "-o", "pid=,ppid=,pgid=,lstart=,args="]
    {out, 0} = System.cmd(TestHost.program!(:ps), args, env: [{"LC_ALL", "C"}])

    rows =
      for line <- String.split(out, "\n", trim: true),
          [pid, parent, rest] <- [String.split(line, ~r/\s+/, parts: 3, trim: true)],
          do: {String.to_integer(pid), String.to_integer(parent), rest}

    under(rows, [root], [])
    |> Enum.map_join("\n", fn {pid, parent, rest} ->
      "pid #{pid} parent #{parent} group #{rest}\n  output: #{output(pid)}"
    end)
  end

  defp under(_rows, [], found), do: Enum.reverse(found)

  defp under(rows, [pid | more], found) do
    children = Enum.filter(rows, &(elem(&1, 1) == pid))
    under(rows, more ++ Enum.map(children, &elem(&1, 0)), Enum.reverse(children, found))
  end

  defp output(pid) do
    args = ["-a", "-p", "#{pid}", "-d", "1", "-Fn"]
    {out, _} = System.cmd(TestHost.program!(:lsof), args, stderr_to_stdout: true)

    case Regex.run(~r/^n(.+)$/m, out) do
      [_, path] -> path
      nil -> "not read: #{inspect(out)}"
    end
  end

  defp session_file(ctx) do
    %{pid: pid, account: account} = row(ctx, ctx.main)

    case File.read(Path.join([config_dir(ctx, account), "sessions", "#{pid}.json"])) do
      {:ok, text} -> text
      {:error, why} -> "not read: #{why}"
    end
  end

  # The subagents' own files, by name: each holds its subagent's calls and their results.
  defp subagents(ctx) do
    %{session_id: id, account: account} = row(ctx, ctx.main)

    [config_dir(ctx, account), "projects/*", id, "subagents/*"]
    |> Path.join()
    |> Path.wildcard()
    |> Enum.filter(&File.regular?/1)
    |> Enum.map(&{Path.basename(&1), File.read!(&1)})
  end

  defp await_checkout!(ctx) do
    mains = Run.parts(ctx.run).mains

    await!(
      ctx,
      "the checkout",
      fn ->
        case CodingAgentFramework.Mains.checkout(mains, ctx.project) do
          {:ok, %{branch: "main"} = row} -> {:ok, inspect(row)}
          other -> {:not_yet, other}
        end
      end,
      120_000
    )
  end
end
