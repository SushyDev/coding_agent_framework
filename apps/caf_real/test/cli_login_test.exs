defmodule CodingAgentFramework.Cli.LoginTest do
  # Whether a running session takes up a login made outside it, and what `/login` in its pane
  # draws (`docs/build-notes/F-571.md`, from F-563's new-1 and new-2). The new login is written
  # as `claude auth login` writes it on Linux: the account's `.credentials.json` replaced whole.
  # Each test records its screens and the server's requests, with the token each carried. No
  # step picks a login method, and the CLI's browser is a program that only fails.
  use CodingAgentFramework.CliCase, async: true

  alias CodingAgentFramework.{ScriptedApi, TestHost}

  @token {"POST", "platform.claude.com", "/v1/oauth/token"}
  @refused {400, %{error: "invalid_grant", error_description: "Refresh token revoked"}}
  @menu "Select login method"
  @answer "Back after the login."

  test "a login refused, then written again outside the session: the next turn takes it up" do
    ctx = expired!("relogin")
    # The refused refresh left the file with its tokens emptied.
    assert %{"claudeAiOauth" => %{"accessToken" => ""}} = JSON.decode!(File.read!(file(ctx)))

    assert {false, true} = take_up!(ctx, "sk-ant-oat01-cli-tier-relogin")
    login_command!(ctx, "relogged")
  end

  test "credentials removed, then written again outside the session: the next turn takes it up" do
    ctx = removed!("rewrite")
    assert {false, true} = take_up!(ctx, "sk-ant-oat01-cli-tier-rewritten")
  end

  test "/login in a pane whose login expired: the login menu, and Escape leaves an idle screen" do
    ctx = expired!("expmenu")
    login_command!(ctx, "expired")
  end

  test "/login in a pane not logged in: the login menu, and Escape leaves an idle screen" do
    ctx = removed!("rmmenu")
    login_command!(ctx, "not-logged-in")
  end

  # A session whose next turn ends on "Login expired": a 401 and the refresh refused.
  defp expired!(name) do
    script = %{
      "lgon" => [{:text, "Working."}],
      "lgoff" => [{:error, 401, "OAuth access token has been revoked"}]
    }

    ctx = start!(name, script)
    lost!(ctx, "go lgoff", "Login expired", :expired)
  end

  # A session whose next turn ends on "Not logged in": its credentials file removed.
  defp removed!(name) do
    ctx =
      start!(name, %{"lgon" => [{:text, "Working."}], "lgoff" => [{:text, "Still answering."}]})

    File.rm!(file(ctx))
    lost!(ctx, "go lgoff", "Not logged in", :logged_out)
  end

  defp start!(name, script) do
    script = Map.put(script, "lgback", [{:text, @answer}])
    env = [{"BROWSER", TestHost.program!(:env)}]
    ctx = start_cli_tree!(name, script, accounts: Map.new([{@token, @refused}]), env: env)
    op(ctx, :start_main, [ctx.project, ctx.main, "go lgon", "sonnet"])
    answer_trust(ctx, ctx.main)
    await_screen!(ctx, ctx.main, "Working.", 180_000)
    ctx
  end

  defp lost!(ctx, text, line, reason) do
    assert {:ok, _} = op(ctx, :message, [ctx.main, text])
    await_screen!(ctx, ctx.main, line, 240_000)
    record_screen!(ctx, ctx.main, "lost", inspect(reading(ctx, ctx.main)))
    assert {:ok, %{state: :logged_out, reason: ^reason}} = reading(ctx, ctx.main)
    ctx
  end

  defp file(ctx), do: Path.join(config_dir(ctx, "one"), ".credentials.json")

  # Types `/login` into the pane and records what it draws, then presses Escape and records that.
  defp login_command!(ctx, what) do
    type!(ctx, ctx.main, "/login")
    assert observe(fn -> capture(ctx, ctx.main) =~ @menu end, 30_000)
    record_screen!(ctx, ctx.main, "#{what}-login", inspect(reading(ctx, ctx.main)))
    keys!(ctx, ["Escape"])
    assert observe(fn -> not (capture(ctx, ctx.main) =~ @menu) end, 30_000)
    await_screen!(ctx, ctx.main, "Login interrupted", 30_000)
    record_screen!(ctx, ctx.main, "#{what}-escaped", inspect(reading(ctx, ctx.main)))
    assert {:ok, %{state: :idle, box: :empty}} = reading(ctx, ctx.main)
  end

  # Writes a new login, as `claude auth login` does, then answers whether a request carried its
  # token by itself within 30 s, and whether a turn typed into the pane is answered on it.
  defp take_up!(ctx, token) do
    before = length(ScriptedApi.requests(ctx.api))
    write_login!(ctx, token)

    # 2.1.322's own watch reads the file again 1, 3 and 10 s after its account entry changes,
    # while it shows a login notice: 30 s is past its last read.
    by_itself = observe(fn -> carried?(ctx, before, token) end, 30_000)
    record_screen!(ctx, ctx.main, "written", "a request with the new token: #{by_itself}")

    lines = count(ctx, "Please run /login")
    type!(ctx, ctx.main, "go lgback")

    assert observe(
             fn ->
               capture(ctx, ctx.main) =~ @answer or count(ctx, "Please run /login") > lines
             end,
             240_000
           )

    answered = capture(ctx, ctx.main) =~ @answer
    record_screen!(ctx, ctx.main, "turned", "answered: #{answered}")
    served = Enum.drop(ScriptedApi.requests(ctx.api), before)
    record(ctx, "requests", Enum.map_join(served, "\n", &inspect/1))

    if answered,
      do: assert(%{token: ^token} = Enum.find(served, &(&1[:scenario] == "lgback")))

    {by_itself, answered}
  end

  defp write_login!(ctx, token) do
    oauth = %{
      accessToken: token,
      refreshToken: String.replace(token, "oat01", "ort01"),
      expiresAt: System.os_time(:millisecond) + 30 * 86_400_000,
      scopes: ~w(user:inference user:profile user:sessions:claude_code),
      subscriptionType: "max"
    }

    File.write!(file(ctx), JSON.encode!(%{claudeAiOauth: oauth}))
  end

  defp carried?(ctx, before, token),
    do: ctx.api |> ScriptedApi.requests() |> Enum.drop(before) |> Enum.any?(&(&1.token == token))

  # Waits up to `ms` for `check` to hold, and answers whether it did: for what may or may not
  # happen, which is what these tests measure.
  defp observe(check, ms) do
    held = fn -> if check.(), do: {:ok, true}, else: {:not_yet, nil} end
    match?({:ok, _}, TestHost.await_or_timeout(held, ms))
  end

  defp keys!(ctx, keys) do
    socket = ["-S", Path.join(ctx.home, "tmux.sock"), "send-keys", "-t", "=#{ctx.main}:"]
    {_, 0} = System.cmd(TestHost.program!(:tmux), socket ++ keys)
    :ok
  end

  defp count(ctx, text), do: length(String.split(capture(ctx, ctx.main), text)) - 1
end
