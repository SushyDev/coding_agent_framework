defmodule CodingAgentFramework.MCP.Plug do
  @moduledoc """
  The endpoint of `CodingAgentFramework.MCP`: MCP's HTTP transport, with no session, at
  `POST /mcp` from 127.0.0.1. Option: `mcp:` (the `MCP`). The embedding app serves it on
  127.0.0.1 at the port it gave `MCP`, with a server of its choice, as it serves `Intake`:

      {Bandit, ip: {127, 0, 0, 1}, port: 4791, plug: {CodingAgentFramework.MCP.Plug, mcp: mcp}}

  The caller is the agent of the `x-caf-token` header, and only that. A missing or unknown
  token gets 403 before the body is read, and writes no row; 403 too from another address, 404
  for another path, 405 for another method (there is no stream to `GET`). A request is one
  JSON-RPC message: `initialize`, `ping`, `tools/list` and `tools/call` get a JSON answer; a
  notification gets 202. A `tools/call` whose client closed its connection before the call's
  act, as a client does at its timeout, is refused `caller_gone` and does not act (F-853,
  `client/1`): it may have waited in the listening socket's backlog while the app restarted. A tool's outcome is its result's text, as JSON (`MCP.json/1`), with
  `isError` unless it is `ok`; the raw lines of a `look`, a `transcript` or a `service_logs`
  (`events`, `transcript`, `text`) follow it as their own text items, unescaped, each field
  naming its item as `{"text_item": n}` (F-435). A main session's `ask` answer ends with the
  line that has it push the ask to the operator's phone, as its own text item (F-483).
  `reload_tools`'s answer is an event stream that sends `notifications/tools/list_changed` before
  the result, and `initialize` says the server sends it (`listChanged`). `initialize` also
  sends `instructions`, the agents' rules (`MCP.instructions/0`): the rule on a delivered
  answer (F-468), then the rule on a push (F-483).

  The token of an agent whose row says that no process of it may live is refused by name (F-988,
  `ToolToken.tla`): `agent_ended` or `agent_stopped`, with a text. The row is read again once the body has
  come. A row that cannot be read refuses nothing: the call is answered `unknown`. Neither writes a row or
  acts. Both are a tool's outcome, not a status, since a client may drop its whole server for one. `tools/list`
  gets an error with the text, or 503. `initialize` and `ping` are answered: they tell nothing of any agent.

  With `take:`, which a node gives it (`CodingAgentFramework.MCP.OnNode.take/6`), it also serves a command
  (`CodingAgentFramework.MCP.Command`), under the same token. `POST /call` answers a new id.
  `POST /call/<tool>?id=<id>&wait=<ms>` has the tool's arguments as its body, and `POST /call?id=<id>&wait=<ms>`
  takes a call up. Its answer is the outcome's JSON: 200 for `ok`, 409 for `refused` and 410 for `unknown`. Any
  other is a text: 202 for a call with no outcome yet, 503 when nothing was made, 504 when nobody can say, and
  400 for a request out of shape.

      iex> plug = CodingAgentFramework.MCP.Plug
      iex> conn = Plug.Test.conn(:post, "/mcp", "{}") |> plug.call(plug.init(mcp: self()))
      iex> conn.status
      403
  """

  @behaviour Plug

  import Plug.Conn

  alias CodingAgentFramework.MCP

  @header "x-caf-token"
  @max_body 8_000_000
  @longest_wait 60_000
  @over %{"ok" => 200, "refused" => 409, "unknown" => 410}
  @not_over %{open: 202, unmade: 503, unsure: 504, bad: 400}
  @protocol "2025-06-18"
  # The raw fields of an answer that go as their own text item (`content/2`).
  @raw %{
    "look" => ["events", "transcript"],
    "transcript" => ["text"],
    "service_logs" => ["text"]
  }

  @impl true
  # `call:` makes a call and writes its answer: `MCP.answer/6`, or a node's `MCP.OnNode.call/6`. `words:`
  # gives the words, or nil, of a `look` or a `transcript` that another host did not answer, from its JSON.
  def init(opts) do
    mcp = Keyword.fetch!(opts, :mcp)
    here = &MCP.answer(mcp, &1, &2, &3, &4, &5)
    words = Keyword.get(opts, :words, fn _json -> nil end)
    %{mcp: mcp, call: Keyword.get(opts, :call, here), take: opts[:take], words: words}
  end

  @impl true
  def call(conn, %{mcp: mcp} = opts) do
    given = get_req_header(conn, @header)

    with {:path, {:ok, path}} <- {:path, served(conn.path_info, opts)},
         {:from, {127, 0, 0, 1}} <- {:from, conn.remote_ip},
         {:token, [token]} <- {:token, given},
         {:ok, _} <- caller(MCP.who(mcp, token)),
         {:method, "POST"} <- {:method, conn.method},
         {:ok, body, conn} <- read_body(conn, length: @max_body),
         # Asked again: its agent may have ended while the body came.
         {:ok, caller} <- caller(MCP.who(mcp, token)) do
      asked(path, conn, opts, caller, body)
    else
      {:path, _} -> send_resp(conn, 404, "")
      {:method, _} -> send_resp(conn, 405, "")
      {:from, _} -> send_resp(conn, 403, "")
      {:token, _} -> send_resp(conn, 403, "")
      {:refused, :unknown_token} -> send_resp(conn, 403, "")
      {:more, _, conn} -> send_resp(conn, 413, "")
      _ -> send_resp(conn, 400, "")
    end
  end

  # Who asks: the agent's name, or the outcome that each of its calls gets instead (F-988). A client
  # that got a status here might drop the whole server, so the request says it in its own form.
  defp caller({:ok, agent}), do: {:ok, agent}
  defp caller({:unknown, _} = unread), do: {:ok, unread}

  defp caller({:refused, {reason, agent}}) when reason in [:agent_ended, :agent_stopped] do
    status = if reason == :agent_ended, do: "ended", else: "stopped"

    text =
      "caf has the agent `#{agent}` as #{status}, so it takes no tool call from it. Nothing was " <>
        "done. The connection to caf works. A person can resume it."

    {:ok, {:refused, %{reason: reason, agent: agent, text: text}}}
  end

  defp caller(other), do: other

  defp served(["mcp"], _opts), do: {:ok, :mcp}
  defp served(["call"], %{take: take}) when take != nil, do: {:ok, {:call, nil}}
  defp served(["call", tool], %{take: take}) when take != nil, do: {:ok, {:call, tool}}
  defp served(_path, _opts), do: :error

  defp asked(:mcp, conn, opts, agent, body) do
    case JSON.decode(body) do
      {:ok, %{"jsonrpc" => "2.0", "method" => method} = msg} ->
        answer(conn, opts, agent, method, msg)

      _ ->
        send_resp(conn, 400, "")
    end
  end

  defp asked({:call, _}, conn, _opts, {:refused, _} = over, _body),
    do: told(conn, {:over, "refused", MCP.json(over)})

  defp asked({:call, _}, conn, _opts, {:unknown, _}, _body),
    do: told(conn, {:unmade, "The caller's row could not be read. Nothing was made."})

  defp asked({:call, tool}, conn, opts, agent, body) do
    conn = fetch_query_params(conn)

    case conn.query_params do
      %{"id" => id, "wait" => wait} ->
        with {:ok, wait} <- wait(wait),
             {:ok, call} <- call_of(tool, body),
             do: told(conn, opts.take.(agent, id, call, wait, fn -> client(conn) end)),
             else: (bad -> told(conn, bad))

      none when none == %{} and tool == nil ->
        send_resp(conn, 200, MCP.NodeCaller.new_id())

      _ ->
        told(conn, {:bad, "A call has `id` and `wait`."})
    end
  end

  defp wait(text) do
    case Integer.parse(text) do
      {ms, ""} when ms in 1..@longest_wait -> {:ok, ms}
      _ -> {:bad, "`wait` is 1 to #{@longest_wait} ms."}
    end
  end

  defp call_of(nil, _body), do: {:ok, nil}

  defp call_of(tool, body) do
    case JSON.decode(body) do
      # An alias is made as its tool, as at `/mcp`.
      {:ok, %{} = args} -> {:ok, {MCP.Renamed.tool(tool), args}}
      _ -> {:bad, "The arguments are no JSON object."}
    end
  end

  defp told(conn, {:over, kind, json}),
    do:
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(@over[kind], JSON.encode!(json))

  defp told(conn, {how, text}),
    do: conn |> put_resp_content_type("text/plain") |> send_resp(@not_over[how], text)

  # A notification has no id and gets no answer.
  defp answer(conn, _opts, _agent, _method, msg) when not is_map_key(msg, "id"),
    do: send_resp(conn, 202, "")

  defp answer(conn, _opts, _agent, "initialize", %{"id" => id} = msg) do
    result = %{
      protocolVersion: get_in(msg, ["params", "protocolVersion"]) || @protocol,
      capabilities: %{tools: %{listChanged: true}},
      serverInfo: %{name: "caf", version: "0.1.0"},
      # Claude Code shows a server's instructions to the agent beside its tools (F-468, F-483).
      instructions: MCP.instructions()
    }

    reply(conn, id, result)
  end

  defp answer(conn, _opts, _agent, "ping", %{"id" => id}), do: reply(conn, id, %{})

  defp answer(conn, _opts, {:refused, %{text: text}}, "tools/list", %{"id" => id}),
    do: send_json(conn, %{jsonrpc: "2.0", id: id, error: %{code: -32000, message: text}})

  defp answer(conn, _opts, {:unknown, _}, "tools/list", _msg), do: send_resp(conn, 503, "")

  # The caller's own list: the framework's tools and the app's its scope holds.
  defp answer(conn, opts, agent, "tools/list", %{"id" => id}) do
    case MCP.tools(opts.mcp, agent) do
      tools when is_list(tools) -> reply(conn, id, %{tools: tools})
      _not_read -> send_resp(conn, 503, "")
    end
  end

  # The answer is written through `MCP.answer/5`, so a report `run_delegate` took is answered
  # only once the write returned, and held again when it raised. The adapter's write returns
  # once the socket took every byte (Bandit: `:gen_tcp.send/2` answered `:ok`), and raises when
  # the socket refuses it; it cannot tell whether the client read the bytes. The exception is
  # raised again after `MCP` has heard of it, so the server sees what it would have seen.
  defp answer(conn, opts, agent, "tools/call", %{"id" => id, "params" => %{"name" => name} = p}) do
    args = Map.get(p, "arguments") || %{}
    # An alias runs as its tool, so `reload` also tells the client its tools changed.
    tool = MCP.Renamed.tool(name)

    write = &write(conn, opts, id, tool, &1)

    written =
      cond do
        is_tuple(agent) -> write.(agent)
        is_map(args) -> opts.call.(agent, tool, args, write, fn -> client(conn) end)
        true -> write.({:refused, {:bad, :args}})
      end

    case written do
      {:ok, conn} -> conn
      {:failed, e, stacktrace} -> reraise e, stacktrace
    end
  end

  defp answer(conn, _opts, _agent, _method, %{"id" => id}) do
    send_json(conn, %{jsonrpc: "2.0", id: id, error: %{code: -32601, message: "Method not found"}})
  end

  @doc """
  What the request's TCP connection says of its client, read from the kernel and taking no
  byte from the socket (F-853):

  - `:waiting` while the connection is open;
  - `{:gone, :closed}` once the client closed it, and `{:gone, :reset}` once it was reset;
  - `{:unknown, why}` when it cannot be read: `:no_socket` under a server other than Bandit,
    `{:os, os}` on a system with no reading here, `:no_reading` or `{:getopts, reason}` for a
    read that gave nothing, `{:state, n}` for a state this does not know.

  A client closes its connection at its timeout, so a closed one has read "timed out".

      iex> conn = Plug.Test.conn(:post, "/mcp", "{}")
      iex> CodingAgentFramework.MCP.Plug.client(conn)
      {:unknown, :no_socket}
  """
  @spec client(Plug.Conn.t()) :: :waiting | {:gone, :closed | :reset} | {:unknown, term}
  # Bandit gives a plug no public way to its socket, so this is the one place that knows its
  # private structs (Bandit 1.14, Thousand Island 1.6). Its test serves a real Bandit and fails
  # when this match stops matching, so an upgrade cannot turn the check off unseen.
  def client(%Plug.Conn{adapter: {Bandit.Adapter, %{transport: %{socket: socket}}}})
      when is_map_key(socket, :transport_module),
      do: tcp_state(socket.transport_module, socket.socket, reading(:os.type()))

  def client(_conn), do: {:unknown, :no_socket}

  # Each system's reading of a TCP socket's state, at level IPPROTO_TCP (6), the state in the
  # reading's first byte, and what each state means for a server's side of a connection. Linux:
  # `TCP_INFO`, `TCP_ESTABLISHED` 1, `TCP_CLOSE` 7 after a reset, `TCP_CLOSE_WAIT` 8 after a
  # close (measured, F-853). macOS: `TCP_CONNECTION_INFO`, `TCPS_ESTABLISHED` 4, `TCPS_CLOSED`
  # 0, `TCPS_CLOSE_WAIT` 5 (from its header; its test runs there).
  defp reading({:unix, :linux}),
    do: {11, %{1 => :waiting, 7 => {:gone, :reset}, 8 => {:gone, :closed}}}

  defp reading({:unix, :darwin}),
    do: {0x106, %{4 => :waiting, 0 => {:gone, :reset}, 5 => {:gone, :closed}}}

  defp reading(os), do: {:unknown, {:os, os}}

  defp tcp_state(_transport, _socket, {:unknown, _} = none), do: none

  defp tcp_state(transport, socket, {option, states}) do
    case transport.getopts(socket, [{:raw, 6, option, 256}]) do
      {:ok, [{:raw, 6, ^option, <<state, _::binary>>}]} ->
        Map.get(states, state, {:unknown, {:state, state}})

      # A socket that read the close answers no option at all.
      {:ok, _} ->
        {:unknown, :no_reading}

      {:error, reason} ->
        {:unknown, {:getopts, reason}}
    end
  end

  defp write(conn, opts, id, tool, outcome) do
    {:ok, outcome(conn, opts, id, tool, outcome)}
  rescue
    e -> {:failed, e, __STACKTRACE__}
  end

  defp outcome(conn, opts, id, tool, outcome) do
    {json, line} = pushed(MCP.json(outcome))
    words = if tool in ~w(look transcript), do: opts.words.(json)

    result = %{
      content: content(json, Map.get(@raw, tool, [])) ++ line ++ hint(outcome, words),
      isError: elem(outcome, 0) != :ok
    }

    if tool == "reload_tools" and elem(outcome, 0) == :ok do
      note = %{jsonrpc: "2.0", method: "notifications/tools/list_changed"}
      stream(conn, [note, rpc(id, result)])
    else
      reply(conn, id, result)
    end
  end

  # A look's, a transcript's or a service log's raw lines go as their own text item, after the
  # answer's JSON, so a line is not escaped a second time inside it (F-435, F-436): each `\n`
  # and `"` of the lines would cost a byte more. The field holds `{"text_item": n}`, the item's place in
  # `content`, counted from 1, the JSON being the first. A text with no line, such as `events`'
  # `not followed (interactive)`, stays in place.

  defp content(%{"ok" => ok} = json, [_ | _] = keys) when is_map(ok) do
    {ok, items} =
      Enum.reduce(keys, {ok, []}, fn key, {ok, items} ->
        case ok do
          %{^key => text} when is_binary(text) ->
            if String.contains?(text, "\n"),
              do:
                {Map.put(ok, key, %{"text_item" => length(items) + 2}),
                 items ++ [%{type: "text", text: text}]},
              else: {ok, items}

          _ ->
            {ok, items}
        end
      end)

    [%{type: "text", text: JSON.encode!(%{json | "ok" => ok})} | items]
  end

  defp content(json, _keys), do: [%{type: "text", text: JSON.encode!(json)}]

  # F-483: a main session's ask answer carries the line to push it, as its own last item, so the
  # agent reads it as written, never inside escaped JSON.
  defp pushed(%{"ok" => %{"push" => line} = ok} = json) when is_binary(line),
    do: {%{json | "ok" => Map.delete(ok, "push")}, [%{type: "text", text: line}]}

  defp pushed(json), do: {json, []}

  # F-557: a renamed tool's or argument's refusal carries, as its own last item, what to call
  # next, in plain words a session whose list predates the rename reads and follows. So does one
  # that `MCP.text/1` or `words:` has words for.
  defp hint(outcome, words) do
    case MCP.Renamed.hint(outcome) || MCP.text(outcome) || words do
      nil -> []
      text -> [%{type: "text", text: text}]
    end
  end

  defp rpc(id, result), do: %{jsonrpc: "2.0", id: id, result: result}
  defp reply(conn, id, result), do: send_json(conn, rpc(id, result))

  defp send_json(conn, value),
    do: conn |> put_resp_content_type("application/json") |> send_resp(200, JSON.encode!(value))

  # MCP's HTTP transport lets a POST answer with an event stream, which may carry messages to the
  # client before the response; the stream ends after it.
  defp stream(conn, messages) do
    body = Enum.map_join(messages, &"event: message\ndata: #{JSON.encode!(&1)}\n\n")
    conn |> put_resp_content_type("text/event-stream") |> send_resp(200, body)
  end
end
