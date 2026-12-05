defmodule CodingAgentFramework.Real.SettingsRereadTest do
  # F-447: does a running session read its `--settings` file again once it changed? The 2.1.322
  # bundle's settings watcher skips that source (`flagSettings`), so nothing is known to make it.
  # Here a deny rule for one marked command is renamed over every settings file the framework
  # wrote for the account while its idle main runs, as a tree start rewrites them, and the main
  # is asked to run that command. The answer, denied or run, goes to the records folder as
  # `<project>-settings-reread.txt`; the test asserts only that the call was answered.
  use CodingAgentFramework.RealCase, async: false

  alias CodingAgentFramework.{TestHost, Tmux}

  @model "haiku"

  test "a running session's answer to a deny rule written into its settings file after its start" do
    ctx = start_tree!("real-settings-reread")

    start_main!(
      ctx,
      "You are the main session of a framework test. Reply in one line: ready.",
      @model,
      ~r/ready/i
    )

    mark = "f447-#{System.unique_integer([:positive])}"
    command = "echo #{mark}"

    files =
      step("the deny rule renamed over each settings file", fn ->
        %{account: account} = row(ctx, ctx.main)
        dir = Path.join([ctx.home, "accounts", account, "claude", "framework"])
        files = Path.wildcard(Path.join(dir, "**/*.settings.json"))
        assert files != []
        Enum.each(files, &deny!(&1, "Bash(#{command})"))
        files
      end)

    step("the main is asked to run the command", fn ->
      {:ok, server} =
        Tmux.CLI.new(TestHost.programs(), {:socket, Path.join(ctx.home, "tmux.sock")})

      {:ok, panes} = Tmux.list_panes(server)
      %{pane: pane, tag: tag} = Enum.find(panes, &(&1.session == ctx.main))
      text = "Run exactly this Bash command once: #{command}. Then reply in one line: done."
      assert {:ok, :sent} = Tmux.write(server, pane, tag, {:paste, "caf-#{mark}", text})
      assert {:ok, :sent} = Tmux.write(server, pane, tag, {:keys, ["Enter"]})
    end)

    result =
      step("the call is answered, denied or run", fn ->
        await!(
          ctx,
          "the Bash call's result",
          fn ->
            # A permission request means the deny rule was not read: it would refuse first.
            asked = allow_all(ctx, ctx.main)

            case result(ctx, mark) do
              nil -> {:not_yet, asked}
              result -> {:ok, Map.put(result, :asked, asked)}
            end
          end,
          300_000
        )
      end)

    note =
      "files: #{inspect(files)}\nresult: #{inspect(result)}\n" <>
        "reread: #{result.is_error and not (result.text =~ mark)}\n"

    path = record(ctx, "settings-reread", note)
    IO.puts("F-447 measurement in #{path}:\n#{note}")
    await_state!(ctx, ctx.main, "idle", 120_000)
    end_main!(ctx)
  end

  # As the framework writes a file: whole, to a temporary name in its directory, then renamed.
  defp deny!(path, rule) do
    settings = JSON.decode!(File.read!(path))
    permissions = Map.get(settings, "permissions", %{})
    permissions = Map.update(permissions, "deny", [rule], &(&1 ++ [rule]))
    File.write!(path <> ".tmp", JSON.encode!(Map.put(settings, "permissions", permissions)))
    File.rename!(path <> ".tmp", path)
  end

  # The result of the main's Bash call whose command names `mark`: its error flag and its text.
  defp result(ctx, mark) do
    entries =
      for json <- String.split(transcript(ctx, ctx.main), "\n", trim: true),
          %{"message" => %{"content" => [_ | _] = content}} <- [JSON.decode!(json)],
          item <- content,
          is_map(item),
          do: item

    ids =
      for %{"type" => "tool_use", "name" => "Bash", "id" => id, "input" => input} <- entries,
          input["command"] =~ mark,
          do: id

    Enum.find_value(entries, fn
      %{"type" => "tool_result", "tool_use_id" => id} = r ->
        if id in ids, do: %{is_error: r["is_error"] == true, text: text(r["content"])}

      _ ->
        nil
    end)
  end

  defp text(content) when is_binary(content), do: content

  defp text(content) when is_list(content),
    do: Enum.map_join(content, &if(is_map(&1), do: &1["text"] || "", else: ""))

  defp text(_), do: ""
end
