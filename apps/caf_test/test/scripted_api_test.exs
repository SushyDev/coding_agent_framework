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

  defp ask(ctx, text) when is_binary(text), do: ask(ctx, [%{role: "user", content: text}])

  defp ask(ctx, messages) do
    body =
      JSON.encode!(%{
        stream: true,
        tools: [%{name: "Bash"}],
        messages: messages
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

  test "a compaction is known by its prompt, whatever follows it" do
    ctx = start!(script: %{"work" => [{:text, "Noted."}]})
    prompt = %{role: "user", content: [%{type: "text", text: @asks}]}
    work = [%{role: "user", content: "go work"}, %{role: "assistant", content: "Noted."}]
    after_it = [%{role: "system", content: "A reminder."}, %{role: "user", content: "1. More:"}]

    assert ctx |> ask(work ++ [prompt | after_it]) |> until("message_stop") =~ "Scripted 1."

    assert [%{scenario: "compact", titles: [{1, "Work"}], asked: asked}] =
             ScriptedApi.requests(ctx.api)

    assert [%{role: "user"}, %{role: "system", size: 11, head: "A reminder."}, _] = asked
  end

  test "an answered compaction prompt is none of a later turn" do
    ctx = start!(script: %{"work" => [{:text, "Noted."}]})
    prompt = %{role: "user", content: @asks}
    later = [%{role: "assistant", content: "No."}, %{role: "user", content: "go work"}]
    assert ctx |> ask([prompt | later]) |> until("message_stop") =~ "Noted."
    assert [%{scenario: "work"}] = ScriptedApi.requests(ctx.api)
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

  test "a usage step may report its tokens as cached for an hour" do
    ctx = start!(script: %{"warm" => [{:usage, {:cached, 150_000}, {:text, "Warm."}}]})
    answer = ctx |> ask("go warm") |> until("message_stop")
    assert answer =~ ~s("cache_creation_input_tokens":150000)
    assert answer =~ ~s("ephemeral_1h_input_tokens":150000)
    assert answer =~ ~s("input_tokens":10)
  end

  test "a judged step carries the server's verdict on its call" do
    call = {:tool, "Bash", %{"command" => "true"}}
    steps = %{"bad" => [{:judged, :flagged, call}], "good" => [{:judged, :not_flagged, call}]}
    ctx = start!(script: Map.put(steps, "plain", [call]))

    for {name, outcome} <- [{"bad", "flagged"}, {"good", "not_flagged"}] do
      answer = ctx |> ask("go #{name}") |> until("message_stop")
      [_, id] = Regex.run(~r/"id":"(toolu_\d+)"/, answer)
      [json] = Regex.run(~r/(?<=data: ).*"message_delta".*/, answer)
      assert %{"delta" => %{"stop_reason" => "tool_use"} = delta} = JSON.decode!(json)

      assert [%{"type" => "dangerous_tool_use", "status" => status}] = delta["safeguard_results"]
      assert %{"type" => "available", "tool_uses" => %{^id => verdict}} = status
      assert %{"type" => "evaluated", "outcome" => ^outcome} = verdict
    end

    refute ctx |> ask("go plain") |> until("message_stop") =~ "safeguard_results"
  end
end
