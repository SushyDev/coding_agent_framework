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

    # The browser the CLI opens writes the address it was given and fails, so the screen still
    # shows the address, and the address with its state is on file for a release whose screen
    # draws a short one.
    opened = Path.join(TestHost.test_dir(), "opened.txt")
    env = [{"BROWSER", browser!(opened)}]
    ctx = start_cli_tree!("panelogin", script, accounts: %{@token => @refused}, env: env)
    op(ctx, :start_main, [ctx.project, ctx.main, "go plon", "sonnet"])
    answer_trust(ctx, ctx.main)
    await_screen!(ctx, ctx.main, "Working.", 180_000)

    assert {:ok, _} = op(ctx, :message, [ctx.main, "go ploff"])
    await_screen!(ctx, ctx.main, "Login expired", 240_000)
    record_screen!(ctx, ctx.main, "pane-login-lost", inspect(shown(ctx)))

    # From here a code exchange is granted.
    :ok = ScriptedApi.put_accounts(ctx.api, %{@token => @granted})
    type!(ctx, ctx.main, "/login")
    await_screen!(ctx, ctx.main, @menu, 30_000)
    record_screen!(ctx, ctx.main, "pane-login-menu", inspect(shown(ctx)))

    # The first method, a subscription account, is the one selected.
    keys!(ctx, ["Enter"])
    await_screen!(ctx, ctx.main, @code, 30_000)
    record_screen!(ctx, ctx.main, "pane-login-code", inspect(shown(ctx)))

    {from, state} = state!(ctx, opened)

    record(
      ctx,
      "pane-login-state",
      "from #{from}\n" <> (File.read(opened) |> elem(1) |> to_string())
    )

    type!(ctx, ctx.main, "cli-tier-code#" <> state)
    await_screen!(ctx, ctx.main, @press, 60_000)
    record_screen!(ctx, ctx.main, "pane-login-press-enter", inspect(shown(ctx)))

    keys!(ctx, ["Enter"])

    assert TestHost.await_or_timeout(
             fn ->
               if capture(ctx, ctx.main) =~ @press, do: {:not_yet, nil}, else: {:ok, true}
             end,
             TestHost.scaled(30_000)
           ) == {:ok, true}

    await_screen!(ctx, ctx.main, "Login successful", 30_000)
    record_screen!(ctx, ctx.main, "pane-login-success", inspect(shown(ctx)))

    # The next turn, typed by a person, runs on the new login.
    type!(ctx, ctx.main, "go plback")
    await_screen!(ctx, ctx.main, @answer, 240_000)
    record_screen!(ctx, ctx.main, "pane-login-next-turn", inspect(shown(ctx)))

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

    # Auto mode asks a server-side check about the Agent call, which the scripted server does
    # not answer, so the pane would stop on "Auto mode can't check actions in this session".
    # Accept edits mode runs a subagent without asking, as that dialog says, so the session
    # leaves auto mode first, in its own pane.
    leave_auto!(ctx)
    record_screen!(ctx, ctx.main, "pane-bg-mode", inspect(shown(ctx)))

    assert {:ok, _} = op(ctx, :message, [ctx.main, "go pbmain"])
    await_screen!(ctx, ctx.main, "Login expired", 240_000)
    record_screen!(ctx, ctx.main, "pane-bg-lost", inspect(shown(ctx)))

    # The waiting line may come a moment after the turn's last line; the screen is recorded
    # whether or not it came, so a release that draws none is seen too.
    waited =
      TestHost.await_or_timeout(
        fn ->
          if capture(ctx, ctx.main) =~ "background agent",
            do: {:ok, true},
            else: {:not_yet, nil}
        end,
        TestHost.scaled(30_000)
      )

    record_screen!(
      ctx,
      ctx.main,
      "pane-bg-lost-waiting",
      inspect({waited, shown(ctx)})
    )

    record(
      ctx,
      "pane-bg-requests",
      Enum.map_join(ScriptedApi.requests(ctx.api), "\n", &inspect/1)
    )

    assert waited == {:ok, true}
  end

  # What `Screen` reads of the pane by the release its banner names, so a note names the
  # release that drew the screen, not the one `CliCase` pins.
  defp shown(ctx) do
    screen = capture(ctx, ctx.main, true)

    case Regex.run(~r/Claude Code v(\d+\.\d+\.\d+)/, screen) do
      [_, release] -> CodingAgentFramework.Screen.read(screen, release)
      nil -> reading(ctx, ctx.main)
    end
  end

  # A browser that writes the address it is given and fails, as no browser runs here.
  defp browser!(opened) do
    path = Path.join(Path.dirname(opened), "browser")
    sh = TestHost.program!(:sh)
    File.write!(path, "#!#{sh}\nprintf '%s\\n' \"$*\" >> '#{opened}'\nexit 1\n")
    File.chmod!(path, 0o755)
    path
  end

  # The login's state, and where it was read: the address on the screen when it names one
  # (2.1.322), else the address the browser was given, else the short address's query, the one
  # token a 2.1.354 screen draws; whether the CLI takes it as the state is what the run shows.
  defp state!(ctx, opened) do
    state = ~r/[?&]state=([A-Za-z0-9_-]+)/
    short = ~r{/oauth/authorize\?([A-Za-z0-9_-]+)(?:[^A-Za-z0-9_=&-]|$)}m
    browser = with {:ok, text} <- File.read(opened), do: text
    asked = is_binary(browser) && Regex.run(state, browser)

    cond do
      m = Regex.run(state, joined(ctx)) -> {:screen, Enum.at(m, 1)}
      asked -> {:browser, Enum.at(asked, 1)}
      m = Regex.run(short, joined(ctx)) -> {:short, Enum.at(m, 1)}
      true -> flunk("no state on the screen or in #{inspect(browser)}")
    end
  end

  # Shift+Tab until the footer reads accept edits mode, at most six times.
  defp leave_auto!(ctx) do
    found =
      Enum.find_value(1..6, fn _ ->
        keys!(ctx, ["BTab"])

        TestHost.await_or_timeout(
          fn ->
            if capture(ctx, ctx.main) =~ "accept edits on", do: {:ok, true}, else: {:not_yet, nil}
          end,
          TestHost.scaled(3_000)
        )
        |> then(&if(&1 == {:ok, true}, do: true))
      end)

    assert found, "the pane never showed accept edits mode:\n" <> capture(ctx, ctx.main)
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
