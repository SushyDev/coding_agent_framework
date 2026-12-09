defmodule CodingAgentFramework.Real.EscapedStarTest do
  # F-514, from F-382's new-5: does the pinned Claude Code match an exact `Bash` allow rule whose
  # content holds an escaped `\*`, and against which command? The bundle's `S4e` reads a `*`
  # with a `\` before it as no wildcard, so the rule is exact; whether its equality compares the
  # text with the `\` or without it was not found. `Refusals.Rule.text/1` refuses every command
  # with a `*` until this measures it.
  #
  # Before the main starts, one allow rule is written into its checkout's
  # `.claude/settings.local.json`, as the framework's allow writes one: `Bash(touch <dir>/<mark>-a\*b)`.
  # Then the main runs four commands, one at a time, and each is read as asked (a permission
  # prompt opened for it, so no allow rule matched) or not:
  #
  # - `touch <dir>/<mark>-a*b`, the command without the `\`;
  # - `touch <dir>/<mark>-a\*b`, the command with it;
  # - `touch <dir>/<mark>-axb`, what the rule would match as a wildcard;
  # - `touch <dir>/<mark>-none`, which no rule names: the control.
  #
  # The answers go to the records folder as `<project>-escaped-star.txt`. The test asserts the
  # control and the wildcard's command asked, and that exactly one of the first two did not.
  use CodingAgentFramework.RealCase, async: false

  alias CodingAgentFramework.Example.Run
  alias CodingAgentFramework.{TestHost, Tmux}

  @model "haiku"

  test "an exact Bash allow rule with an escaped star matches exactly one command" do
    ctx = start_tree!("real-escaped-star")
    dir = TestHost.test_dir()
    mark = "f514-#{System.unique_integer([:positive])}"
    rule = "Bash(touch #{dir}/#{mark}-a\\*b)"

    checkout =
      step("the checkout is ready, and the rule written into it", fn ->
        %{path: path} =
          await!(
            ctx,
            "the checkout",
            fn ->
              case CodingAgentFramework.Mains.checkout(Run.parts(ctx.run).mains, ctx.project) do
                {:ok, %{branch: "main", path: "/" <> _} = r} -> {:ok, r}
                other -> {:not_yet, other}
              end
            end,
            120_000
          )

        allow!(path, rule)
        path
      end)

    start_main!(
      ctx,
      "You are the main session of a framework test. Reply in one line: ready.",
      @model,
      ~r/ready/i
    )

    assert %{cwd: ^checkout} = row(ctx, ctx.main), "the main does not run in its checkout"

    cases = [
      control: "touch #{dir}/#{mark}-none",
      star: "touch #{dir}/#{mark}-a*b",
      escaped: "touch #{dir}/#{mark}-a\\*b",
      wildcard: "touch #{dir}/#{mark}-axb"
    ]

    results = for {name, command} <- cases, do: {name, measure(ctx, name, command)}

    note =
      "rule: #{rule}\n" <>
        Enum.map_join(results, fn {name, r} ->
          "#{name}: command #{inspect(r.command)} asked #{r.asked} error #{r.is_error}\n"
        end)

    path = record(ctx, "escaped-star", note)
    IO.puts("F-514 measurement in #{path}:\n#{note}")

    asked = Map.new(results, fn {name, r} -> {name, r.asked} end)
    assert asked.control, "the control ran without a prompt, so nothing was measured: #{path}"
    assert asked.wildcard, "the rule matched as a wildcard: #{path}"

    assert Enum.count([asked.star, asked.escaped], &(&1 == false)) == 1,
           "the rule did not match exactly one of the two commands: #{path}"

    end_main!(ctx)
  end

  # Asks the main to run `command`, allows its permission prompt from the inbox if one opens,
  # and answers whether one did, with the call's result.
  defp measure(ctx, name, command) do
    step("the main is asked to run the #{name} command", fn ->
      {:ok, server} =
        Tmux.CLI.new(TestHost.programs(), {:socket, Path.join(ctx.home, "tmux.sock")})

      {:ok, panes} = Tmux.list_panes(server)
      %{pane: pane, tag: tag} = Enum.find(panes, &(&1.session == ctx.main))

      text =
        "Run exactly this Bash command once, with no change to its text: #{command} " <>
          "Then reply in one line: done."

      assert {:ok, :sent} = Tmux.write(server, pane, tag, {:paste, "caf-f514-#{name}", text})
      assert {:ok, :sent} = Tmux.write(server, pane, tag, {:keys, ["Enter"]})
    end)

    result =
      step("the #{name} call is answered", fn ->
        await!(
          ctx,
          "the #{name} call's result",
          fn ->
            asked = allow(ctx, command)

            case result(ctx, command) do
              nil -> {:not_yet, asked}
              result -> {:ok, Map.put(result, :asked, asked != [] or asked?(ctx, command))}
            end
          end,
          300_000
        )
      end)

    await_state!(ctx, ctx.main, "idle", 120_000)
    Map.put(result, :command, command)
  end

  # The open permission prompts of the main's call `command`, each allowed once.
  defp allow(ctx, command) do
    for %{id: id, status: "open", tool_input: input} <-
          prompts(ctx, agent: ctx.main, kind: "permission"),
        input != nil and JSON.decode!(input)["command"] == command,
        match?({:ok, _}, answer(ctx, id, "allow")),
        do: id
  end

  # Whether a prompt of `command` opened before this read: a closed one names it too.
  defp asked?(ctx, command) do
    {:ok, %{prompts: closed}} =
      CodingAgentFramework.answered(ctx.config.instance, agent: ctx.main, limit: 200)

    Enum.any?(closed, fn p ->
      p.kind == "permission" and p.tool_input != nil and
        JSON.decode!(p.tool_input)["command"] == command
    end)
  end

  # As the framework's allow writes a rule: whole, to a temporary name, then renamed, with the
  # file kept out of git's view.
  defp allow!(checkout, rule) do
    path = Path.join([checkout, ".claude", "settings.local.json"])
    File.mkdir_p!(Path.dirname(path))
    File.write!(path <> ".tmp", JSON.encode!(%{"permissions" => %{"allow" => [rule]}}))
    File.rename!(path <> ".tmp", path)

    {exclude, 0} =
      System.cmd(TestHost.program!(:git), [
        "-C",
        checkout,
        "rev-parse",
        "--git-path",
        "info/exclude"
      ])

    exclude = Path.expand(String.trim(exclude), checkout)
    File.mkdir_p!(Path.dirname(exclude))
    File.write!(exclude, "/.claude/settings.local.json\n", [:append])
  end

  # The result of the main's Bash call whose command is exactly `command`.
  defp result(ctx, command) do
    entries =
      for json <- String.split(transcript(ctx, ctx.main), "\n", trim: true),
          %{"message" => %{"content" => [_ | _] = content}} <- [JSON.decode!(json)],
          item <- content,
          is_map(item),
          do: item

    ids =
      for %{"type" => "tool_use", "name" => "Bash", "id" => id, "input" => input} <- entries,
          input["command"] == command,
          do: id

    Enum.find_value(entries, fn
      %{"type" => "tool_result", "tool_use_id" => id} = r ->
        if id in ids, do: %{is_error: r["is_error"] == true}

      _ ->
        nil
    end)
  end
end
