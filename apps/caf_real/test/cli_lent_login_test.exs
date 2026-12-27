defmodule CodingAgentFramework.Cli.LentLoginTest do
  # Whether Claude Code works on a login file without the token that renews it (F-891, D). The
  # host that holds the login renews it, and lends each other host only the token that runs the
  # model. A lent copy cannot renew, so it cannot end the login it was made from.
  #
  # One running session takes every step, on placeholder tokens and the scripted server:
  #
  #   - `lent`: a turn on the lent token;
  #   - `replaced`: a turn at once after the file was replaced with a newer token, as the lender
  #     does before the old one ends;
  #   - `refused`: a turn once the service refuses the old one;
  #   - `none_left`: a turn once it refuses the newer one too and no other came;
  #   - `came_late`: a turn after another one came;
  #   - `new_process`: a turn of a second process on the same file.
  #
  # Each answers the turn's result, the tokens the model was asked with, the count of renewals
  # asked for, and whether the file is still as it was lent. Run it with
  #
  #     mix test --only cli:record apps/caf_real/test/cli_lent_login_test.exs
  use CodingAgentFramework.CliCase, async: true

  alias CodingAgentFramework.{ScriptedApi, StreamSession, TestHost, Timeline}

  @moduletag cli: :record

  # Both ways a copy can lack it: the field is left out, or it is empty as a refused renewal
  # leaves it.
  for {name, renewal} <- [left_out: %{}, empty: %{refreshToken: ""}] do
    test "a session on a login whose renewal token is #{name}" do
      found = run(unquote(Macro.escape(renewal)))
      IO.puts("\na lent login, renewal token #{unquote(name)}: #{inspect(found, pretty: true)}")

      assert %{result: "success", tokens: ["lent-1"], renewals: 0, file: :kept} = found.lent
      assert %{result: "success", renewals: 0, file: :kept} = found.replaced
      assert found.none_left.renewals == 0
      assert %{result: "success", tokens: ["lent-3"], file: :kept} = found.new_process
    end
  end

  defp run(renewal) do
    ctx = start_cli_home!(%{"ready" => [{:text, "ready"}]})
    ctx = Map.merge(ctx, %{renewal: renewal, dir: config_dir(ctx, "one")})
    lend!(ctx, "lent-1", hours(8))
    session = session!(ctx, :first)

    lent = turn(ctx, session)
    lend!(ctx, "lent-2", hours(8))
    replaced = turn(ctx, session)
    :ok = ScriptedApi.refuse_token(ctx.api, "lent-1")
    refused = turn(ctx, session)
    :ok = ScriptedApi.refuse_token(ctx.api, "lent-2")
    lend!(ctx, "lent-2", 1)
    none = turn(ctx, session)
    lend!(ctx, "lent-3", hours(8))
    late = turn(ctx, session)

    %{
      lent: lent,
      replaced: replaced,
      refused: refused,
      none_left: none,
      came_late: late,
      new_process: turn(ctx, session!(ctx, :second))
    }
  end

  defp hours(n), do: System.os_time(:millisecond) + n * 3_600_000

  # Written beside and renamed, so the session never reads half a file.
  defp lend!(ctx, token, expires_at) do
    login =
      Map.merge(ctx.renewal, %{
        accessToken: token,
        expiresAt: expires_at,
        scopes: ~w(user:inference user:profile user:sessions:claude_code),
        subscriptionType: "max"
      })

    beside = Path.join(ctx.dir, "lent.new")
    File.write!(beside, JSON.encode!(%{claudeAiOauth: login}))
    File.chmod!(beside, 0o600)
    File.rename!(beside, Path.join(ctx.dir, ".credentials.json"))
  end

  defp session!(ctx, id) do
    timeline = start_supervised!({Timeline, []}, id: {:timeline, id})
    cwd = Path.join(ctx.home, "work-#{id}")
    File.mkdir_p!(cwd)
    wrapper = Path.join(ctx.home, "bin/session-#{id}")

    vars = "'CLAUDE_CONFIG_DIR=#{ctx.dir}' 'HOME=#{cwd}'"
    env = TestHost.program!(:env)
    File.write!(wrapper, "#!/bin/sh\nexec #{env} #{vars} '#{ctx.claude}' \"$@\"\n")
    File.chmod!(wrapper, 0o755)

    args =
      ~w(-p --verbose --input-format stream-json --output-format stream-json --model sonnet)

    opts = [claude: wrapper, args: args, cwd: cwd, timeline: timeline]
    pid = start_supervised!({StreamSession, opts}, id: {:session, id})
    %{pid: pid, timeline: timeline}
  end

  # One turn, and what it did: read as what came after it was asked for.
  defp turn(ctx, session) do
    lines = length(Timeline.entries(session.timeline))
    asked = length(ScriptedApi.requests(ctx.api))
    file = File.read!(Path.join(ctx.dir, ".credentials.json"))

    content = [%{type: "text", text: "go ready"}]
    StreamSession.write(session.pid, %{type: "user", message: %{role: "user", content: content}})

    ended = fn ->
      new = session.timeline |> Timeline.entries() |> Enum.drop(lines)

      case Enum.find(new, &(&1.from == :exit or String.starts_with?("#{&1.what}", "result"))) do
        nil -> {:not_yet, Enum.map(new, & &1.what)}
        entry -> {:ok, {entry, new}}
      end
    end

    assert {:ok, {entry, new}} = TestHost.await_or_timeout(ended, TestHost.scaled(120_000))
    requests = ctx.api |> ScriptedApi.requests() |> Enum.drop(asked)

    %{
      result: if(entry.from == :exit, do: {:exit, entry.what}, else: entry.data["subtype"]),
      error: entry.data && entry.data["is_error"],
      errors: for(%{data: %{"error" => why}} <- new, is_binary(why), do: why),
      tokens: for(%{host: nil, token: token} <- requests, uniq: true, do: token),
      renewals: Enum.count(requests, &(&1.path == "/v1/oauth/token")),
      asked: for(%{host: nil} = r <- requests, do: {r.token, r.status}),
      file: after_turn(ctx, file)
    }
  end

  defp after_turn(ctx, before) do
    case File.read(Path.join(ctx.dir, ".credentials.json")) do
      {:ok, ^before} -> :kept
      {:ok, text} -> {:changed, JSON.decode!(text)["claudeAiOauth"]}
      {:error, why} -> why
    end
  end
end
