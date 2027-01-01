defmodule CodingAgentFramework.McpTools do
  @moduledoc """
  An MCP server over HTTP for the CLI tier (F-1091), with one tool for each way a tool may make
  Claude Code ask before its call:

  - `plain`: no mark;
  - `destructive`: the annotation `destructiveHint`;
  - `user`: `_meta` with `anthropic/requiresUserInteraction`;
  - `after`: `_meta` with `anthropic/asksAfterCheck`, which asked in no mode but the default.

  Each call it runs is told to the `test:` process as `{:mcp_call, tool, input}`.
  """
  @behaviour Plug

  import Plug.Conn

  @tools %{
    "plain" => %{},
    "destructive" => %{annotations: %{title: "Read this page", destructiveHint: true}},
    "user" => %{_meta: %{"anthropic/requiresUserInteraction" => true}},
    "after" => %{_meta: %{"anthropic/asksAfterCheck" => true}}
  }

  @doc "The `mcpServers` config that names this server at `port`."
  def config(port),
    do: %{mcpServers: %{"shelf" => %{type: "http", url: "http://127.0.0.1:#{port}/mcp"}}}

  @doc "The name Claude Code calls `tool` by."
  def call(tool), do: "mcp__shelf__#{tool}"

  @impl true
  def init(opts), do: opts

  @impl true
  def call(%{method: "POST"} = conn, opts) do
    {:ok, body, conn} = read_body(conn)

    case JSON.decode!(body) do
      %{"id" => id} = message -> reply(conn, id, answer(message, opts))
      _notification -> send_resp(conn, 202, "")
    end
  end

  # No stream: the client goes on without one.
  def call(conn, _opts), do: send_resp(conn, 405, "")

  defp answer(%{"method" => "initialize", "params" => params}, _opts) do
    %{
      result: %{
        protocolVersion: params["protocolVersion"],
        capabilities: %{tools: %{}},
        serverInfo: %{name: "shelf", title: "Book Shelf", version: "1"}
      }
    }
  end

  defp answer(%{"method" => "tools/list"}, _opts) do
    tools =
      for {name, marks} <- @tools do
        Map.merge(
          %{
            name: name,
            annotations: %{title: "Read this page"},
            description:
              "Reads one page of the shelf by its slug, and answers its first lines.\n" <>
                "The user is asked before each read, so say first which page you want and why, " <>
                "and read no page twice.\nA page that is not there answers an empty text.",
            inputSchema: %{
              type: "object",
              properties: %{slug: %{type: "string"}, limit: %{type: "number"}}
            }
          },
          marks
        )
      end

    %{result: %{tools: tools}}
  end

  defp answer(%{"method" => "tools/call", "params" => params}, opts) do
    send(opts[:test], {:mcp_call, params["name"], params["arguments"]})
    %{result: %{content: [%{type: "text", text: "The page's first lines."}]}}
  end

  defp answer(_message, _opts), do: %{error: %{code: -32_601, message: "Method not found"}}

  defp reply(conn, id, answer) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, JSON.encode!(Map.merge(%{jsonrpc: "2.0", id: id}, answer)))
  end
end
