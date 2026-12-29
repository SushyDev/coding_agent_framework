defmodule CodingAgentFramework.MCPLateCallTest do
  # F-853 (`model/tla/LateCall.tla`): a tool call whose client is gone does not act. The test is
  # the client, over a real TCP connection to a real Bandit. Bandit takes one connection at a
  # time here, and the test holds that one open with no request. So each client after it waits
  # in the listening socket's backlog, as it would while the app restarts, until the test lets
  # the held one go. These tests run on each system the reading in `MCP.Plug.client/1` knows.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost, only: [scaled: 1, test_dir: 0]

  alias CodingAgentFramework.{Grants, MCP}

  defmodule StandIn do
    @moduledoc false
    # A `Mailbox` whose `message` tells the test it acted. A message `hold` waits for the test's
    # go, so the test can close the client while the act runs.
    def message(test, from, to, text, _opts) do
      send(test, {:message, self(), from, to, text})
      if text == "hold", do: receive(do: (:go -> :ok))
      {:ok, {:queued, 7}}
    end
  end

  defmodule Served do
    @moduledoc false
    # `MCP.Plug` as the app serves it, and then the test told which connection it served. A
    # write to a closed client may raise; the test is told then too.
    @behaviour Plug
    def init(opts), do: opts

    def call(conn, %{test: test, mcp: mcp}) do
      MCP.Plug.call(conn, MCP.Plug.init(mcp: mcp))
    after
      send(test, {:served, Plug.Conn.get_peer_data(conn).port})
    end
  end

  defmodule Probe do
    @moduledoc false
    # Tells the test what `MCP.Plug.client/1` read of this request's connection.
    @behaviour Plug
    def init(opts), do: opts

    def call(conn, %{test: test}) do
      send(test, {:client, MCP.Plug.client(conn)})
      Plug.Conn.send_resp(conn, 200, "")
    end
  end

  setup do
    tree = fn ->
      [
        %{name: "app-main", project: "app", parent: nil},
        %{name: "app-fix", project: "app", parent: "app-main"}
      ]
    end

    dir = test_dir()
    place = fn agent -> {:ok, %{project: "app", name: agent, worktree: dir}} end

    mcp =
      start_supervised!(
        {MCP,
         dir: dir,
         port: 4791,
         grants: Grants.new(tree),
         acts: :unused,
         mailbox: {StandIn, self()},
         delegates: {StandIn, self()},
         services: {StandIn, self()},
         workstation: "ws",
         tracker: {StandIn, self()},
         stream: {StandIn, self()},
         transcripts: nil,
         place: place,
         live: fn _ -> :ok end,
         last_run: fn _ -> nil end,
         tool_timeout: 600_000,
         margin: 60_000,
         efforts: ~w(low medium high)}
      )

    {:ok, path} = MCP.issue(mcp, "app-main")
    %{"mcpServers" => %{"caf" => server}} = path |> File.read!() |> JSON.decode!()
    %{mcp: mcp, token: server["headers"]["x-caf-token"]}
  end

  # A Bandit that takes one connection at a time, serving `plug`, and that one connection held.
  defp held(plug) do
    one = [num_acceptors: 1, num_connections: 1]
    opts = [plug: plug, ip: {127, 0, 0, 1}, port: 0, startup_log: false]
    server = start_supervised!({Bandit, opts ++ [thousand_island_options: one]})
    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    {port, connect(port)}
  end

  defp connect(port, opts \\ []) do
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false] ++ opts)
    socket
  end

  defp local_port(socket) do
    {:ok, {_, port}} = :inet.sockname(socket)
    port
  end

  # A whole `message` call, sent in one write, with `connection: close` so the answer ends with
  # the connection.
  defp request(ctx, text) do
    args = %{"to" => "app-fix", "text" => text}
    params = %{name: "message", arguments: args}
    body = JSON.encode!(%{jsonrpc: "2.0", id: 1, method: "tools/call", params: params})

    "POST /mcp HTTP/1.1\r\nhost: 127.0.0.1\r\nx-caf-token: #{ctx.token}\r\n" <>
      "content-type: application/json\r\ncontent-length: #{byte_size(body)}\r\n" <>
      "connection: close\r\n\r\n" <> body
  end

  # The answer's JSON-RPC result, read until the server closes the connection.
  defp answer(socket, got \\ "") do
    case :gen_tcp.recv(socket, 0, scaled(10_000)) do
      {:ok, more} ->
        answer(socket, got <> more)

      {:error, :closed} ->
        [_head, body] = String.split(got, "\r\n\r\n", parts: 2)
        %{"result" => %{"content" => [%{"text" => text} | _]}} = JSON.decode!(body)
        JSON.decode!(text)
    end
  end

  defp row(ctx, text) do
    Enum.filter(MCP.calls(ctx.mcp), &(JSON.decode!(&1.args)["text"] == text))
  end

  test "a call whose client closed before the accept is refused caller_gone and does not act",
       ctx do
    {port, hold} = held({Served, %{test: self(), mcp: ctx.mcp}})

    client = connect(port)
    :ok = :gen_tcp.send(client, request(ctx, "late"))
    gone = local_port(client)
    :ok = :gen_tcp.close(client)

    CodingAgentFramework.TestLog.capture_log(fn ->
      :ok = :gen_tcp.close(hold)
      assert_receive {:served, ^gone}, scaled(10_000)
    end)

    refute_received {:message, _, _, _, "late"}

    assert [%{state: "answered", outcome: outcome, client: "gone: closed"}] = row(ctx, "late")
    assert JSON.decode!(outcome) == %{"refused" => "caller_gone"}
  end

  test "a call whose client reset before the accept reaches no plug and writes no row", ctx do
    {port, hold} = held({Served, %{test: self(), mcp: ctx.mcp}})

    reset = connect(port, linger: {true, 0})
    :ok = :gen_tcp.send(reset, request(ctx, "reset"))
    :ok = :gen_tcp.close(reset)

    # A client that waits, queued behind it: its answer comes after the reset was taken.
    waiting = connect(port)
    :ok = :gen_tcp.send(waiting, request(ctx, "after"))

    CodingAgentFramework.TestLog.capture_log(fn ->
      :ok = :gen_tcp.close(hold)
      assert %{"ok" => _} = answer(waiting)
    end)

    # Thousand Island reads the peer's address before it hands the socket on, and closes one
    # that was reset (F-853's build note). An upgrade that changes this fails here.
    refute_received {:message, _, _, _, "reset"}
    assert row(ctx, "reset") == []
    assert [%{state: "answered", client: "waiting"}] = row(ctx, "after")
  end

  test "a client that waits gets its answer, and its row says it waited", ctx do
    {port, hold} = held({Served, %{test: self(), mcp: ctx.mcp}})

    client = connect(port)
    :ok = :gen_tcp.send(client, request(ctx, "hi"))
    :ok = :gen_tcp.close(hold)

    assert %{"ok" => _} = answer(client)
    assert_received {:message, _, "app-main", "app-fix", "hi"}
    assert [%{state: "answered", client: "waiting"}] = row(ctx, "hi")
  end

  test "a client that closes while its act runs: the act ends, and its row is answered", ctx do
    {port, hold} = held({Served, %{test: self(), mcp: ctx.mcp}})
    :ok = :gen_tcp.close(hold)

    client = connect(port)
    :ok = :gen_tcp.send(client, request(ctx, "hold"))
    served = local_port(client)
    assert_receive {:message, acting, "app-main", "app-fix", "hold"}, scaled(10_000)
    :ok = :gen_tcp.close(client)

    CodingAgentFramework.TestLog.capture_log(fn ->
      send(acting, :go)
      assert_receive {:served, ^served}, scaled(10_000)
    end)

    assert [%{state: "answered", outcome: outcome, client: "waiting"}] = row(ctx, "hold")
    assert %{"ok" => _} = JSON.decode!(outcome)
  end

  test "a reading that cannot tell acts and is named in the row; one that is gone does not",
       ctx do
    write = &{:ok, &1}
    args = &%{"to" => "app-fix", "text" => &1}

    assert {:ok, {:ok, {:queued, 7}}} =
             MCP.answer(ctx.mcp, "app-main", "message", args.("unread"), write, fn ->
               {:unknown, :no_reading}
             end)

    assert_received {:message, _, "app-main", "app-fix", "unread"}
    assert [%{state: "answered", client: "unknown: :no_reading"}] = row(ctx, "unread")

    assert {:ok, {:refused, :caller_gone}} =
             MCP.answer(ctx.mcp, "app-main", "message", args.("cut"), write, fn ->
               {:gone, :reset}
             end)

    refute_received {:message, _, _, _, "cut"}
    assert [%{state: "answered", outcome: outcome, client: "gone: reset"}] = row(ctx, "cut")
    assert JSON.decode!(outcome) == %{"refused" => "caller_gone"}

    # The operator's call has no connection, so it has no reading.
    {:ok, _} = MCP.answer(ctx.mcp, "app-main", "message", args.("none"), write, nil)
    assert [%{state: "answered", client: nil}] = row(ctx, "none")
  end

  # The one match on Bandit's private structs: a real Bandit's connection reads `:waiting`. A
  # Bandit whose structs changed reads `{:unknown, :no_socket}`, and so does a system with no
  # reading here (`{:unknown, {:os, _}}`): either fails this test.
  test "a real Bandit's open connection reads waiting through its private structs", _ctx do
    {port, hold} = held({Probe, %{test: self()}})
    :ok = :gen_tcp.close(hold)

    client = connect(port)
    :ok = :gen_tcp.send(client, "GET /x HTTP/1.1\r\nhost: 127.0.0.1\r\n\r\n")
    assert_receive {:client, reading}, scaled(10_000)
    assert reading == :waiting
  end
end
