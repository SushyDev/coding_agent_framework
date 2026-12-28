defmodule CodingAgentFramework.LinkCarrierTest do
  # The dials, with a stand-in for ssh that runs the real `nc` on the node's real socket, and once
  # with the real ssh.
  use ExUnit.Case, async: true

  import CodingAgentFramework.LinkPair

  alias CodingAgentFramework.{Host, Link, Store, TestHost, TestSshd}
  alias CodingAgentFramework.Link.{Carrier, Heard, Listener}

  # Longer than what the pipes and the sockets between the two sides hold at once.
  defp text, do: String.duplicate("é", 400_000)

  defmodule Tap do
    # Stands before the node and tells the test each line that reached it.
    use GenServer
    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)
    @impl true
    def init({node, test}), do: {:ok, {node, test}}
    @impl true
    def handle_call({_sent, {:connect, carrier}}, _, {node, _} = s),
      do: {:reply, Link.Node.connect(node, carrier), s}

    @impl true
    def handle_info(line, {node, test} = s) do
      send(node, line)
      send(test, {:reached, line})
      {:noreply, s}
    end
  end

  setup do
    dir = TestHost.test_dir()
    pair = start()
    tap = start_supervised!({Tap, {pair.node, self()}})
    socket = Path.join(dir, "n/link.sock")
    %{dir: dir, pair: pair, tap: tap, socket: socket, host: stand_in(dir)}
  end

  # Takes ssh's words. `mode` says what it does with them. `head` holds its output back until it
  # ends, so the shell itself brings the hello over.
  defp stand_in(dir) do
    [sh, cat, head, sleep] = for p <- [:sh, :cat, :head, :sleep], do: TestHost.program!(p)
    ssh = Path.join(dir, "ssh")

    File.write!(ssh, """
    #!#{sh}
    echo "$*" > #{dir}/words
    echo $$ > #{dir}/pid
    for word; do last=$word; done
    half() { read -r hello; printf '%s\\n' "$hello"; #{head} -c 100000; }
    read -r mode < #{dir}/mode
    case $mode in
    join) exec #{sh} -c "$last" ;;
    half_fact)
      # Like ssh, it ends at once and does not wait for `nc`, which must not hold its output open:
      # a port tells the exit only once that is closed.
      exec 3<&0
      trap 'exit 255' TERM
      #{sh} -c "$last" <&3 2>/dev/null | {
        half
        echo "Connection to box closed by remote host."
        read -r go < #{dir}/go
        kill -TERM $$
      } &
      wait ;;
    half_order) half | #{sh} -c "$last" ;;
    # It does not end with its input, so only the dial can end it.
    hang) #{cat} #{dir}/text; exec #{sleep} 60 ;;
    *) #{cat} #{dir}/text; exit $mode ;;
    esac
    """)

    File.chmod!(ssh, 0o755)
    Host.ssh("box", ssh, "box", TestHost.program!(:kill), options: ["-F", "/dev/null"])
  end

  defp mode(c, mode, text \\ "") do
    File.write!(Path.join(c.dir, "text"), text)
    File.write!(Path.join(c.dir, "mode"), "#{mode}\n")
  end

  defp listen(c), do: start_supervised!({Listener, path: c.socket, node: c.tap})

  # A wait ends when the test sends its message.
  defp carry_with(c, opts \\ []) do
    me = self()

    given = [
      link: c.pair.link,
      host: c.host,
      nc: TestHost.program!(:nc),
      socket: c.socket,
      reaper: nil,
      hello: TestHost.scaled(10_000),
      last_word: TestHost.scaled(10_000),
      notify: &send(me, {:carrier, &1}),
      timer: fn message, ms -> send(me, {:timer, message, ms}) end
    ]

    start_supervised!({Carrier, Keyword.merge(given, opts)})
  end

  defp again(carrier) do
    assert_receive {:timer, message, _}
    send(carrier, message)
  end

  defp pid(c),
    do: c.dir |> Path.join("pid") |> File.read!() |> String.trim() |> String.to_integer()

  test "one ssh carries both ways, and its end is a cut that heals", c do
    mode(c, :join)
    listen(c)
    carrier = carry_with(c)
    assert_receive {:carrier, {:hello, 1}}
    assert_receive {:link, {:state, :up}}

    words = File.read!(Path.join(c.dir, "words"))
    assert words =~ "-F /dev/null -o BatchMode=yes -o ConnectTimeout=5"
    assert words =~ "ServerAliveInterval=3 -o ServerAliveCountMax=2"

    {:ok, [1]} = Link.Node.write(c.pair.node, [row("call")])
    assert_receive {:link, {:cue, {:called, 1}}}

    {:ok, _} = TestHost.kill(pid(c), "-KILL")
    assert_receive {:carrier, {:cut, 1, {:ended, 137, ""}, 500}}
    assert {:ok, %{dial: :waiting, cuts: 1, dials: 1}} = Carrier.status(carrier)
    {:ok, [2]} = Link.Node.write(c.pair.node, [row("call")])
    again(carrier)
    assert_receive {:link, {:cue, {:called, 2}}}
    assert read(c.pair, :link, "SELECT n FROM seen") == [[1], [2]]

    # A stop ends the ssh, and the node sees it.
    ssh = pid(c)
    stop_supervised!(Carrier)
    refute TestHost.alive?(ssh)
    assert_receive {:node, {:cut, {:carrier, {:shutdown, :closed}}}}
  end

  test "NotMixed: a fact cut in its middle is applied once, by the next connection", c do
    mode(c, :half_fact)
    go = Path.join(c.dir, "go")
    {_, 0} = System.cmd(TestHost.program!(:mkfifo), [go])
    {:ok, [1]} = Link.Node.write(c.pair.node, [row("call", body: %{text: text()})])
    listen(c)
    carrier = carry_with(c)
    # ssh's own last word comes behind the half fact, and is read before ssh ends. The reason is
    # that it ended, and holds nothing of either.
    assert_receive {:link, {:cut, :bad_line}}
    {_, 0} = System.cmd(TestHost.program!(:sh), ["-c", ~S(echo go > "$0"), go])
    assert_receive {:carrier, {:cut, 1, {:ended, 255, ""}, _}}
    refute_received {:link, {:cue, _}}
    mode(c, :join)
    again(carrier)
    assert_receive {:link, {:cue, {:called, 1}}}
    assert read(c.pair, :link, "SELECT n FROM seen") == [[1]]
  end

  test "NotMixed: an order cut in its middle is stored once, by the next connection", c do
    mode(c, :half_order)
    {:ok, [1]} = Link.write(c.pair.link, [row("msg", body: %{text: text()})])
    listen(c)
    carrier = carry_with(c)
    # Most of the order was still on its way to ssh.
    assert_receive {:carrier, {:cut, 1, {:ended, _, ""}, _}}
    assert {:ok, []} = Link.Node.orders(c.pair.node, 0)
    mode(c, :join)
    again(carrier)
    assert_receive {:reached, {:link_in, _, "{\"n\":1," <> _}}
    assert {:ok, [%{n: 1, body: body}]} = Link.Node.orders(c.pair.node, 0)
    assert body["text"] == text()
  end

  test "each reason is a value, and the wait grows to its cap until a hello", c do
    mode(c, 255, "ssh: connect to host box port 22: Connection refused\r\n")
    carrier = carry_with(c, again: {500, 1_500})

    assert_receive {:carrier, {:cut, 1, {:unreachable, "ssh: connect" <> _}, 500}}
    mode(c, 255, "me@box: Permission denied (publickey).\r\n")
    again(carrier)
    assert_receive {:carrier, {:cut, 2, {:key_refused, _}, 1_000}}
    mode(c, 255, "Host key verification failed.\r\n")
    again(carrier)
    assert_receive {:carrier, {:cut, 3, {:host_key, _}, 1_500}}
    mode(c, 127, "sh: nc: not found\n")
    again(carrier)
    assert_receive {:carrier, {:cut, 4, {:ended, 127, "sh: nc: not found"}, 1_500}}

    # The real nc: no socket, then the file of a node that died.
    mode(c, :join)
    again(carrier)
    assert_receive {:carrier, {:cut, 5, {:no_node, "nc: " <> _}, 1_500}}
    dead(c.socket)
    again(carrier)
    assert_receive {:carrier, {:cut, 6, {:no_node, _}, 1_500}}
    assert {:ok, %{cuts: 0, dials: 6, last: {:no_node, _}}} = Carrier.status(carrier)

    listen(c)
    again(carrier)
    assert_receive {:carrier, {:hello, 7}}
    {:ok, _} = TestHost.kill(pid(c), "-KILL")
    assert_receive {:carrier, {:cut, 7, _, 500}}
  end

  defp dead(path) do
    File.mkdir_p!(Path.dirname(path))
    File.chmod!(Path.dirname(path), 0o700)
    {:ok, socket} = :gen_tcp.listen(0, ifaddr: {:local, path})
    :gen_tcp.close(socket)
    true = File.exists?(path)
  end

  test "an ssh that says nothing is ended, and a connection alone sets no wait back", c do
    mode(c, :hang)
    # Room for the stand-in to write its pid before the dial ends it.
    carrier = carry_with(c, hello: TestHost.scaled(1_000))
    assert_receive {:carrier, {:cut, 1, :no_hello, 500}}
    refute TestHost.alive?(pid(c))
    again(carrier)
    assert_receive {:carrier, {:cut, 2, :no_hello, 1_000}}
    assert {:ok, %{cuts: 0}} = Carrier.status(carrier)
  end

  test "a host of another version is joined, not dialed again and again", c do
    mode(c, :hang, ~s(Welcome to box\n{"hello":{"v":99,"commit":"c9"}}\n))
    carrier = carry_with(c)
    assert_receive {:carrier, {:hello, 1}}
    assert state(c.pair, :link) == {:old, 99, "c9"}
    assert {:ok, %{dial: :joined}} = Carrier.status(carrier)
  end

  test "after the hello a line that is no message is a cut, and its ssh is ended", c do
    mode(c, :hang, ~s({"hello":{"v":99,"commit":"c9"}}\nnot a message\n))
    carry_with(c, last_word: 100)
    assert_receive {:link, {:cut, :bad_line}}
    assert_receive {:carrier, {:cut, 1, :bad_line, 500}}
    refute TestHost.alive?(pid(c))
  end

  test "a new Link is dialed for, since a restart of the side is a cut", c do
    mode(c, :join)
    listen(c)
    # A name that only `GenServer` can look up, and that nobody holds between the two.
    key = {:link, self()}
    name = {:via, :global, key}
    :yes = :global.register_name(key, c.pair.link)
    carrier = carry_with(c, link: name)
    assert_receive {:carrier, {:hello, 1}}
    pair = restart(c.pair, :link)
    assert_receive {:carrier, {:cut, 1, :no_link, 500}}
    again(carrier)
    assert_receive {:carrier, {:cut, 2, :no_link, 1_000}}
    :yes = :global.register_name(key, pair.link)
    again(carrier)
    assert_receive {:carrier, {:hello, 3}}
  end

  test "a closed Link is a dial that failed, and says why", c do
    mode(c, :join)
    listen(c)
    {:ok, held} = TestHost.await(fn -> Store.hold(c.pair.opts.link[:path]) end)
    :ok = stop_supervised!(:link)
    pair = run(c.pair, :link)
    carrier = carry_with(c, link: pair.link)
    assert_receive {:carrier, {:cut, 1, :store_busy, 500}}, TestHost.scaled(10_000)
    assert {:ok, %{dial: :waiting, last: :store_busy}} = Carrier.status(carrier)

    :ok = Store.let_go(held)
    again(carrier)
    assert_receive {:carrier, {:hello, 2}}, TestHost.scaled(5_000)
  end

  # A host's parts, with a Link of their own on the store of the pair's.
  defp group(c, started) do
    me = self()
    mode(c, :join)
    listen(c)
    :ok = stop_supervised!(:link)

    start_supervised!(
      {Link.Host,
       host: "mac",
       notify: &send(me, {:host, &1}),
       started: started,
       link: Keyword.drop(c.pair.opts.link, [:host, :notify]),
       reads: [answers: %{"rule" => &{:ok, &1}}],
       carrier: [
         host: c.host,
         nc: TestHost.program!(:nc),
         socket: c.socket,
         reaper: nil,
         hello: TestHost.scaled(10_000)
       ]}
    )
  end

  test "a link that is held fails no start of its host, and its first hello names the reads", c do
    me = self()

    group(c, fn part, pid ->
      if part == :link, do: :sys.suspend(pid)
      send(me, {:started, part, pid})
    end)

    assert_received {:started, :link, link}
    assert_received {:started, :carrier, _}
    :ok = :sys.resume(link)
    # The node is up once it has read the instance's hello.
    assert_receive {:node, {:state, :up}}, TestHost.scaled(10_000)
    assert TestHost.state_of(c.pair.node).theirs == ["rule"]
  end

  test "a host's parts start again together, and what was written crosses", c do
    me = self()
    group(c, &send(me, {:started, &1, &2}))

    up = fn ->
      assert_receive {:host, {:link, {:state, :up}}}, TestHost.scaled(5_000)

      parts =
        for part <- [:heard, :link, :reads, :carrier], into: %{} do
          assert_receive {:started, ^part, pid}
          {part, pid}
        end

      assert {:ok, %{host: "mac", state: :heard}} = Heard.read(parts.heard)
      parts
    end

    # Each one that ends takes the others with it, and the ssh of the one that dials.
    Enum.reduce([heard: 1, link: 2, reads: 3], up.(), fn {part, n}, before ->
      ssh = pid(c)
      Process.exit(before[part], :kill)
      now = up.()
      assert Map.values(now) -- Map.values(before) == Map.values(now)
      refute Enum.any?(Map.values(before), &Process.alive?/1)
      refute TestHost.alive?(ssh)

      {:ok, [^n]} = Link.write(now.link, [row("msg")])
      assert_receive {:node, {:took, ^n}}, TestHost.scaled(5_000)
      now
    end)
  end

  test "HungIsShown: a node that hangs behind a live ssh is cut, and its orders come once", c do
    me = self()
    timer = &send(me, {:heard_timer, &1, &2})
    heard = start_supervised!({Heard, host: "mac", timer: timer})
    assert_receive {:heard_timer, _, _}

    notify = fn event ->
      Heard.event(heard, event)
      send(me, {:link, event})
    end

    bound = TestHost.scaled(1_000)
    opts = Keyword.merge(c.pair.opts.link, ask: bound, answer: bound, notify: notify)
    pair = put_in(c.pair, [:opts, :link], opts) |> restart(:link)
    mode(c, :join)
    listen(c)
    carrier = carry_with(c, link: pair.link)
    assert_receive {:link, {:state, :up}}

    :ok = :sys.suspend(pair.node)
    {:ok, [1, 2]} = Link.write(pair.link, [row("start"), row("msg")])
    assert_receive {:link, {:cut, :no_answer}}, TestHost.scaled(10_000)
    assert_receive {:carrier, {:cut, 1, :no_answer, 500}}
    assert %{waiting: %{rows: 2}} = status(pair, :link)
    assert_receive {:heard_timer, unheard, 15_000}
    send(heard, unheard)
    assert {:ok, %{state: :unheard}} = Heard.read(heard)

    :ok = :sys.resume(pair.node)
    again(carrier)
    assert_receive {:link, {:state, :up}}
    assert_receive {:node, {:took, 1}}
    assert_receive {:node, {:took, 2}}
    assert {:ok, [%{n: 1}, %{n: 2}]} = Link.Node.orders(pair.node, 0)
    refute_received {:node, {:took, _}}
    assert {:ok, %{state: :heard}} = Heard.read(heard)
  end

  # Each crash comes while the process holds the marked text, in its state and in its last message.
  @mark "a person's words"

  test "a dial that crashes logs nothing of a line", c do
    mode(c, :hang, ~s(#{@mark}\n{"hello":{"v":99,"commit":"c9"}}\n{"n":1,"row":"#{@mark}))
    carrier = carry_with(c)
    assert_receive {:carrier, {:hello, 1}}
    dial = TestHost.state_of(carrier).pid
    assert %{text: @mark <> _, rest: "{\"n\":1" <> _} = TestHost.state_of(dial)
    refute crash(dial, fn -> send(dial, {:no_such, @mark}) end) =~ @mark
    assert_receive {:carrier, {:cut, 1, reason, _}}
    refute inspect(reason) =~ @mark
  end

  test "a connection of the node that crashes logs nothing of a line", c do
    listen(c)
    {:ok, socket} = :gen_tcp.connect({:local, c.socket}, 0, [:binary, active: false])
    :ok = :gen_tcp.send(socket, ~s({"got":0}\n{"n":1,"row":"#{@mark}))
    assert_receive {:reached, {:link_in, connection, _}}
    assert %{rest: "{\"n\":1" <> _} = TestHost.state_of(connection)
    refute crash(connection, fn -> send(connection, {:no_such, @mark}) end) =~ @mark
    assert_receive {:node, {:cut, {:carrier, reason}}}
    refute inspect(reason) =~ @mark
  end

  test "a host that was removed is let go, and no ssh goes to it again", c do
    mode(c, :join)
    listen(c)
    # The test stands in for the reaper, which is told of each ssh as it starts.
    carrier = carry_with(c, reaper: self())
    assert_receive {:carrier, {:hello, 1}}, TestHost.scaled(5_000)
    assert_received {:"$gen_cast", {:hold, _pgid, _dial}}
    {:ok, []} = Link.remove(c.pair.link, fn _db, orders -> {:ok, orders, []} end)
    assert_receive {:carrier, {:cut, 1, :removed, nil}}, TestHost.scaled(5_000)
    assert {:ok, %{dial: :removed, dials: 1, last: :removed}} = Carrier.status(carrier)
    refute_received {:timer, {:dial, _}, _}

    # After a restart the link is asked, and no ssh starts.
    stop_supervised!(Carrier)
    carrier = carry_with(c, reaper: self())
    assert_receive {:carrier, {:cut, 1, :removed, nil}}, TestHost.scaled(5_000)
    assert {:ok, %{dial: :removed, cuts: 0}} = Carrier.status(carrier)
    refute_received {:timer, {:dial, _}, _}
    refute_received {:"$gen_cast", {:hold, _pgid, _dial}}

    {:ok, _} =
      Link.take_back(c.pair.link, %{kind: "end", body: %{}}, fn _, n -> {:ok, [], n, []} end)

    Carrier.again(carrier)
    assert_receive {:carrier, {:hello, 2}}, TestHost.scaled(5_000)
  end

  test "a host that is back before the carrier heard of its removal is dialed again", c do
    mode(c, :join)
    listen(c)
    carrier = carry_with(c)
    assert_receive {:carrier, {:hello, 1}}, TestHost.scaled(5_000)
    :sys.suspend(carrier)
    Carrier.again(carrier)
    {:ok, []} = Link.remove(c.pair.link, fn _db, orders -> {:ok, orders, []} end)

    {:ok, _} =
      Link.take_back(c.pair.link, %{kind: "end", body: %{}}, fn _, n -> {:ok, [], n, []} end)

    :sys.resume(carrier)
    again(carrier)
    assert_receive {:carrier, {:hello, 2}}, TestHost.scaled(5_000)
  end

  test "the real ssh and nc carry a fact, and each says why it could not", c do
    sshd = TestSshd.start(Path.join(c.dir, "sshd"))
    carrier = carry_with(c, host: sshd.host)
    assert_receive {:carrier, {:cut, 1, {:no_node, _}, _}}, TestHost.scaled(10_000)
    listen(c)
    again(carrier)
    assert_receive {:carrier, {:hello, 2}}, TestHost.scaled(10_000)
    {:ok, [1]} = Link.Node.write(c.pair.node, [row("call")])
    assert_receive {:link, {:cue, {:called, 1}}}
    stop_supervised!(Carrier)
    assert_receive {:node, {:cut, {:carrier, {:shutdown, :closed}}}}

    File.write!(Path.join(c.dir, "sshd/ak"), "")
    carrier = carry_with(c, host: sshd.host)
    assert_receive {:carrier, {:cut, 1, {:key_refused, _}, _}}, TestHost.scaled(10_000)
    TestSshd.stop(sshd)
    port = sshd.os_port
    assert_receive {^port, {:exit_status, _}}, TestHost.scaled(10_000)
    again(carrier)
    assert_receive {:carrier, {:cut, 2, {:unreachable, _}, _}}, TestHost.scaled(10_000)
  end
end
