defmodule CodingAgentFramework.Cli.ClosedHookTest do
  # What the pinned Claude Code writes about a tool call that a node's closed hook refused, that a
  # person interrupted, or that a killed process left, and about a permission request that both a
  # hook and the screen answered (F-891's new-13 and new-14). The scripted server plays the
  # model, with placeholder logins. The tests record the transcript's lines and assert only that
  # each case came about, so a release that writes other lines is recorded too. Tagged
  # `cli: :record`, so `mix test.cli` leaves them out; run them with
  #
  #     CAF_CLI_RECORDS=<dir> mix test --only cli:record apps/caf_real/test/cli_closed_hook_test.exs
  #
  # Each case has a file of its own, `closedhook-<case>.txt`: its summary, then each line with the
  # ms it was first read at. `closedhook-<test>.txt` holds the summaries of one test.
  use CodingAgentFramework.CliCase, async: true

  alias CodingAgentFramework.TestHost

  @moduletag cli: :record

  # How often the watcher reads the transcripts and marks: the error of each measured time.
  @every 10

  setup do
    ctx = Map.put(start_cli_home!(&script/1), :project, "closedhook")
    trust!(ctx)

    on_exit(fn ->
      # The panes of this test, on its own tmux server; one with no server left answers an error.
      System.cmd(TestHost.program!(:tmux), socket(ctx) ++ ["kill-server"], stderr_to_stdout: true)
      records = CodingAgentFramework.RealCase.records_dir(ctx)
      keep = System.get_env("CAF_CLI_RECORDS")
      if keep && File.dir?(records), do: File.cp_r!(records, keep)
    end)

    {:ok, ctx}
  end

  # new-13, the first and the third fact, and where a subagent's call has its line.
  test "a hook's refusal, by each way a closed hook refuses", ctx do
    results =
      for {name, hook} <- refusals() do
        root = root(ctx.home, name)
        hooks = %{"PreToolUse" => [%{"matcher" => "Bash", "hooks" => [command!(root, hook)]}]}
        {id, args} = session!(root, hooks, ["Bash", "Agent"])
        watcher = watch(ctx, name)
        out = finish(open!(ctx, root, ["-p", "go #{name}" | args]), 180_000)
        File.write!(Path.join(root, "stream.jsonl"), out)
        seen = seen(watcher)
        lines = results(seen)

        summary = %{
          ran: is_map_key(seen.marks, "started"),
          results: lines,
          ms_from_hook_end: for(l <- lines, at = seen.marks["hook-end"], do: l.at - at)
        }

        keep!(ctx, name, id, summary, seen)
      end

    keep_all!(ctx, "refusals", results)
    for {name, r} <- results, do: assert(r.results != [], "#{name} wrote no result line")
  end

  # new-13, the second fact. An interrupt while the hook still holds the call is the same key, but
  # that call never ran.
  test "a call a person interrupts, while it runs and while its hook holds it", ctx do
    results =
      for {name, hook, mark} <- interrupts() do
        root = root(ctx.home, name)

        hooks =
          if hook,
            do: %{"PreToolUse" => [%{"matcher" => "Bash", "hooks" => [command!(root, hook)]}]},
            else: %{}

        {id, args} = session!(root, hooks, ["Bash"])
        watcher = watch(ctx, name)
        pane!(ctx, name, root, ["go #{name}" | args])
        await_pane!(ctx, name, "the mark #{mark}", fn -> seen(watcher).marks[mark] end)
        keys!(ctx, name, ["Escape"])
        ended = await(fn -> found(results(seen(watcher))) end, 60_000)
        seen = seen(watcher)

        summary = %{
          ran: is_map_key(seen.marks, "started"),
          line_came: ended != :none,
          results: results(seen),
          screen: capture(ctx, name)
        }

        keep!(ctx, name, id, summary, seen)
      end

    keep_all!(ctx, "interrupts", results)
  end

  # new-13, the fourth fact: the process ends in the middle of a call, and is resumed.
  test "what a resume writes for a call that was cut", ctx do
    results =
      for {name, hook, mark, signal, how} <- cuts() do
        root = root(ctx.home, name)

        hooks =
          if hook,
            do: %{"PreToolUse" => [%{"matcher" => "Bash", "hooks" => [command!(root, hook)]}]},
            else: %{}

        {id, args} = session!(root, hooks, ["Bash"])
        watcher = watch(ctx, name)
        port = open!(ctx, root, ["-p", "go #{name}" | args])
        {:os_pid, pid} = Port.info(port, :os_pid)
        ready = fn -> seen(watcher) |> ready?(mark, name != "cut-at-once") |> found() end
        started = await(ready, 120_000)
        TestHost.kill(pid, signal)
        out = finish(port, 60_000)
        assert started != :none, "#{name}: no mark #{mark} and line before the cut:\n#{out}"

        # The process is gone, so what the watcher reads from now on is the resume's.
        cut = seen(watcher)
        settings = Path.join(root, "settings.json")
        again = ["--resume", id, "--settings", settings, "--permission-mode", "default"]

        said =
          case how do
            :print ->
              finish(open!(ctx, root, ["-p", "go after" | again]), 180_000)

            :pane ->
              pane!(ctx, name, root, ["go after" | again])
              await_pane!(ctx, name, "Back.", fn -> capture(ctx, name) =~ "Back." end)
              capture(ctx, name)
          end

        seen = seen(watcher)
        new = %{seen | lines: seen.lines -- cut.lines}

        summary = %{
          ran: is_map_key(cut.marks, "started"),
          before: results(cut),
          resumed: results(new),
          resumed_kinds: Enum.map(new.lines, fn {_, file, line} -> {file, kind(line)} end),
          no_session: said =~ "No conversation found"
        }

        # Cut before the call's line, the transcript may hold no conversation, though it has other
        # lines: nothing to resume, and that is a reading too.
        assert new.lines != [] or (name == "cut-at-once" and summary.no_session),
               "#{name}: the resume wrote no line:\n#{said}"

        keep!(ctx, name, id, summary, seen)
      end

    keep_all!(ctx, "cuts", results)
  end

  # new-14: a held `PermissionRequest` hook and the dialog on the screen, answered by one or both.
  # `connection` is what the hook's server saw: whether Claude Code had closed the request before
  # the answer was written, and after.
  test "a permission request that a hook and the screen answer", ctx do
    results =
      for {name, steps} <- permissions() do
        root = root(ctx.home, name)
        url = hold!()
        hook = %{"type" => "http", "url" => url, "timeout" => 300}
        hooks = %{"PermissionRequest" => [%{"matcher" => "*", "hooks" => [hook]}]}
        {id, args} = session!(root, hooks, [])
        watcher = watch(ctx, name)
        pane!(ctx, name, root, ["go #{name}" | args])
        await_pane!(ctx, name, "the dialog", fn -> capture(ctx, name) =~ ~r/❯ 1\. Yes/ end)
        assert_receive {:held, hold, asked}, TestHost.scaled(60_000)

        connection =
          Enum.flat_map(steps, fn
            {:key, key} ->
              keys!(ctx, name, [key])
              []

            {:hook, answer} ->
              send(hold, {:answer, self(), answer})
              assert_receive {:answered, ^hold, saw}, TestHost.scaled(10_000)
              [saw]

            :line ->
              [line: await(fn -> found(results(seen(watcher))) end, 60_000) != :none]

            :screen ->
              [screen: capture(ctx, name)]
          end)

        ended = await(fn -> found(results(seen(watcher))) end, 60_000)
        seen = seen(watcher)

        summary = %{
          ran: is_map_key(seen.marks, "started"),
          line_came: ended != :none,
          connection: connection,
          results: results(seen),
          kinds: Enum.map(seen.lines, fn {_, file, line} -> {file, kind(line)} end),
          asked: asked
        }

        keep!(ctx, name, id, summary, seen)
      end

    keep_all!(ctx, "permissions", results)
  end

  # The cases

  # `body:` the hook's script, `failure:` its `onFailure`, `timeout:` in seconds, `path:` a program
  # that is not there. `exit1-continue` is today's hook, which lets the call run.
  defp refusals do
    deny = %{
      hookSpecificOutput: %{
        hookEventName: "PreToolUse",
        permissionDecision: "deny",
        permissionDecisionReason: "Refused by the hook."
      }
    }

    [
      {"exit2", body: "echo 'Refused by the hook.' >&2\n@end\nexit 2"},
      {"exit1-block", body: "echo 'Refused by the hook.' >&2\n@end\nexit 1", failure: "block"},
      {"missing-block", path: "/nonexistent/caf-hook", failure: "block"},
      {"timeout-block", body: "@sleep 20", failure: "block", timeout: 2},
      {"json-deny", body: "echo '#{JSON.encode!(deny)}'\n@end"},
      {"exit1-continue", body: "@end\nexit 1"},
      {"subagent-exit2", body: "echo 'Refused by the hook.' >&2\n@end\nexit 2"}
    ]
  end

  # Each with its hook, and the mark after which the person presses Escape.
  defp interrupts do
    [
      {"interrupt-running", nil, "started"},
      {"interrupt-in-hook", [body: "@begin\n@sleep 30"], "hook-begin"}
    ]
  end

  # Each with its hook, the mark after which the process gets the signal, and how it is resumed.
  # The signal waits for the call's own line too: a headless process writes its transcript a moment
  # after the call began. `cut-at-once` does not wait, so it may leave no session to resume.
  defp cuts do
    [
      {"cut-running", nil, "started", "-KILL", :print},
      {"cut-at-once", nil, "started", "-KILL", :print},
      {"cut-term", nil, "started", "-TERM", :print},
      {"cut-in-hook", [body: "@begin\n@sleep 20"], "hook-begin", "-KILL", :print},
      {"cut-pane", nil, "started", "-KILL", :pane}
    ]
  end

  # What answers, in turn. `:line` waits for the call's line, so the next answer is surely late.
  # In `hold-cut` the hook's connection ends with no answer, as when a node restarts.
  defp permissions do
    [
      {"hook-allow", [hook: :allow]},
      {"hook-deny", [hook: :deny]},
      {"yes-then-deny", [key: "Enter", hook: :deny]},
      {"no-then-allow", [key: "Escape", hook: :allow]},
      {"yes-late-deny", [{:key, "Enter"}, :line, {:hook, :deny}]},
      {"hold-cut", [{:hook, :cut}, :screen, {:key, "Enter"}]}
    ]
  end

  # One scenario per case, named as the case, and `after` for each resume.
  defp script(home) do
    mark = fn name -> ": > '#{Path.join(marks(root(home, name)), "started")}'" end
    bash = &{:tool, "Bash", %{command: &1, description: "Mark that the call runs"}}
    long = &"#{mark.(&1)}; #{TestHost.program!(:sleep)} #{&2}"

    short =
      for {name, _} <- refusals() ++ permissions(),
          do: {name, [bash.(mark.(name)), {:text, "Done."}]}

    interrupted = for {name, _, _} <- interrupts(), do: {name, [bash.(long.(name, 60))]}
    cut = for {name, _, _, _, _} <- cuts(), do: {name, [bash.(long.(name, 20))]}

    agent = %{
      description: "Make one call",
      prompt: "go sub",
      subagent_type: "general-purpose",
      run_in_background: false
    }

    (short ++ interrupted ++ cut)
    |> Map.new()
    |> Map.merge(%{
      "subagent-exit2" => [{:tool, "Agent", agent}, {:text, "Done."}],
      "sub" => [bash.(mark.("subagent-exit2")), {:text, "Sub done."}],
      "after" => [{:text, "Back."}]
    })
  end

  # A case's folder, with `work`, its working directory. The prefix keeps one case's project folder
  # from ending as another's does.
  defp root(home, name), do: Path.join(home, "c-#{name}")

  # Where the case's hook and call write their marks: in the working directory, since a write
  # outside it asks for a permission of its own.
  defp marks(root), do: Path.join([root, "work", "marks"])

  # Marks every case's folder trusted, so no dialog asks. Before the first launch: a running Claude
  # Code writes this file whole, and would take back what is written beside it.
  defp trust!(ctx) do
    names = Enum.map(refusals() ++ interrupts() ++ cuts() ++ permissions(), &elem(&1, 0))
    own = Path.join(config_dir(ctx, "one"), ".claude.json")
    state = JSON.decode!(File.read!(own))

    trusted =
      Map.new(
        names,
        &{Path.join(root(ctx.home, &1), "work"), %{"hasTrustDialogAccepted" => true}}
      )

    projects = Map.merge(state["projects"] || %{}, trusted)
    File.write!(own, JSON.encode!(Map.put(state, "projects", projects)))
  end

  # Makes the case's folders and settings.
  # Answers the session's id and the arguments every launch of it has.
  defp session!(root, hooks, allow) do
    work = Path.join(root, "work")
    File.mkdir_p!(work)
    File.mkdir_p!(marks(root))
    settings = Path.join(root, "settings.json")
    json = %{"hooks" => hooks, "permissions" => %{"allow" => allow}}
    File.write!(settings, JSON.encode!(json))

    id = uuid()
    {id, ["--session-id", id, "--settings", settings, "--permission-mode", "default"]}
  end

  defp uuid do
    <<a::binary-size(4), b::binary-size(2), _::4, c::12, _::2, d::14, e::binary-size(6)>> =
      :crypto.strong_rand_bytes(16)

    [a, b, <<4::4, c::12>>, <<2::2, d::14>>, e]
    |> Enum.map_join("-", &Base.encode16(&1, case: :lower))
  end

  # A command hook. In its body `@begin` and `@end` write the marks `hook-begin` and `hook-end`.
  defp command!(root, hook) do
    path = hook[:path] || script!(root, hook[:body])
    entry = %{"type" => "command", "command" => path, "timeout" => hook[:timeout] || 120}
    if hook[:failure], do: Map.put(entry, "onFailure", hook[:failure]), else: entry
  end

  defp script!(root, body) do
    marks = marks(root)
    File.mkdir_p!(marks)
    path = Path.join(root, "hook.sh")

    body =
      body
      |> String.replace("@begin", ": > '#{marks}/hook-begin'")
      |> String.replace("@end", ": > '#{marks}/hook-end'")
      |> String.replace("@sleep", TestHost.program!(:sleep))

    File.write!(
      path,
      "#!#{TestHost.program!(:sh)}\n#{TestHost.program!(:cat)} >/dev/null\n#{body}\n"
    )

    File.chmod!(path, 0o755)
    path
  end

  # The held hook

  # A server for one held `PermissionRequest`. It tells this test of the request, then waits for
  # its answer: `:allow`, `:deny`, or `:cut`, which closes the connection with none.
  defp hold! do
    test = self()
    options = [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}]
    {:ok, listen} = :gen_tcp.listen(0, options)
    {:ok, port} = :inet.port(listen)

    spawn_link(fn ->
      with {:ok, socket} <- :gen_tcp.accept(listen, 300_000),
           {:ok, asked} <- request(socket, "") do
        send(test, {:held, self(), asked})

        receive do
          {:answer, from, answer} -> send(from, {:answered, self(), respond(socket, answer)})
        after
          300_000 -> :ok
        end
      end
    end)

    "http://127.0.0.1:#{port}/permission"
  end

  defp request(socket, read) do
    with [head, body] <- String.split(read, "\r\n\r\n", parts: 2),
         [_, length] = Regex.run(~r/content-length: *(\d+)/i, head),
         true <- byte_size(body) >= String.to_integer(length) do
      {:ok, body}
    else
      _ -> with {:ok, more} <- :gen_tcp.recv(socket, 0, 30_000), do: request(socket, read <> more)
    end
  end

  defp respond(socket, :cut), do: %{closed: :gen_tcp.close(socket)}

  defp respond(socket, answer) do
    decision =
      case answer do
        :allow -> %{behavior: "allow"}
        :deny -> %{behavior: "deny", message: "Denied by the hook."}
      end

    body =
      JSON.encode!(%{
        hookSpecificOutput: %{hookEventName: "PermissionRequest", decision: decision}
      })

    head =
      "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\n" <>
        "content-length: #{byte_size(body)}\r\nconnection: close\r\n\r\n"

    before = peer(socket, 0)
    wrote = :gen_tcp.send(socket, head <> body)
    %{answer: answer, before: before, wrote: wrote, after: peer(socket, 2_000)}
  end

  # Whether the other side still has the connection open.
  defp peer(socket, ms) do
    case :gen_tcp.recv(socket, 0, ms) do
      {:error, :timeout} -> :open
      {:error, reason} -> reason
      {:ok, _} -> :sent_more
    end
  end

  # What was written, and when

  # A process that reads the case's marks and transcripts, a subagent's too, every `@every` ms, and
  # keeps when it first saw each mark and line.
  defp watch(ctx, name) do
    projects = Path.join([config_dir(ctx, "one"), "projects", "*-c-#{name}-work"])
    marks = marks(root(ctx.home, name))
    spawn_link(fn -> watch_loop(projects, marks, %{marks: %{}, sizes: %{}, lines: []}) end)
  end

  defp watch_loop(projects, marks, seen) do
    now = System.monotonic_time(:millisecond)
    found = Map.new(Path.wildcard(Path.join(marks, "*")), &{Path.basename(&1), now})
    seen = %{seen | marks: Map.merge(found, seen.marks)}

    seen =
      Enum.reduce(Path.wildcard(Path.join(projects, "**/*.jsonl")), seen, fn path, seen ->
        # Only whole lines: the rest of one being written is read the next time.
        whole = path |> File.read!() |> String.split("\n") |> Enum.drop(-1)
        new = Enum.drop(whole, Map.get(seen.sizes, path, 0))
        file = if path =~ "/subagents/", do: :subagent, else: :main

        %{
          seen
          | sizes: Map.put(seen.sizes, path, length(whole)),
            lines: seen.lines ++ Enum.map(new, &{now, file, &1})
        }
      end)

    receive do
      {:seen, from} -> send(from, {:seen, self(), Map.take(seen, [:marks, :lines])})
    after
      @every -> :ok
    end

    watch_loop(projects, marks, seen)
  end

  # What the watcher has seen, read once more after this call, so it holds all that is there now.
  defp seen(watcher) do
    for _ <- 1..2 do
      send(watcher, {:seen, self()})
      receive do: ({:seen, ^watcher, seen} -> seen), after: (30_000 -> flunk("no watcher"))
    end
    |> List.last()
  end

  # Whether the mark is there, and with it, when asked, the line that holds the call.
  defp ready?(seen, mark, line?) do
    seen.marks[mark] != nil and
      (not line? or Enum.any?(seen.lines, fn {_, _, line} -> line =~ ~s("type":"tool_use") end))
  end

  # The lines that hold a tool's result: which transcript, the denial's kind, the text, and the
  # line's own fields, by which a node would tell a refusal from a call that ran.
  defp results(seen) do
    for {at, file, line} <- seen.lines,
        {:ok, %{"type" => "user", "message" => %{"content" => [_ | _] = blocks}} = e} <-
          [JSON.decode(line)],
        %{"type" => "tool_result"} = block <- blocks do
      %{
        at: at,
        file: file,
        denial: e["toolDenialKind"],
        error: block["is_error"],
        content: block["content"],
        result: e["toolUseResult"],
        fields: Map.keys(e)
      }
    end
  end

  defp kind(line) do
    case JSON.decode(line) do
      {:ok, %{"type" => "attachment", "attachment" => %{"type" => t}}} -> "attachment #{t}"
      {:ok, %{"type" => "system", "subtype" => t}} -> "system #{t}"
      {:ok, %{"type" => t}} -> t
      _ -> "-"
    end
  end

  defp keep!(ctx, name, id, summary, seen) do
    lines = Enum.map_join(seen.lines, "\n", fn {at, file, line} -> "#{at} #{file} #{line}" end)
    marks = inspect(seen.marks)
    record(ctx, name, "session #{id}\n#{print(summary)}\nmarks #{marks}\n\n#{lines}\n")
    {name, summary}
  end

  defp keep_all!(ctx, test, results) do
    text = Enum.map_join(results, "\n\n", fn {name, r} -> "#{name}\n#{print(r)}" end)
    record(ctx, test, text <> "\n")
    IO.puts("\nF-891 measured, #{test}:\n" <> text)
  end

  defp print(term), do: inspect(term, pretty: true, limit: :infinity, printable_limit: 4_000)

  defp found(empty) when empty in [nil, false, []], do: {:not_yet, empty}
  defp found(value), do: {:ok, value}

  # What `check` found within `ms`, or `:none`: a line that never comes is a reading too.
  defp await(check, ms) do
    case TestHost.await_or_timeout(check, TestHost.scaled(ms)) do
      {:ok, value} -> value
      _ -> :none
    end
  end

  # The CLI

  # The variables of a launch: the test's own home and account `one`'s config directory. Every
  # variable of this VM that names Claude Code is left out, so nothing reaches a config directory
  # that is not the test's.
  defp own(ctx) do
    [
      {"HOME", ctx.home},
      {"CLAUDE_CONFIG_DIR", config_dir(ctx, "one")},
      {"DISABLE_AUTOUPDATER", "1"}
    ]
  end

  defp foreign do
    for {key, _} <- System.get_env(), String.starts_with?(key, ["CLAUDE", "ANTHROPIC"]), do: key
  end

  # A headless run in the case's folder. The shell and the launch script each `exec`, so the
  # port's process is Claude Code's own.
  defp open!(ctx, root, args) do
    env =
      Enum.map(foreign(), &{String.to_charlist(&1), false}) ++
        Enum.map(own(ctx), fn {k, v} -> {String.to_charlist(k), String.to_charlist(v)} end)

    argv = ["-c", "exec \"$0\" \"$@\" </dev/null", ctx.claude | args]

    Port.open({:spawn_executable, TestHost.program!(:sh)}, [
      :binary,
      :exit_status,
      :stderr_to_stdout,
      args: argv ++ ["--output-format", "stream-json", "--verbose"],
      cd: Path.join(root, "work"),
      env: env
    ])
  end

  # What the run wrote until it ended. Past `ms` it is ended by its own pid, and the test fails.
  defp finish(port, ms),
    do: finish(port, "", System.monotonic_time(:millisecond) + TestHost.scaled(ms))

  defp finish(port, acc, deadline) do
    receive do
      {^port, {:data, data}} -> finish(port, acc <> data, deadline)
      {^port, {:exit_status, _}} -> acc
    after
      max(deadline - System.monotonic_time(:millisecond), 0) ->
        with {:os_pid, pid} <- Port.info(port, :os_pid), do: TestHost.kill(pid, "-KILL")
        flunk("claude -p did not end in time:\n#{acc}")
    end
  end

  # An interactive run in a pane of the test's own tmux server.
  defp pane!(ctx, name, root, args) do
    command =
      [TestHost.program!(:env)] ++
        Enum.flat_map(foreign(), &["-u", &1]) ++
        Enum.map(own(ctx), fn {k, v} -> "#{k}=#{v}" end) ++ [ctx.claude | args]

    size = ["-x", "180", "-y", "50", "-c", Path.join(root, "work")]
    tmux!(ctx, ["-f", "/dev/null", "new-session", "-d", "-s", name] ++ size ++ command)
  end

  defp keys!(ctx, name, keys), do: tmux!(ctx, ["send-keys", "-t", "=#{name}:" | keys])

  defp tmux!(ctx, args) do
    {out, code} =
      System.cmd(TestHost.program!(:tmux), socket(ctx) ++ args, stderr_to_stdout: true)

    assert code == 0, "tmux #{hd(args)}: #{out}"
    :ok
  end

  defp socket(ctx), do: ["-S", Path.join(ctx.home, "tmux.sock")]

  # Waits until `check` finds something, or fails with the pane's screen.
  defp await_pane!(ctx, name, what, check) do
    if await(fn -> found(check.()) end, 120_000) == :none,
      do: flunk("#{name}: #{what} never came; its screen:\n#{capture(ctx, name)}")
  end
end
