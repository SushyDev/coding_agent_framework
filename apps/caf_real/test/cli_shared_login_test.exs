defmodule CodingAgentFramework.Cli.SharedLoginTest do
  # The steps of `SharedLogin` against the scripted server, with placeholder tokens, so the run
  # that spends a person's login (`shared_login_test.exs`) is not their first.
  use CodingAgentFramework.CliCase, async: true

  alias CodingAgentFramework.{ScriptedApi, SharedLogin, TestHost}

  # Checked before anything starts, a test's own server included.
  if reason = SharedLogin.skip(), do: @moduletag(skip: reason)

  @token {"POST", "platform.claude.com", "/v1/oauth/token"}
  @renewed {200,
            %{
              token_type: "Bearer",
              access_token: "sk-ant-oat01-cli-tier-renewed",
              refresh_token: "sk-ant-ort01-cli-tier-renewed",
              expires_in: 28_800,
              scope: "user:inference user:profile user:sessions:claude_code"
            }}

  test "each step renews when it should, and the login is gone from its folder" do
    {home, claude, api} = home!(@renewed)
    spare = spare!(home)

    assert SharedLogin.run(spare, Path.join(home, "work"), claude) == %{
             both: {:answered, :answered},
             first_renewed: {:answered, :renewed},
             new_renewal_token: true,
             second_on_old_token: :answered,
             second_renewed: {:answered, :renewed},
             first_after: {:answered, :renewed}
           }

    refute File.exists?(Path.join(spare, ".credentials.json"))
    renewals = Enum.count(ScriptedApi.requests(api), &({&1.method, &1.host, &1.path} == @token))
    assert renewals == 3
  end

  # 2.1.322 answers the turn of a refused renewal, on the token it still holds; 2.1.354 does not.
  # On both the file is blank after it, and the next turn is logged out.
  test "a refused renewal leaves a blank login, whatever its own turn answers" do
    {home, claude, _api} = home!({400, %{error: "invalid_grant"}})
    found = SharedLogin.run(spare!(home), Path.join(home, "work"), claude)
    assert %{both: {:answered, :answered}, second_on_old_token: :answered} = found
    assert %{first_renewed: {first, :blank}, second_renewed: {second, :blank}} = found
    assert first in [:answered, :logged_out] and second == first
    assert %{new_renewal_token: false, first_after: {:logged_out, :blank}} = found
  end

  test "a folder that is not marked spare, or was used, is refused" do
    dir = TestHost.test_dir()
    assert SharedLogin.spare(dir) == {:refused, :no_marker}
    File.write!(Path.join(dir, "SPARE_LOGIN"), "")
    assert SharedLogin.spare(dir) == {:refused, :no_login_file}
    File.mkdir_p!(Path.join(dir, "projects"))
    assert SharedLogin.spare(dir) == {:refused, :sessions_ran_here}
  end

  defp home!(answer) do
    script = %{"ready" => [{:text, "ready"}]}

    %{home: home, claude: claude, api: api} =
      start_cli_home!(script, accounts: %{@token => answer})

    {home, claude, api}
  end

  # The seeded folder of account `one`, marked.
  defp spare!(home) do
    dir = config_dir(%{home: home}, "one")
    File.write!(Path.join(dir, "SPARE_LOGIN"), "")
    dir
  end
end
