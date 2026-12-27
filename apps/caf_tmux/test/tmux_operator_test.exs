defmodule CodingAgentFramework.TmuxOperatorTest do
  @moduledoc """
  `Tmux.CLI` with `operator:` (F-467): the server admits another OS user to attach and type,
  and opens its socket to the group. The other user is `nobody`, which Linux and macOS both
  have; the test reads tmux's own access list and the socket's mode, and attaches as no one.
  The server listens on a socket this test owns.
  """
  use ExUnit.Case, async: true

  import Bitwise
  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Host, Tmux}
  alias CodingAgentFramework.Tmux.CLI

  setup do
    dir = test_dir()
    socket = Path.join(dir, "tmux.sock")
    host = Host.local("test", program!(:kill))

    {:ok, server} =
      CLI.new(programs(host), {:socket, socket}, operator: "nobody", timeout: scaled(5_000))

    # The test owns this server; it ends it and its socket file whatever the test did.
    on_exit(fn -> Tmux.kill_server(server) end)
    {:ok, server: server, socket: socket}
  end

  test "each new session admits the operator, and opens the socket to the group", ctx do
    assert {:ok, "%" <> _} = Tmux.new_session(ctx.server, "alpha", [program!(:cat)], [])
    assert access(ctx.socket) =~ ~r/^nobody \(U,W\)$/m
    assert (File.stat!(ctx.socket).mode &&& 0o070) in [0o060, 0o070]
    assert (File.stat!(ctx.socket).mode &&& 0o007) == 0

    # tmux refuses to add a user twice; the second session finds it admitted.
    assert {:ok, "%" <> _} = Tmux.new_session(ctx.server, "beta", [program!(:cat)], [])
    assert {:ok, [_, _]} = Tmux.list_panes(ctx.server)
  end

  test "an operator needs a socket on this machine" do
    host = Host.local("test", program!(:kill))

    assert CLI.new(programs(host), {:name, "agents"}, operator: "nobody") ==
             {:refused, {:operator, :needs_local_socket}}

    remote = Host.ssh("box", program!(:ssh), "box", program!(:kill))

    assert CLI.new(programs(remote), {:socket, "/x/tmux.sock"}, operator: "nobody") ==
             {:refused, {:operator, :needs_local_socket}}
  end

  defp access(socket) do
    {out, 0} = System.cmd(program!(:tmux), ["-S", socket, "server-access", "-l"])
    out
  end
end
