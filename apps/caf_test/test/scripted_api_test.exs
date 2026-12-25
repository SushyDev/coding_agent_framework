defmodule CodingAgentFramework.ScriptedApiTest do
  # The stand-in's compaction steps, its usage and its held answers (F-884), asked as the CLI
  # asks: one streamed POST a connection.
  use ExUnit.Case, async: true

  alias CodingAgentFramework.{ScriptedApi, TestHost}

  @asks "Your summary should include the following sections:\n<summary>\n1. Work:\n</summary>"

  defp start!(opts) do
    api = start_supervised!({ScriptedApi, [dir: TestHost.test_dir()] ++ opts})
    %{"ANTHROPIC_BASE_URL" => url} = Map.new(ScriptedApi.env(api))
    %{api: api, port: URI.parse(url).port}
  end

  defp ask(ctx, text) do
    body =
      JSON.encode!(%{
        stream: true,
        tools: [%{name: "Bash"}],
        messages: [%{role: "user", content: text}]
      })

    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, ctx.port, [:binary, active: false])
    head = "POST /v1/messages HTTP/1.1\r\ncontent-length: #{byte_size(body)}\r\n\r\n"
    :ok = :gen_tcp.send(socket, head <> body)
    socket
  end

  defp until(socket, text, have \\ "") do
    if have =~ text do
      have
    else
      {:ok, more} = :gen_tcp.recv(socket, 0, 10_000)
      until(socket, text, have <> more)
    end
  end

  test "a held compaction sends its start, and the rest once released" do
    ctx = start!(script: %{}, compact: [{:hold, 60_000, :summary}])
    socket = ask(ctx, @asks)
    start = until(socket, "content_block_start\"")
    refute start =~ "Scripted 1."
    assert ScriptedApi.release(ctx.api) == 1
    assert until(socket, "message_stop", start) =~ "Scripted 1."
    assert ScriptedApi.release(ctx.api) == 0
    assert [%{scenario: "compact", status: 200}] = ScriptedApi.requests(ctx.api)
  end

  test "compaction requests take their steps in order, then the summary" do
    ctx = start!(script: %{}, compact: [{:error, 400}])
    assert ctx |> ask(@asks) |> until("scripted bad request") =~ "HTTP/1.1 400"
    assert ctx |> ask(@asks) |> until("message_stop") =~ "Scripted 1."
  end

  test "an `:always` step answers every compaction request from there on" do
    ctx = start!(script: %{}, compact: [:summary, {:always, {:error, 400}}])
    assert ctx |> ask(@asks) |> until("message_stop") =~ "Scripted 1."
    for _ <- 1..3, do: assert(ctx |> ask(@asks) |> until("scripted bad request") =~ " 400")
  end

  test "a usage step reports its input tokens" do
    ctx = start!(script: %{"full" => [{:usage, 290_000, {:text, "Full."}}]})
    assert ctx |> ask("go full") |> until("message_stop") =~ ~s("input_tokens":290000)
    assert ctx |> ask("go on") |> until("message_stop") =~ ~s("input_tokens":1200)
  end
end
