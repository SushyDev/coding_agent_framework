defmodule CodingAgentFramework.Cli.HookSecretTest do
  # F-878: which secret does a running session's http hook post with, once the `--settings` file
  # that holds it was written again? In 2.1.322's bundle the session keeps that file's text from
  # its launch, even when a change of a watched file makes it read every other source again.
  # Here the secret in each `--settings` file is replaced, as a tree start replaces it, and the
  # watched `settings.json` changes after it. The tree takes only the first secret, so a prompt
  # that reaches the intake was posted with the launch's. Run by `mix test.cli`, never by the
  # gates.
  use CodingAgentFramework.CliCase, async: true

  import CodingAgentFramework.TestHost, only: [await_or_timeout: 2, scaled: 1]

  alias CodingAgentFramework.Intake.Table

  test "a running session posts its http hooks with the secret its settings held at its launch" do
    script = %{"first" => [{:text, "First."}], "second" => [{:text, "Second."}]}
    ctx = start_cli_tree!("hooksecret", script)
    start_main!(ctx, "go first", "sonnet", ~r/First\./)

    %{account: account, session_id: session} = row(ctx, ctx.main)
    {:ok, db} = Table.open(Path.join(ctx.home, "caf.db"))
    host = ctx.config.workstation

    # The launch's own prompt is stored, so its hook posts and the secret is the tree's.
    [_ | _] = before = prompts_of(db, host, session)
    last = List.last(before).id

    files = Path.wildcard(Path.join(config_dir(ctx, account), "framework/**/*.settings.json"))
    assert files != []
    assert Enum.count(files, &replace_secret!/1) > 0

    # A hook of the account's own that marks each prompt: it runs only once the session has
    # read its settings again.
    mark = Path.join(ctx.home, "read-again")
    since = System.os_time(:millisecond)
    own = Path.join(config_dir(ctx, account), "settings.json")

    rewrite!(own, fn settings ->
      hook = %{"type" => "command", "command" => "touch '#{mark}'"}
      Map.put(settings, "hooks", %{"UserPromptSubmit" => [%{"hooks" => [hook]}]})
    end)

    # Its `ConfigChange` hook posts before the change is applied, so with the launch's secret.
    await!(
      ctx,
      "the session saw its settings.json change",
      fn ->
        case Table.config_changes(db, host, account, session, since) do
          {:ok, [_ | _] = changes} -> {:ok, changes}
          other -> {:not_yet, other}
        end
      end,
      scaled(30_000)
    )

    type!(ctx, ctx.main, "go second")
    await_screen!(ctx, ctx.main, ~r/Second\./, scaled(60_000))

    posted =
      await_or_timeout(
        fn ->
          case Enum.filter(prompts_of(db, host, session), &(&1.id > last)) do
            [] -> {:not_yet, nil}
            rows -> {:ok, length(rows)}
          end
        end,
        scaled(15_000)
      )

    note = "read again: #{File.exists?(mark)}\nposted with the launch's: #{inspect(posted)}\n"
    record(ctx, "hook-secret", note)

    assert File.exists?(mark), "the session did not read its settings again; #{note}"
    assert match?({:ok, _}, posted), "no prompt was stored after the change; #{note}"
    end_main!(ctx)
  end

  defp prompts_of(db, host, session) do
    db
    |> Table.events(host, "UserPromptSubmit", 0)
    |> Enum.filter(&(&1.session_id == session))
  end

  # Puts a secret of the test's own in place of the one in each http hook of `path`, and answers
  # whether it had one. The old one is printed nowhere.
  defp replace_secret!(path) do
    old = File.read!(path)

    rewrite!(path, fn settings ->
      Map.update(settings, "hooks", %{}, fn hooks ->
        Map.new(hooks, fn {event, groups} -> {event, Enum.map(groups, &other_secret/1)} end)
      end)
    end)

    File.read!(path) =~ "another-secret" and not (old =~ "another-secret")
  end

  defp other_secret(%{"hooks" => hooks} = group) do
    hooks =
      Enum.map(hooks, fn
        %{"headers" => %{"x-caf-secret" => _} = headers} = hook ->
          %{hook | "headers" => %{headers | "x-caf-secret" => "another-secret"}}

        hook ->
          hook
      end)

    %{group | "hooks" => hooks}
  end

  # As the framework writes a settings file: whole, to a temporary name, then renamed.
  defp rewrite!(path, change) do
    settings = if File.exists?(path), do: JSON.decode!(File.read!(path)), else: %{}
    File.write!(path <> ".tmp", JSON.encode!(change.(settings)))
    File.rename!(path <> ".tmp", path)
  end
end
