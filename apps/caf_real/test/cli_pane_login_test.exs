defmodule CodingAgentFramework.Cli.PaneLoginTest do
  # The screens of a person's `/login` in a pane whose login expired, to its end (F-857): what
  # the pane draws once the login succeeded, which the reading of the success line takes as a
  # fixture. The proxy answers the code exchange and the profile, and the code typed is any
  # `<code>#<state>`, the state copied from the address (`docs/cli-screens.md` S-99), so no real
  # account is reached. It records each screen as `.txt` and `.ansi`; with `CAF_CLI_RECORDS`
  # set, they outlive the run. Tagged `cli: :record`, so `mix test.cli` leaves it out:
  #
  #     CAF_CLI_RECORDS=<dir> mix test apps/caf_real/test/cli_pane_login_test.exs --only cli:record
  use CodingAgentFramework.CliCase, async: true

  alias CodingAgentFramework.{ScriptedApi, TestHost}

  @token {"POST", "platform.claude.com", "/v1/oauth/token"}
  # What a refused refresh answers (F-506, S-66).
  @refused {400, %{error: "invalid_grant", error_description: "Refresh token revoked"}}
  # A code exchange's answer, placeholder tokens (`docs/cli-screens.md`, Endpoints).
  @granted {200,
            %{
              access_token: "sk-ant-oat01-cli-tier-pane-login",
              refresh_token: "sk-ant-ort01-cli-tier-pane-login",
              expires_in: 28_800,
              scope: "user:inference user:profile user:sessions:claude_code",
              token_type: "Bearer"
            }}
  @menu "Select login method"
  @code "Paste code here if prompted"
  @press "Press Enter to continue"
  @answer "Back after the pane login."

  @tag cli: :record
  test "/login in a pane whose login expired, through the code, to the pane after Enter" do
    script = %{
      "plon" => [{:text, "Working."}],
      "ploff" => [{:error, 401, "OAuth access token has been revoked"}],
      "plback" => [{:text, @answer}]
    }

    env = [{"BROWSER", TestHost.program!(:env)}]
    ctx = start_cli_tree!("panelogin", script, accounts: %{@token => @refused}, env: env)
    op(ctx, :start_main, [ctx.project, ctx.main, "go plon", "sonnet"])
    answer_trust(ctx, ctx.main)
    await_screen!(ctx, ctx.main, "Working.", 180_000)

    assert {:ok, _} = op(ctx, :message, [ctx.main, "go ploff"])
    await_screen!(ctx, ctx.main, "Login expired", 240_000)
    record_screen!(ctx, ctx.main, "pane-login-lost", inspect(reading(ctx, ctx.main)))

    # From here a code exchange is granted.
    :ok = ScriptedApi.put_accounts(ctx.api, %{@token => @granted})
    type!(ctx, ctx.main, "/login")
    await_screen!(ctx, ctx.main, @menu, 30_000)
    record_screen!(ctx, ctx.main, "pane-login-menu", inspect(reading(ctx, ctx.main)))

    # The first method, a subscription account, is the one selected.
    keys!(ctx, ["Enter"])
    await_screen!(ctx, ctx.main, @code, 30_000)
    record_screen!(ctx, ctx.main, "pane-login-code", inspect(reading(ctx, ctx.main)))

    [_, state] = Regex.run(~r/[?&]state=([A-Za-z0-9_-]+)/, joined(ctx))
    type!(ctx, ctx.main, "cli-tier-code#" <> state)
    await_screen!(ctx, ctx.main, @press, 60_000)
    record_screen!(ctx, ctx.main, "pane-login-press-enter", inspect(reading(ctx, ctx.main)))

    keys!(ctx, ["Enter"])

    assert TestHost.await_or_timeout(
             fn ->
               if capture(ctx, ctx.main) =~ @press, do: {:not_yet, nil}, else: {:ok, true}
             end,
             30_000
           ) == {:ok, true}

    await_screen!(ctx, ctx.main, "Login successful", 30_000)
    record_screen!(ctx, ctx.main, "pane-login-success", inspect(reading(ctx, ctx.main)))

    # The next turn, typed by a person, runs on the new login.
    type!(ctx, ctx.main, "go plback")
    await_screen!(ctx, ctx.main, @answer, 240_000)
    record_screen!(ctx, ctx.main, "pane-login-next-turn", inspect(reading(ctx, ctx.main)))

    record(
      ctx,
      "pane-login-requests",
      Enum.map_join(ScriptedApi.requests(ctx.api), "\n", &inspect/1)
    )
  end

  # The screen the reading of a lost login must read past helpers' notices (F-857's incident):
  # a turn that starts a background agent and then loses its login while the agent runs. The
  # agent's request gets no answer for two minutes, so it still runs while the screen is read.
  # Its request and the main's failing one race; the requests record says which came first.
  @tag cli: :record
  test "a lost login while a background agent runs, with its notices on the screen" do
    agent = %{
      description: "hold in the background",
      prompt: "go pbsub",
      run_in_background: true
    }

    script = %{
      "pbon" => [{:text, "Working."}],
      "pbmain" => [{:tool, "Agent", agent}, {:error, 401, "OAuth access token has been revoked"}],
      "pbsub" => [{:stall, 120_000}, {:text, "Sub done."}]
    }

    ctx = start_cli_tree!("panebg", script, accounts: %{@token => @refused})
    op(ctx, :start_main, [ctx.project, ctx.main, "go pbon", "sonnet"])
    answer_trust(ctx, ctx.main)
    await_screen!(ctx, ctx.main, "Working.", 180_000)

    assert {:ok, _} = op(ctx, :message, [ctx.main, "go pbmain"])
    await_screen!(ctx, ctx.main, "Login expired", 240_000)
    record_screen!(ctx, ctx.main, "pane-bg-lost", inspect(reading(ctx, ctx.main)))

    # The waiting line may come a moment after the turn's last line; the screen is recorded
    # whether or not it came, so a release that draws none is seen too.
    waited =
      TestHost.await_or_timeout(
        fn ->
          if capture(ctx, ctx.main) =~ "background agent",
            do: {:ok, true},
            else: {:not_yet, nil}
        end,
        30_000
      )

    record_screen!(
      ctx,
      ctx.main,
      "pane-bg-lost-waiting",
      inspect({waited, reading(ctx, ctx.main)})
    )

    record(
      ctx,
      "pane-bg-requests",
      Enum.map_join(ScriptedApi.requests(ctx.api), "\n", &inspect/1)
    )

    assert waited == {:ok, true}
  end

  # The pane with wrapped lines joined, so the address reads whole.
  defp joined(ctx) do
    socket = ["-S", Path.join(ctx.home, "tmux.sock")]
    args = socket ++ ["capture-pane", "-p", "-J", "-t", "=#{ctx.main}:"]
    {out, 0} = System.cmd(TestHost.program!(:tmux), args)
    out
  end

  defp keys!(ctx, keys) do
    socket = ["-S", Path.join(ctx.home, "tmux.sock"), "send-keys", "-t", "=#{ctx.main}:"]
    {_, 0} = System.cmd(TestHost.program!(:tmux), socket ++ keys)
    :ok
  end
end
