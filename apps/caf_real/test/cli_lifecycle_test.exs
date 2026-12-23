defmodule CodingAgentFramework.Cli.LifecycleTest do
  # The account lifecycle beyond F-507's limits (`docs/build-notes/F-545.md`): a limit seconds
  # away, a plan put on hold and back, a login lost, credentials removed, a model's own limit,
  # server errors and a timeout, and a real `/compact`. Each test records its screens
  # (`record_screen!/4`), the source of the 2.1.322 fixtures, and asserts what caf reads today.
  # A reading caf gets wrong is a finding of the note, not a fix here.
  use CodingAgentFramework.CliCase, async: true

  alias CodingAgentFramework.{ScriptedApi, Usage}

  @go_on "Your turn stopped at a usage limit"
  # The limit menu's title; the box's footer, which the menu replaces, shows it gone.
  @menu {"What do you want to do?", "shift+tab to cycle"}
  @token {"POST", "platform.claude.com", "/v1/oauth/token"}
  # What a refused refresh answers (F-506, S-66).
  @refused {400, %{error: "invalid_grant", error_description: "Refresh token revoked"}}
  # The refresh answer 2.1.322 reads as an account on hold (its `jqn` schema): `invalid_grant`
  # or `access_denied`, the description `account_on_hold`, and a link on claude.ai.
  @on_hold {400,
            %{
              error: "invalid_grant",
              error_description: "account_on_hold",
              error_uri: "https://claude.ai/restricted"
            }}
  @renewed {200,
            %{
              access_token: "sk-ant-oat01-cli-tier-renewed",
              refresh_token: "sk-ant-ort01-cli-tier-renewed",
              expires_in: 28_800,
              scope: "user:inference user:profile user:sessions:claude_code",
              token_type: "Bearer"
            }}

  test "a 5-hour limit seconds away: the CLI waits, goes on by itself, and caf clears it" do
    script = %{"limsec" => [{:limit_soon, "five_hour", 45}, {:text, "Back after the reset."}]}
    ctx = start_cli_tree!("limsec", script)
    go!(ctx, "limsec", "You've hit your")
    record_screen!(ctx, ctx.main, "limit-seconds-wait", inspect(reading(ctx, ctx.main)))

    # The wait with its subscription suffix reads as the CLI's own wait (new-14's first form).
    assert {:ok, %{state: :usage_limit_wait}} = reading(ctx, ctx.main)
    assert %{"window" => "five_hour"} = await_mark!(ctx)

    # Past the reset the line reads "Continuing shortly": still the CLI's own wait, with no
    # time, so the healer types no word to go on into it (F-554).
    shortly = await_read!(ctx, "Continuing shortly", 180_000)
    record_screen!(ctx, ctx.main, "limit-seconds-past", inspect(shortly))
    assert {:ok, %{state: :usage_limit_wait, at: nil}} = shortly

    await_screen!(ctx, ctx.main, "Back after the reset.", 300_000)
    record_screen!(ctx, ctx.main, "limit-seconds-went-on", inspect(reading(ctx, ctx.main)))
    await_cleared!(ctx)
    refute transcript(ctx, ctx.main) =~ @go_on
    assert prompts(ctx) == []
  end

  test "a plan put on hold mid-session, then renewed: what the CLI shows and caf reads" do
    script = %{
      "planon" => [{:text, "Working."}],
      "planoff" => [{:error, 401, "OAuth access token is invalid"}],
      "planback" => [{:text, "Back on the plan."}]
    }

    ctx = start_cli_tree!("plan", script)
    go!(ctx, "planon", "Working.")

    # 2.1.322 shows the refresh's on-hold answer as an expired login, not as a hold.
    ScriptedApi.put_accounts(ctx.api, Map.new([{@token, @on_hold}]))
    message!(ctx, "go planoff", "Login expired · Please run /login")
    record_screen!(ctx, ctx.main, "plan-on-hold", inspect(reading(ctx, ctx.main)))
    # Read as a lost login (F-563): one login prompt, no limit mark, the account not held.
    assert_lost!(ctx, :expired)
    assert mark(ctx, ctx.main) == nil

    # Renewed, the refresh answers again, but the session does not take it up: the next turn
    # shows the expired login again, so only a new login brings it back (finding). caf types
    # nothing into a lost login (F-563), so the turn is typed into the pane as a person would.
    ScriptedApi.put_accounts(ctx.api, Map.new([{@token, @renewed}]))
    logins = count(ctx, "Please run /login")
    type!(ctx, ctx.main, "go planback")

    await!(
      ctx,
      "an answer or another login notice",
      fn ->
        if capture(ctx, ctx.main) =~ "Back on the plan." or
             count(ctx, "Please run /login") > logins,
           do: {:ok, :shown},
           else: {:not_yet, reading(ctx, ctx.main)}
      end,
      240_000
    )

    record_screen!(ctx, ctx.main, "plan-renewed", inspect(reading(ctx, ctx.main)))
    refute capture(ctx, ctx.main) =~ "Back on the plan."
    assert {:ok, %{state: :logged_out, reason: :expired}} = reading(ctx, ctx.main)
  end

  test "a login lost mid-session: the CLI says the login expired, and caf reads a lost login" do
    script = %{
      "authon" => [{:text, "Working."}],
      "authoff" => [{:error, 401, "OAuth access token has been revoked"}]
    }

    ctx = start_cli_tree!("auth", script, accounts: Map.new([{@token, @refused}]))
    go!(ctx, "authon", "Working.")
    message!(ctx, "go authoff", "Login expired · Please run /login")
    record_screen!(ctx, ctx.main, "login-lost", inspect(reading(ctx, ctx.main)))
    # The session's look reads the line and opens the person's login prompt once (F-563).
    assert_lost!(ctx, :expired)
  end

  test "an account's credentials removed while a session runs on it: not logged in at once" do
    script = %{"rmon" => [{:text, "Working."}], "rmoff" => [{:text, "Still answering."}]}
    ctx = start_cli_tree!("removed", script, accounts: Map.new([{@token, @refused}]))
    go!(ctx, "rmon", "Working.")
    File.rm!(Path.join(config_dir(ctx, "one"), ".credentials.json"))

    # The CLI reads the file again before the next turn and finds no login; no call is made.
    message!(ctx, "go rmoff", "Not logged in · Please run /login")
    record_screen!(ctx, ctx.main, "credentials-removed", inspect(reading(ctx, ctx.main)))
    assert_lost!(ctx, :logged_out)
    refute capture(ctx, ctx.main) =~ "Still answering."
  end

  test "a limit on one model only: caf marks the agent and the model, not the account" do
    ctx = start_cli_tree!("limopus", %{"limopus" => [{:limit, "seven_day_opus", 4 * 86_400}]})
    go!(ctx, "limopus", "You've hit your Opus limit", "opus")
    # The menu reads with a bare rule and with the usage warning in it (F-554): the healer
    # keeps its options on the mark, and may press it within moments, so the screen is no
    # witness. Its first capture is recorded when a poll sees it, and read as the menu.
    menu = record_shown(ctx, ctx.main, @menu, "limit-model-menu-drawn", 60_000)
    assert match?({:not_seen, _}, menu) or match?({:ok, {:ok, %{kind: :usage_limit_menu}}}, menu)
    await_menu_read!(ctx)
    record_screen!(ctx, ctx.main, "limit-model-menu", inspect(reading(ctx, ctx.main)))

    assert %{"window" => "seven_day_opus"} = await_mark!(ctx)
    # The account's row keeps the model's limit apart from its own (F-564), so a start or a move
    # on another model still has room there.
    assert %{limited_until: nil, model_limits: %{"opus" => %{"window" => "seven_day_opus"}}} =
             one = usage(ctx, "one")

    # The record alone: ScriptedApi also scripts the account's 7d window full at a model's limit,
    # which the real server's headers were never measured to do (F-564's new-1).
    record = %{"one" => Map.take(one, [:limited_until, :model_limits])}
    now = System.os_time(:second)
    assert Usage.pick(record, ["one"], now, model: "sonnet") == {:ok, "one"}
    assert {:refused, {:allowance, _}} = Usage.pick(record, ["one"], now, model: "opus")
  end

  test "server errors: 500, overloaded and a timeout end the turn, and caf reads the error" do
    script = %{
      "ready" => [{:text, "Ready."}],
      "e500" => [{:error, 500}],
      "e529" => [{:error, 529}],
      "stall" => [{:stall, 30_000}]
    }

    # Two retries keep the test short; the screens are those of the last retry's end.
    env = [{"CLAUDE_CODE_MAX_RETRIES", "2"}, {"API_TIMEOUT_MS", "4000"}]
    ctx = start_cli_tree!("errors", script, env: env)
    # A first turn that answers: the start waits up to 20 s for a trust dialog that may not
    # come, and an error's retries in that turn would be over before any capture.
    go!(ctx, "ready", "Ready.")

    # Each scenario ends its turn with its own line; the timeout's names no API Error. 2.1.354
    # draws the timeout as a reply that names the bound, not as a result line (F-749).
    for {name, shown} <- [
          {"e500", "API Error: 500"},
          {"e529", "API Error: 529"},
          {"stall", "Request timed out. If the API is slow to answer"}
        ] do
      assert {:ok, _} = op(ctx, :message, [ctx.main, "go #{name}"])

      # Between two tries the turn still runs (F-554), whatever the error.
      # 2.1.354 writes the retry line's "retrying" in lower case (F-749's captures).
      retry = await_read!(ctx, "retrying in", 120_000)
      record_screen!(ctx, ctx.main, "retry-#{name}", inspect(retry))
      assert {:ok, %{state: :running}} = retry

      # After the last try the turn has ended on the error, which caf reads (F-555).
      await_idle_with!(ctx, shown)
      record_screen!(ctx, ctx.main, "error-#{name}", inspect(reading(ctx, ctx.main)))
      assert {:ok, %{state: :idle, box: :empty, error: error}} = reading(ctx, ctx.main)
      assert String.starts_with?(error, shown)
      assert mark(ctx, ctx.main) == nil
    end

    assert prompts(ctx) == []
  end

  test "a real /compact: the summary's numbered sections are the ones the prompt asks for" do
    ctx = start_cli_tree!("compact", %{"work" => [{:text, "Noted."}]})
    go!(ctx, "work", "Noted.")
    type!(ctx, ctx.main, "/compact")
    await_screen!(ctx, ctx.main, "Compacted", 180_000)

    [asked] = for %{scenario: "compact", titles: t} <- ScriptedApi.requests(ctx.api), do: t
    assert asked != [], "2.1.322's compaction prompt asks for no numbered headings"

    widget =
      await!(
        ctx,
        "the compact summary's widget",
        fn ->
          case CodingAgentFramework.conversation(ctx.config.instance, ctx.main) do
            {:ok, %{entries: entries}} ->
              found = for %{widget: %{kind: "compact.summary"} = w} <- entries, do: w
              if found == [], do: {:not_yet, length(entries)}, else: {:ok, List.last(found)}

            other ->
              {:not_yet, other}
          end
        end,
        60_000
      )

    assert Enum.map(widget.data.sections || [], & &1.title) == Enum.map(asked, &elem(&1, 1)),
           "the summary's sections differ from the prompt's headings: #{widget.data.text}"
  end

  # Starts the main with `go <name>` on `model` and waits until its screen shows `shown`.
  defp go!(ctx, name, shown, model \\ "sonnet") do
    op(ctx, :start_main, [ctx.project, ctx.main, "go #{name}", model])
    answer_trust(ctx, ctx.main)
    await_screen!(ctx, ctx.main, shown, 180_000)
  end

  defp count(ctx, text), do: length(String.split(capture(ctx, ctx.main), text)) - 1

  # The screen reads the login lost for `reason`, and account one's `login` prompt opens once,
  # naming the session's loss (F-563). Waits on the prompt: the look that opens it runs apart.
  defp assert_lost!(ctx, reason) do
    assert {:ok, %{state: :logged_out, reason: ^reason}} = reading(ctx, ctx.main)

    prompt =
      await!(
        ctx,
        "account one's login prompt",
        fn ->
          case prompts(ctx) do
            [%{kind: "login", id: "login:one:" <> _} = p] -> {:ok, p}
            other -> {:not_yet, other}
          end
        end,
        60_000
      )

    assert prompt.text =~ "account one lost its login in a session (#{reason})"
  end

  defp message!(ctx, text, shown) do
    assert {:ok, _} = op(ctx, :message, [ctx.main, text])
    await_screen!(ctx, ctx.main, shown, 240_000)
  end

  # The reading of the first capture that shows `shown`, read from that same capture, so a
  # screen that lasts a second is read as it was drawn.
  defp await_read!(ctx, shown, ms) do
    await!(
      ctx,
      "a capture showing #{inspect(shown)}",
      fn ->
        captured = capture(ctx, ctx.main, true)

        if captured =~ shown,
          do: {:ok, CodingAgentFramework.Screen.read(captured, release())},
          else: {:not_yet, nil}
      end,
      ms
    )
  end

  defp await_idle_with!(ctx, shown) do
    await_reading!(
      ctx,
      ctx.main,
      "the turn ended with #{shown}",
      fn ->
        case reading(ctx, ctx.main) do
          {:ok, %{state: :idle}} = idle ->
            if capture(ctx, ctx.main) =~ shown, do: {:ok, idle}, else: {:not_yet, idle}

          other ->
            {:not_yet, other}
        end
      end,
      300_000
    )
  end

  defp await_mark!(ctx) do
    await_reading!(
      ctx,
      ctx.main,
      "the limit's mark",
      fn ->
        case mark(ctx, ctx.main) do
          %{"until" => _} = mark -> {:ok, mark}
          other -> {:not_yet, other}
        end
      end,
      60_000
    )
  end

  defp await_cleared!(ctx) do
    await_reading!(
      ctx,
      ctx.main,
      "the mark and the account's limit cleared",
      fn ->
        case {mark(ctx, ctx.main), usage(ctx, "one")} do
          {nil, %{limited_until: nil}} = cleared -> {:ok, cleared}
          other -> {:not_yet, other}
        end
      end,
      120_000
    )
  end
end
