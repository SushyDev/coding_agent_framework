defmodule CodingAgentFramework.IntakeClosedHookTest do
  @moduledoc """
  The program that asks another host's node about a tool call (F-891, `Intake.closed_hook/4`), run
  with a real sh and curl against a listener of the test's own that is down, hangs, breaks and
  answers. Only a word lets the call run. No assert prints the secret.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Intake

  @text "caf gave no answer in time. Repeat the call.\n"
  @refused {2, "", @text}

  setup do
    dir = test_dir()
    file = Path.join(dir, "intake.secret")
    {:ok, secret} = Intake.secret(file)
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listen)
    paths = Map.new([:sh, :curl, :cat, :ps, :sleep], &{&1, program!(&1)})
    c = %{dir: dir, secret_file: file, secret: secret, listen: listen, port: port, paths: paths}
    {:ok, Map.put(c, :input, input(c, ~s({"hook_event_name":"PreToolUse","tool_use_id":"t1"})))}
  end

  defp input(c, text) do
    path = Path.join(c.dir, "input-#{System.unique_integer([:positive])}.json")
    File.write!(path, text)
    path
  end

  defp command(c, opts \\ []) do
    paths = Map.merge(c.paths, Map.new(opts[:paths] || []))
    file = opts[:file] || c.secret_file
    {:ok, hooks} = Intake.closed_hook(c.port, "work", file, paths)
    [%{"hooks" => [%{"command" => command}]}] = hooks["PreToolUse"]
    command
  end

  # Runs the command as Claude Code does, the input on stdin: its status, stdout and stderr, and
  # the ms it took.
  defp run(c, command, env \\ []) do
    err = Path.join(c.dir, "stderr-#{System.unique_integer([:positive])}")
    args = ["-c", ~s(eval "$1" < "$2" 2> "$3"), "sh", command, c.input, err]

    Task.async(fn ->
      from = System.monotonic_time(:millisecond)
      opts = [:binary, :exit_status, args: args, env: env]
      port = Port.open({:spawn_executable, c.paths.sh}, opts)
      {status, out} = collect(port, "")
      {{status, out, File.read!(err)}, System.monotonic_time(:millisecond) - from}
    end)
  end

  defp collect(port, out) do
    receive do
      {^port, {:data, data}} -> collect(port, out <> data)
      {^port, {:exit_status, status}} -> {status, out}
    after
      scaled(20_000) -> {:timeout, out}
    end
  end

  defp ended(task), do: Task.await(task, scaled(30_000))

  # The next post: its socket, its head and its body.
  defp posted(c) do
    {:ok, socket} = :gen_tcp.accept(c.listen, scaled(10_000))
    got = read(socket, "", &String.contains?(&1, "\r\n\r\n"))
    [head, body] = String.split(got, "\r\n\r\n", parts: 2)
    [_, length] = Regex.run(~r/content-length: (\d+)/i, head)
    {socket, head, read(socket, body, &(byte_size(&1) >= String.to_integer(length)))}
  end

  defp read(socket, got, done?) do
    if done?.(got) do
      got
    else
      {:ok, data} = :gen_tcp.recv(socket, 0, scaled(10_000))
      read(socket, got <> data, done?)
    end
  end

  defp answer(socket, status, body, length \\ nil) do
    length = length || byte_size(body)

    :ok =
      :gen_tcp.send(socket, "HTTP/1.1 #{status} X\r\ncontent-length: #{length}\r\n\r\n#{body}")

    :gen_tcp.close(socket)
  end

  test "a word is printed as it is, and the post holds the input byte for byte", c do
    call = %{
      "tool_use_id" => "t1",
      "tool_input" => %{"command" => "echo \"a\" 'b' `c` $(touch x) \\n %s\n\n${HOME} é"}
    }

    # Its last newlines too, and more than one read of a pipe.
    text = JSON.encode!(Map.put(call, "more", String.duplicate("x'\"$(y)", 20_000))) <> "\n\n"
    c = %{c | input: input(c, text)}
    task = run(c, command(c))
    {socket, head, body} = posted(c)
    sent = String.contains?(head <> "\r\n", "\r\nx-caf-secret: #{c.secret}\r\n")
    assert sent, "the hook did not send the file's secret"
    assert body == text, "the body is not the input"
    word = ~S|{"a":"100% \\n 'q' $(z)"}|
    answer(socket, 200, word)
    assert {{0, ^word, ""}, _ms} = ended(task)
  end

  test "an answer that is no word is asked again, with the same body, until one is", c do
    # Each pause is a second of the program's ten, so two runs share the cases.
    no_words = [
      [
        &answer(&1, 503, ""),
        # `Intake` answers so for a call without an id.
        &answer(&1, 200, ""),
        &answer(&1, 401, ~s({"no":1}))
      ],
      [
        &answer(&1, 200, "a banner"),
        # Cut off inside its body.
        &answer(&1, 200, "{}", 90),
        &:gen_tcp.close/1
      ]
    ]

    for answers <- no_words do
      task = run(c, command(c))

      bodies =
        for no_word <- answers do
          {socket, _head, body} = posted(c)
          no_word.(socket)
          body
        end

      {socket, _head, body} = posted(c)
      answer(socket, 200, "{}")
      assert {{0, "{}", ""}, _ms} = ended(task)
      assert Enum.uniq([body | bodies]) == [File.read!(c.input)]
    end
  end

  test "an empty 200 for as long as it asks refuses the call", c do
    task = run(c, command(c))

    server =
      spawn(fn ->
        Stream.repeatedly(fn ->
          {socket, _head, _body} = posted(c)
          answer(socket, 200, "")
        end)
        |> Stream.run()
      end)

    assert {@refused, _ms} = ended(task)
    Process.exit(server, :kill)
  end

  test "a node that is down refuses the call at the program's own bound", c do
    :ok = :gen_tcp.close(c.listen)
    assert {@refused, ms} = ended(run(c, command(c)))
    assert ms in 8_000..14_999
  end

  test "a curl that hangs is ended by the program, and no process shows the secret", c do
    task = run(c, command(c))
    {_socket, _head, _body} = posted(c)
    {list, 0} = System.cmd(program!(:ps), ["-A", "-ww", "-o", "args="])
    asks = String.contains?(list, "http://127.0.0.1:#{c.port}/hooks/work")
    assert asks, "the list has no process of the hook"
    shown = String.contains?(list, c.secret)
    refute shown, "a command line holds the secret"
    # The socket stays open and silent: only the program's bound ends the ask, before the 15 s.
    assert {@refused, ms} = ended(task)
    assert ms in 8_000..14_999
  end

  test "a file with no secret, and an age that cannot be read, refuse before any post", c do
    unusual = Path.join(c.dir, "config.secret")
    File.write!(unusual, ~s(x"\nheader = "x-other: 1))

    for opts <- [
          [file: Path.join(c.dir, "missing.secret")],
          [file: unusual],
          [paths: [ps: "/missing/ps"]]
        ] do
      assert {{2, "", err}, _ms} = ended(run(c, command(c, opts)))
      assert String.ends_with?(err, @text)
      assert :gen_tcp.accept(c.listen, 0) == {:error, :timeout}
    end
  end

  test "a curlrc and a proxy of the person are not used", c do
    File.write!(Path.join(c.dir, ".curlrc"), "header = \"x-rc: 1\"\n")
    env = [{~c"http_proxy", ~c"http://127.0.0.1:1"}, {~c"HOME", String.to_charlist(c.dir)}]
    task = run(c, command(c), env)
    {socket, head, _body} = posted(c)
    assert head =~ "POST /hooks/work HTTP/1.1"
    refute head =~ "x-rc"
    answer(socket, 200, "{}")
    assert {{0, "{}", ""}, _ms} = ended(task)
  end
end
