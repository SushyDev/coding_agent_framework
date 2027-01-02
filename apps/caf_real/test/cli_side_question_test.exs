defmodule CodingAgentFramework.Cli.SideQuestionTest do
  # What Claude Code's side question (`/btw <question>`) sends and changes (F-1087), in an
  # interactive main session: an ordinary turn, the question typed into the idle pane, another
  # ordinary turn; once alone and once with a background command running. A proxy before the
  # scripted model keeps each request's headers beside its body. The findings are printed and
  # kept in the test's records folder; what is asserted is what a mechanism that renews a cache
  # with a side question would rely on. A scripted model holds no cache, so none of this shows
  # that a real one is renewed.
  use CodingAgentFramework.CliCase, async: true

  alias CodingAgentFramework.{Inlet, Screen, ScriptedApi, TestHost, Timeline, Tmux}

  @hold 120_000
  @question "go side"
  @answer "Side answer."
  # What the request's prompt cache would be keyed on, beside its messages.
  @start ~w(model system tools thinking output_config)

  # Keeps every Messages request and passes it on to the scripted model, which keeps no headers.
  defmodule Proxy do
    @behaviour Plug
    import Plug.Conn

    @impl true
    def init(kept), do: kept

    @impl true
    def call(conn, kept) do
      {:ok, body, conn} = read(conn, "")

      if conn.request_path == "/v1/messages" do
        request = %{headers: conn.req_headers, body: body}
        Agent.update(kept, &Map.update!(&1, :requests, fn all -> all ++ [request] end))
      end

      {status, headers, answer} = forward(Agent.get(kept, & &1.port), conn, body)

      headers
      |> Enum.reject(&(elem(&1, 0) in ["content-length", "connection"]))
      |> Enum.reduce(conn, fn {name, value}, conn -> put_resp_header(conn, name, value) end)
      |> send_resp(status, answer)
    end

    defp read(conn, have) do
      case read_body(conn, length: 100_000_000) do
        {:ok, part, conn} -> {:ok, have <> part, conn}
        {:more, part, conn} -> read(conn, have <> part)
      end
    end

    # One request on a connection of its own; the scripted model names every answer's length.
    defp forward(port, conn, body) do
      opts = [:binary, active: false, packet: :http_bin]
      {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, opts)
      query = if conn.query_string == "", do: "", else: "?" <> conn.query_string

      kept =
        Enum.reject(conn.req_headers, &(elem(&1, 0) in ["host", "content-length", "connection"]))

      head =
        ["#{conn.method} #{conn.request_path}#{query} HTTP/1.1", "host: 127.0.0.1"] ++
          Enum.map(kept, fn {k, v} -> "#{k}: #{v}" end) ++
          ["content-length: #{byte_size(body)}", "", ""]

      :ok = :gen_tcp.send(socket, [Enum.join(head, "\r\n"), body])
      {:ok, {:http_response, _, status, _}} = :gen_tcp.recv(socket, 0, TestHost.scaled(150_000))
      headers = headers(socket, [])
      :ok = :inet.setopts(socket, packet: :raw)

      answer =
        case List.keyfind(headers, "content-length", 0) do
          {_, "0"} -> ""
          {_, n} -> elem(:gen_tcp.recv(socket, String.to_integer(n), TestHost.scaled(30_000)), 1)
        end

      :gen_tcp.close(socket)
      {status, headers, answer}
    end

    defp headers(socket, have) do
      case :gen_tcp.recv(socket, 0, TestHost.scaled(30_000)) do
        {:ok, {:http_header, _, name, _, value}} ->
          headers(socket, [{String.downcase(to_string(name)), value} | have])

        {:ok, :http_eoh} ->
          Enum.reverse(have)
      end
    end
  end

  test "a side question from an idle session" do
    measure!("idle", false)
  end

  test "a side question while a background command runs" do
    measure!("background", true)
  end

  defp measure!(name, background?) do
    ctx = start!(name)

    if background? do
      turn!(ctx, "go bg", "Waiting.")
    end

    turn!(ctx, "go work", "Noted.")
    written!(ctx, "go work")

    before = local(ctx)
    hooks_before = length(Timeline.entries(ctx.timeline))
    sent_before = length(sent(ctx))

    type!(ctx, ctx.main, "/btw " <> @question)

    await!(
      ctx,
      "the side question's request",
      fn ->
        if Enum.any?(sent(ctx), &(&1.body =~ @question)), do: {:ok, true}, else: {:not_yet, nil}
      end,
      120_000
    )

    during = local(ctx)
    released = ScriptedApi.release(ctx.api)
    await_screen!(ctx, ctx.main, @answer, 60_000)
    answered = local(ctx)

    # A letter, then Escape: keys are handled in order, so once the panel is gone the letter has
    # gone wherever it goes.
    press(ctx, ["-l", "z"])
    press(ctx, ["Escape"])
    await!(ctx, "the panel closed", fn -> closed(ctx) end, 60_000)
    await!(ctx, "the session file reads idle", fn -> idle(ctx) end, 60_000)
    closed = local(ctx)
    side_hooks = ctx.timeline |> Timeline.entries() |> Enum.drop(hooks_before)
    side_sent = ctx |> sent() |> Enum.drop(sent_before)

    turn!(ctx, "go next", "Next.")
    after_next = local(ctx)

    main = find!(sent(ctx), "go work")
    side = find!(side_sent, @question)
    next = find!(sent(ctx), "go next")

    report = """
    release: #{row(ctx, ctx.main).release}
    held answers released: #{released}
    requests sent by the side question: #{length(side_sent)}

    == main turn against the side question
    #{compare(main, side)}

    == main turn against the next turn
    #{compare(main, next)}
    next turn holds the question: #{next.body =~ @question}
    next turn holds the answer: #{next.body =~ @answer}

    == the side question's new messages
    #{new_blocks(main, side)}

    == message roles of the main turn, the side question and the next turn; `*` is marked
    #{inspect(roles(main))}
    #{inspect(roles(side))}
    #{inspect(roles(next))}

    == hooks between the question and the panel's close
    #{inspect(Enum.map(side_hooks, &{&1.what, &1.data}), limit: :infinity)}

    == files under the config directory that hold the question or the answer
    #{inspect(holding(ctx))}

    == transcript lines, before the question and after the panel closed
    #{inspect(closed.transcript -- before.transcript)}

    == local, before
    #{show(before)}
    == local, request under way
    #{show(during)}
    == local, answered
    #{show(answered)}
    == local, after `z` and Escape
    #{show(closed)}
    == local, after the next turn
    #{show(after_next)}
    """

    path = record(ctx, "side-question-#{name}", report)
    IO.puts("\nF-1087 #{name}: #{path}\n#{report}\n#{asked(ctx)}")

    assert released == 1
    assert length(side_sent) == 1
    shares_start!(main, side)
    refute next.body =~ @question
    refute next.body =~ @answer
    assert Enum.map(side_hooks, & &1.what) == ["SubagentStop"]
    assert closed.transcript == before.transcript

    # The panel holds the keys until Escape: the letter reached no box.
    assert answered.sessions == [%{"status" => "waiting", "waitingFor" => "dialog open"}]
    assert answered.read == {:unknown, {:unrecognized, release()}}
    assert closed.read == {:ok, %{state: :idle, box: :empty}}

    if background?, do: ends_untouched!(ctx)
  end

  # The panel's screens (F-1100), which `Screen`'s fixtures are captures of, each as it reads.
  for {form, width} <- [{"wide", 120}, {"narrow", 60}] do
    test "the panel still answering, then answered, in a #{form} pane" do
      ctx = panel!(unquote(form), unquote(width))
      ask!(ctx, "go side")
      reads = &{:ok, %{answer: &1, question: "go side"}}
      shown = kept!(ctx, "answering-#{unquote(form)}", &(&1 =~ "Answering…"))
      assert shown == reads.(:pending)
      let_go!(ctx)
      shown = kept!(ctx, "answered-#{unquote(form)}", &(&1 =~ @answer))
      assert shown == reads.(:drawn)
      close!(ctx)
    end
  end

  test "the panel with an answer taller than the pane" do
    ctx = panel!("long", 120)
    ask!(ctx, "go long")
    shown = kept!(ctx, "answered-long", &(&1 =~ "of a long side answer"))
    assert {:ok, %{answer: :drawn}} = shown
    close!(ctx)
  end

  test "the panel of a question whose request failed" do
    ctx = panel!("failed", 120)
    ask!(ctx, "go wrong")
    shown = kept!(ctx, "failed", &(&1 =~ "/btw go wrong" and not (&1 =~ "Answering…")))
    assert {:ok, %{answer: :failed}} = shown
    close!(ctx)
  end

  test "Escape closes the panel while it answers, and the next turn runs" do
    ctx = panel!("closed", 120)
    ask!(ctx, "go side")
    await_screen!(ctx, ctx.main, "Answering…", 60_000)
    close!(ctx)
    assert reading(ctx, ctx.main) == {:ok, %{state: :idle, box: :empty}}
    assert kept!(ctx, "closed", &(not (&1 =~ "esc to close")), "Noted.") == :none
    turn!(ctx, "go next", "Next.")
  end

  # The acts that open and close it unattended (F-1103), on the real program's box and panel.
  test "the Inlet opens the panel, holds a write beside it, and closes it" do
    ctx = panel!("inlet", 120)
    await!(ctx, "the session file reads idle", fn -> idle(ctx) end, 60_000)
    socket = {:socket, Path.join(ctx.home, "tmux.sock")}
    {:ok, server} = Tmux.CLI.new(TestHost.programs(), socket)
    inlet = start_supervised!({Inlet, tmux: server, see: TestHost.scaled(10_000)})
    own = [release: release()]
    turn = [turn: fn -> :ok end]
    open = own ++ turn ++ [quiet: 120_000, hold: 300_000]

    assert {:ok, :open} = Inlet.side_open(inlet, ctx.main, "go side", open)
    assert {:ok, :pending} = Inlet.side_look(inlet, ctx.main, "go side", own)
    stops = count(ctx, "Stop")
    write = own ++ turn ++ [buffer: "caf-f1103"]
    waits = Task.async(fn -> Inlet.type(inlet, ctx.main, "go next", write) end)
    let_go!(ctx)
    drawn = fn -> Inlet.side_look(inlet, ctx.main, "go side", own) end
    await!(ctx, "the answer", fn -> with({:ok, :drawn} <- drawn.(), do: {:ok, true}) end, 60_000)
    assert Task.yield(waits, 0) == nil

    empty = %{state: :idle, box: :empty}
    assert {:ok, {:closed, ^empty}} = Inlet.side_close(inlet, ctx.main, "go side", own)
    assert {:ok, :sent} = Task.await(waits, TestHost.scaled(60_000))
    await!(ctx, "the held turn ended", fn -> more(ctx, "Stop", stops) end, 180_000)
    await_screen!(ctx, ctx.main, "Next.", 30_000)
  end

  defp panel!(form, width) do
    ctx = start!("panel-" <> form)
    turn!(ctx, "go work", "Noted.")
    args = ["-S", Path.join(ctx.home, "tmux.sock"), "resize-window", "-t", "=#{ctx.main}:"]
    {_, 0} = System.cmd(TestHost.program!(:tmux), args ++ ["-x", "#{width}", "-y", "50"])
    ctx
  end

  defp ask!(ctx, question), do: type!(ctx, ctx.main, "/btw " <> question)

  # The panel says "Answering…" before the scripted server holds the request.
  defp let_go!(ctx) do
    freed = fn -> if ScriptedApi.release(ctx.api) > 0, do: {:ok, true}, else: {:not_yet, nil} end
    await!(ctx, "the held answer released", freed, 60_000)
  end

  defp kept!(ctx, what, shown?, text \\ "esc to close") do
    ready = fn ->
      screen = capture(ctx, ctx.main)
      if screen =~ text and shown?.(screen), do: {:ok, true}, else: {:not_yet, screen}
    end

    await!(ctx, "the panel #{what}", ready, 120_000)
    what = "side-question-" <> what
    assert {:ok, _read} = record_shown(ctx, ctx.main, {text, "no such text"}, what, 30_000)
    Screen.side_question(capture(ctx, ctx.main), release())
  end

  defp close!(ctx) do
    press(ctx, ["Escape"])
    await!(ctx, "the panel closed", fn -> closed(ctx) end, 60_000)
    await!(ctx, "the session file reads idle", fn -> idle(ctx) end, 60_000)
  end

  # The same fields and messages before the question's own, under marks of one hour.
  defp shares_start!(main, side) do
    {a, b} = {decode(main.body), decode(side.body)}
    for key <- @start, do: assert({key, raw(a, key)} == {key, raw(b, key)})
    assert List.starts_with?(blocks(b), blocks(a))

    for body <- [a, b], {_, mark} <- marks(body, "") do
      assert mark == ~s|{"type":"ephemeral","ttl":"1h"}|
    end

    betas = &String.split(header(&1, "anthropic-beta"), ",")
    assert betas.(main) -- betas.(side) == ["afk-mode-2026-01-31"]
    assert betas.(side) -- betas.(main) == ["fallback-credit-2026-06-01"]
  end

  defp roles(request) do
    for message <- request.body |> decode() |> get("messages") do
      marked = if marks(message, "") == [], do: "", else: "*"
      get(message, "role") <> marked
    end
  end

  # A turn's last transcript lines come after its `Stop`.
  defp written!(ctx, text) do
    await!(
      ctx,
      "the turn #{inspect(text)} is in the transcript",
      fn ->
        since = ctx |> transcript(ctx.main) |> String.split(text) |> List.last()

        if since =~ "turn_duration" and match?({:ok, true}, idle(ctx)),
          do: {:ok, true},
          else: {:not_yet, nil}
      end,
      60_000
    )
  end

  # A session at rest reads `shell` while a background command runs.
  defp idle(ctx) do
    case sessions(ctx) do
      [%{"status" => status}] when status in ["idle", "shell"] -> {:ok, true}
      other -> {:not_yet, other}
    end
  end

  defp sessions(ctx) do
    for path <- Path.wildcard(Path.join(config_dir(ctx, "one"), "sessions/*.json")),
        {:ok, text} <- [File.read(path)],
        {:ok, file} <- [JSON.decode(text)],
        do: Map.take(file, ~w(status waitingFor))
  end

  # The command reads a fifo: the write finds a reader only while it still runs.
  defp ends_untouched!(ctx) do
    stops = count(ctx, "Stop")
    # Raw, so a write that finds no reader holds no other test's file calls.
    write = Task.async(fn -> File.write(fifo(ctx), "over\n", [:raw]) end)
    assert Task.await(write, TestHost.scaled(30_000)) == :ok
    await!(ctx, "the command's end woke the session", fn -> more(ctx, "Stop", stops) end, 120_000)
    assert File.read!(Path.join(ctx.home, "got")) == "over\n"
  end

  defp start!(name) do
    kept = start_supervised!({Agent, fn -> %{requests: [], port: nil} end}, id: :kept)
    port = TestHost.free_port()
    opts = [plug: {Proxy, kept}, ip: {127, 0, 0, 1}, port: port, startup_log: false]
    start_supervised!(Supervisor.child_spec({Bandit, opts}, id: :proxy))

    env = [{"ANTHROPIC_BASE_URL", "http://127.0.0.1:#{port}"}]
    ctx = start_cli_tree!("side-" <> name, &script/1, env: env)
    %{port: upstream} = URI.parse(Map.new(ScriptedApi.env(ctx.api))["ANTHROPIC_BASE_URL"])
    Agent.update(kept, &%{&1 | port: upstream})
    {_, 0} = System.cmd("mkfifo", [fifo(ctx)])

    timeline = start_supervised!(Timeline)
    ctx = Map.merge(ctx, %{timeline: timeline, kept: kept})

    # Auto mode's check of a tool runs on a server the stand-in is not, so a hook allows it.
    allow = ~s|{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"allow"}}|
    pre = [%{matcher: "Bash", hooks: [%{type: "command", command: "printf '%s' '#{allow}'"}]}]
    hooks = Map.put(Timeline.hooks(Timeline.listen!(timeline), "BLOCKME"), "PreToolUse", pre)
    own = Path.join(config_dir(ctx, "one"), "settings.json")
    settings = if File.exists?(own), do: JSON.decode!(File.read!(own)), else: %{}
    File.write!(own, JSON.encode!(Map.put(settings, "hooks", hooks)))

    start_main!(ctx, "go ready", "sonnet", "Ready.")
    ctx
  end

  defp script(home) do
    bg = %{
      # caf's own hook refuses a background command without the leading `exec`.
      command: "exec </dev/null; cat '#{fifo(%{home: home})}' > '#{Path.join(home, "got")}'",
      description: "Wait for a line",
      run_in_background: true
    }

    %{
      "ready" => [{:text, "Ready."}],
      "bg" => [{:tool, "Bash", bg}, {:text, "Waiting."}],
      "work" => [{:text, "Noted."}],
      "side" => [{:hold, @hold, {:text, @answer}}],
      "long" => [{:text, Enum.map_join(1..90, "\n", &"- line #{&1} of a long side answer")}],
      "wrong" => [{:error, 400, "The side question failed."}],
      "next" => [{:text, "Next."}]
    }
  end

  defp fifo(ctx), do: Path.join(ctx.home, "command.fifo")

  # A typed turn, waited for by its `Stop`: its text may be on the screen from an earlier turn.
  defp turn!(ctx, text, shown) do
    stops = count(ctx, "Stop")
    type!(ctx, ctx.main, text)
    await!(ctx, "the turn #{inspect(text)} ended", fn -> more(ctx, "Stop", stops) end, 180_000)
    await_screen!(ctx, ctx.main, shown, 30_000)
  end

  defp more(ctx, event, had),
    do: if(count(ctx, event) > had, do: {:ok, true}, else: {:not_yet, nil})

  defp count(ctx, event), do: Enum.count(Timeline.entries(ctx.timeline), &(&1.what == event))

  defp sent(ctx), do: Agent.get(ctx.kept, & &1.requests)

  # The first request with tools whose messages after the last answer hold `text`.
  defp find!(requests, text) do
    found =
      Enum.find(requests, fn %{body: body} ->
        decoded = decode(body)
        last = decoded |> get("messages") |> List.wrap() |> Enum.reverse()
        last = Enum.take_while(last, &(get(&1, "role") != "assistant"))
        Enum.any?(last, &String.contains?(encode(&1), text))
      end)

    assert found, "no request for #{text}"
    found
  end

  defp press(ctx, keys) do
    args = ["-S", Path.join(ctx.home, "tmux.sock"), "send-keys", "-t", "=#{ctx.main}:"]
    {_, 0} = System.cmd(TestHost.program!(:tmux), args ++ keys)
  end

  defp closed(ctx) do
    if capture(ctx, ctx.main) =~ "esc to close", do: {:not_yet, nil}, else: {:ok, true}
  end

  defp local(ctx) do
    %{
      sessions: sessions(ctx),
      state: agent(ctx, ctx.main).state,
      read: reading(ctx, ctx.main),
      screen: screen(ctx, ctx.main),
      transcript:
        for(line <- String.split(transcript(ctx, ctx.main), "\n", trim: true), do: kind(line))
    }
  end

  defp kind(line) do
    e = JSON.decode!(line)
    inner = e["subtype"] || get_in(e, ["attachment", "type"]) || e["operation"]
    {e["uuid"] || :erlang.phash2(line), Enum.join([e["type"] | List.wrap(inner)], "/")}
  end

  defp show(local) do
    """
    session file: #{inspect(local.sessions)}
    caf's state: #{local.state}; screen read: #{inspect(local.read)}
    transcript lines: #{length(local.transcript)}
    #{local.screen}
    """
  end

  defp holding(ctx) do
    dir = config_dir(ctx, "one")

    for path <- Path.wildcard(Path.join(dir, "**"), match_dot: true),
        File.regular?(path),
        text = File.read!(path),
        found = Enum.filter([@question, @answer], &(:binary.match(text, &1) != :nomatch)),
        found != [],
        do: {Path.relative_to(path, dir), found}
  end

  # The headers, the fields beside `messages`, the messages and the cache marks of two requests.
  defp compare(one, two) do
    a = decode(one.body)
    b = decode(two.body)
    keys = fn {:object, fields} -> Enum.map(fields, &elem(&1, 0)) end
    fields = Enum.uniq(keys.(a) ++ keys.(b)) -- ["messages"]

    rows =
      for key <- fields do
        {was, now} = {raw(a, key), raw(b, key)}
        same = if was == now, do: "same", else: "DIFFERS\n#{differs(was || "", now || "")}"
        "  #{key} (#{byte_size(was || "")} bytes): #{same}"
      end

    headers =
      for name <- Enum.uniq(Enum.map(one.headers ++ two.headers, &elem(&1, 0))) do
        {was, now} = {header(one, name), header(two, name)}
        same = if was == now, do: "same", else: "DIFFERS #{inspect(was)} / #{inspect(now)}"
        "  #{name}: #{if name == "authorization", do: "(not printed)", else: ""}#{same}"
      end

    {was, now} = {blocks(a), blocks(b)}
    shared = Enum.zip(was, now) |> Enum.take_while(fn {x, y} -> x == y end) |> length()

    """
    headers:
    #{Enum.join(headers, "\n")}
    body as sent is its own re-encoding: #{whole(a) == one.body and whole(b) == two.body}
    fields, key order #{if keys.(a) == keys.(b), do: "same", else: "DIFFERS"}:
    #{Enum.join(rows, "\n")}
    message blocks: #{length(was)} and #{length(now)}, the first #{shared} the same
    cache marks of the first: #{inspect(marks(a, ""), limit: :infinity)}
    cache marks of the second: #{inspect(marks(b, ""), limit: :infinity)}
    """
  end

  defp header(request, name),
    do: for({^name, value} <- request.headers, do: value) |> Enum.join(",")

  defp new_blocks(one, two) do
    two
    |> Map.fetch!(:body)
    |> decode()
    |> blocks()
    |> Enum.drop(length(blocks(decode(one.body))))
    |> Enum.map_join("\n", &("  " <> String.slice(&1, 0, 1500)))
  end

  defp raw(object, key) do
    case get(object, key) do
      nil -> nil
      value -> whole(value)
    end
  end

  # Where two texts begin to differ, with some text around it.
  defp differs(was, now) do
    at = max(:binary.longest_common_prefix([was, now]) - 60, 0)
    around = &(&1 |> binary_part(at, min(300, byte_size(&1) - at)) |> inspect())
    "    was: #{around.(was)}\n    now: #{around.(now)}"
  end

  # A message's blocks, each with its role; a `cache_control` mark is no content.
  defp blocks(body) do
    for message <- get(body, "messages"),
        block <- content(get(message, "content")),
        do: get(message, "role") <> " " <> encode(block)
  end

  defp content(text) when is_binary(text), do: [{:object, [{"type", "text"}, {"text", text}]}]
  defp content(blocks), do: blocks

  defp marks({:object, fields}, at) do
    Enum.flat_map(fields, fn
      {"cache_control", mark} -> [{at, whole(mark)}]
      {key, value} -> marks(value, "#{at}/#{key}")
    end)
  end

  defp marks(list, at) when is_list(list),
    do: list |> Enum.with_index() |> Enum.flat_map(fn {v, i} -> marks(v, "#{at}/#{i}") end)

  defp marks(_value, _at), do: []

  # JSON with each object's keys in the order they were sent.
  defp decode(body) do
    object = fn fields, old -> {{:object, Enum.reverse(fields)}, old} end

    {value, :ok, ""} =
      JSON.decode(body, :ok, object_push: &[{&1, &2} | &3], object_finish: object)

    value
  end

  defp get({:object, fields}, key),
    do: with({_, value} <- List.keyfind(fields, key, 0), do: value)

  defp whole(value), do: write(value, [])
  defp encode(value), do: write(value, ["cache_control"])

  defp write({:object, fields}, without) do
    fields = Enum.reject(fields, fn {key, _} -> key in without end)

    "{" <>
      Enum.map_join(fields, ",", fn {k, v} -> JSON.encode!(k) <> ":" <> write(v, without) end) <>
      "}"
  end

  defp write(list, without) when is_list(list),
    do: "[" <> Enum.map_join(list, ",", &write(&1, without)) <> "]"

  defp write(value, _without), do: JSON.encode!(value)
end
