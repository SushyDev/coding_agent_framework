defmodule CodingAgentFramework.Cli.RenewLoginTest do
  # Which command of Claude Code renews a login that nears its end, for a host where no session
  # runs (F-891, D). On placeholder tokens and the scripted server: the login file is written anew
  # before each command, and each says whether it asked for a renewal, what else it asked for, and
  # whose token the file holds after it.
  #
  #   - `commands`: each command on a login that ends in one minute;
  #   - `ends`: the plain turn and the three cheapest, on logins that end later or ended before.
  #
  # Run it with
  #
  #     mix test --only cli:record apps/caf_real/test/cli_renew_login_test.exs
  use CodingAgentFramework.CliCase, async: true

  alias CodingAgentFramework.{Host, ScriptedApi, Shell, TestHost}

  @moduletag cli: :record
  @moduletag timeout: 900_000

  @token {"POST", "platform.claude.com", "/v1/oauth/token"}
  @granted {200,
            %{
              access_token: "renewed",
              refresh_token: "renewal-2",
              expires_in: 28_800,
              scope: "user:inference user:profile user:sessions:claude_code",
              token_type: "Bearer"
            }}

  @commands [
    ~w(auth status),
    ~w(mcp list),
    ~w(plugin list),
    ["-p", "/usage"],
    ["-p", "/status"],
    ["-p", "/cost"],
    ["-p", "/context"],
    ["-p", "go ready", "--model", "haiku"]
  ]

  test "the commands that renew a login near its end" do
    ctx = start_cli_home!(%{"ready" => [{:text, "ready"}]}, accounts: %{@token => @granted})
    ctx = Map.put(ctx, :dir, config_dir(ctx, "one"))

    commands = for args <- @commands, do: {args, run(ctx, args, 60)}
    IO.puts("\ncommands: " <> inspect(commands, pretty: true, limit: :infinity))

    # The turn, and the commands that asked for the least: no model, and no more than the profile.
    ends =
      for args <- [List.last(@commands) | Enum.take(@commands, 3)],
          seconds <- [-60, 60, 240, 360, 900],
          do: {args, seconds, run(ctx, args, seconds)}

    IO.puts("\nends: " <> inspect(ends, pretty: true, limit: :infinity))

    assert %{renewals: 1, file: "renewed"} = commands |> List.last() |> elem(1)

    # What `ClaudeCLI.renew/2` runs, at the ends `Logins.Lender` runs it at.
    for {~w(plugin list), seconds, seen} <- ends, seconds <= 240 do
      assert %{status: 0, renewals: 1, model: 0, file: "renewed"} = seen
    end
  end

  defp run(ctx, args, ends_in) do
    login!(ctx, ends_in)
    asked = length(ScriptedApi.requests(ctx.api))
    began = System.monotonic_time(:millisecond)

    vars = ["CLAUDE_CONFIG_DIR=#{ctx.dir}", "HOME=#{ctx.home}"]
    # `-p` reads its stdin to the end, and a port's stays open.
    line = ["-c", ~S(exec "$@" < /dev/null), "sh", TestHost.program!(:env)] ++ vars
    host = Host.local("ws", TestHost.program!(:kill))

    answer =
      Shell.run(host, TestHost.program!(:sh), line ++ [ctx.claude | args],
        timeout: TestHost.scaled(90_000)
      )

    requests = ctx.api |> ScriptedApi.requests() |> Enum.drop(asked)
    file = ctx.dir |> Path.join(".credentials.json") |> File.read!() |> JSON.decode!()

    %{
      status: with({:ok, %{status: status}} <- answer, do: status),
      ms: System.monotonic_time(:millisecond) - began,
      renewals: Enum.count(requests, &(&1.path == "/v1/oauth/token")),
      model: Enum.count(requests, &(&1.path == "/v1/messages")),
      asked: requests |> Enum.map(& &1.path) |> Enum.uniq(),
      file: file["claudeAiOauth"]["accessToken"]
    }
  end

  defp login!(ctx, ends_in) do
    login = %{
      accessToken: "near-its-end",
      refreshToken: "renewal-1",
      expiresAt: System.os_time(:millisecond) + ends_in * 1_000,
      scopes: ~w(user:inference user:profile user:sessions:claude_code),
      subscriptionType: "max"
    }

    path = Path.join(ctx.dir, ".credentials.json")
    File.write!(path, JSON.encode!(%{claudeAiOauth: login}))
    File.chmod!(path, 0o600)
  end
end
