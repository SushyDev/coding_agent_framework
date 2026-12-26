defmodule CodingAgentFramework.LinkListenerTest do
  # The node's socket. Tests are named after the invariants of `model/tla/Carrier.tla` they hold.
  use ExUnit.Case, async: true

  import CodingAgentFramework.LinkPair

  alias CodingAgentFramework.{Link.Listener, Link.Wire, TestHost}

  doctest Listener

  setup do
    Process.flag(:trap_exit, true)
    pair = start()
    %{pair: pair, path: Path.join(TestHost.test_dir(), "node/link.sock")}
  end

  defp listen(c), do: Listener.start_link(path: c.path, node: c.pair.node)

  defp dial(path) do
    {:ok, socket} = :gen_tcp.connect({:local, path}, 0, [:binary, active: false, packet: :line])
    socket
  end

  # The node speaks first, so a hello read here means that it took the connection.
  defp hello(socket) do
    {:ok, line} = :gen_tcp.recv(socket, 0, TestHost.scaled(5_000))
    {:ok, {:hello, hello}} = Wire.decode(line)
    hello
  end

  defp mode(path), do: Bitwise.band(File.stat!(path).mode, 0o777)

  test "only its user may reach it, and its end takes the file away", c do
    {:ok, listener} = listen(c)
    assert {mode(Path.dirname(c.path)), mode(c.path)} == {0o700, 0o600}
    socket = dial(c.path)
    assert %{"commit" => "c1"} = hello(socket)
    GenServer.stop(listener)
    refute File.exists?(c.path)
    assert {:error, :closed} = :gen_tcp.recv(socket, 0, TestHost.scaled(5_000))
  end

  test "a path that macOS would cut, and a folder others may enter, are refused by name", c do
    long = Path.join(Path.dirname(c.path), String.duplicate("a", 104))
    assert {:error, {:path_too_long, ^long, 103}} = listen(%{c | path: long})

    File.mkdir_p!(Path.dirname(c.path))
    File.chmod!(Path.dirname(c.path), 0o755)
    dir = Path.dirname(c.path)
    assert {:error, {:folder_open, ^dir, "755"}} = listen(c)
    assert mode(dir) == 0o755
    file = c.path
    File.write!(file, "")
    assert {:error, {:not_a_folder, ^file}} = listen(%{c | path: Path.join(file, "link.sock")})
  end

  test "a socket goes only when nobody answers on it", c do
    {:ok, listener} = listen(c)
    path = c.path
    assert {:error, {:in_use, ^path}} = listen(c)
    assert %{} = hello(dial(path))

    # A node that dies leaves its file.
    Process.exit(listener, :kill)
    assert_receive {:EXIT, ^listener, :killed}
    assert File.exists?(path)
    {:ok, next} = listen(c)
    assert %{} = hello(dial(path))
    GenServer.stop(next)

    File.write!(path, "a person's")
    assert {:error, {:not_a_socket, ^path}} = listen(c)
    assert File.read!(path) == "a person's"
  end

  test "EndIsItsOwn: a new connection ends the one before, whose end then changes nothing", c do
    {:ok, _} = listen(c)
    old = dial(c.path)
    hello(old)
    new = dial(c.path)
    hello(new)
    assert_receive {:node, {:cut, :replaced}}
    # The node closed it: a dead one does not stay open.
    assert {:error, :closed} = :gen_tcp.recv(old, 0, TestHost.scaled(5_000))
    :gen_tcp.close(old)

    :ok = :gen_tcp.send(new, ["no message", "\n"])
    assert_receive {:node, {:cut, :bad_line}}
    refute_received {:node, {:cut, _}}
  end

  test "a node may be a name, and a connection ends while nobody holds it", c do
    key = {:node, self()}
    {:ok, _} = Listener.start_link(path: c.path, node: {:via, :global, key})
    assert {:error, :closed} = :gen_tcp.recv(dial(c.path), 0, TestHost.scaled(5_000))
    :yes = :global.register_name(key, c.pair.node)
    assert {:ok, ~s({"hello":) <> _} = :gen_tcp.recv(dial(c.path), 0, TestHost.scaled(5_000))
  end

  test "a line may be as long as the bound, in however many pieces, and not one byte longer" do
    longest = Wire.longest()
    line = String.duplicate("a", longest)
    assert Wire.lines("", line <> "\nb") == {:ok, [line], "b"}
    assert Wire.lines("", line) == {:ok, [], line}
    refused = {:refused, {:line_too_long, longest}}
    assert Wire.lines("", line <> "a\n") == refused
    assert Wire.lines(line, "a") == refused

    pieces =
      for <<piece::binary-size(1_000) <- line <> "\n" <> String.duplicate("b", 999)>>, do: piece

    assert {[^line], rest} =
             Enum.reduce(pieces, {[], ""}, fn piece, {got, rest} ->
               {:ok, lines, rest} = Wire.lines(rest, piece)
               {got ++ lines, rest}
             end)

    assert rest =~ ~r/^b*$/
  end

  test "a line with no end is a cut, and fills no memory", c do
    {:ok, _} = listen(c)
    socket = dial(c.path)
    hello(socket)
    :gen_tcp.send(socket, String.duplicate("a", Wire.longest() + 1))
    longest = Wire.longest()

    assert_receive {:node,
                    {:cut, {:carrier, {:shutdown, {:refused, {:line_too_long, ^longest}}}}}}
  end
end
