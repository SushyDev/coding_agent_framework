defmodule CodingAgentFramework.PreviousSecretTest do
  # F-878, `model/tla/HookSecret.tla`: a tree started after its hooks' secret was replaced takes
  # the previous one, on the hooks' path and the runs' path, until the declared end. Real trees
  # and real listeners; only the end's crossing runs on a clock of the test's own.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost
  import ExUnit.CaptureLog

  alias CodingAgentFramework.{Config, Endpoint, HeadlessStandIn, Tmux}
  alias CodingAgentFramework.Intake.Secrets

  # Both hold a word no other text holds, so a log line, a refusal or a state that shows one is
  # found by it.
  @new "fresh-hooksecret-878"
  @old "former-hooksecret-878"

  setup do
    dir = test_dir()
    home = Path.join(dir, "home")
    File.mkdir_p!(home)

    fields = [
      home: home,
      instance: instance_name("prev"),
      programs: programs().paths,
      accounts: ["work"],
      ports: %{intake: free_port(), mcp: free_port()},
      claude: HeadlessStandIn.write!(dir, :on_message),
      env: %{home: dir, path: "/nonexistent", term: "xterm-256color", lang: "C.UTF-8"},
      user: user(),
      interval: 200,
      undeclared_cues: :raise,
      pressure: calm_pressure(dir)
    ]

    {:ok, config} = Config.new(fields)
    {:ok, server} = CodingAgentFramework.server(config)
    on_exit(fn -> Tmux.kill_server(server) end)
    %{home: home, fields: fields, old: Path.join(home, "intake.secret.previous")}
  end

  test "the tree takes the previous secret on both paths until the end, then neither", c do
    secret!(Path.join(c.home, "intake.secret"), @new)
    secret!(c.old, @old)

    config = declare(c, 3_600)
    log = capture_log(fn -> start_supervised!({CodingAgentFramework, config}) end)
    refute_secret(log)

    for secret <- [@new, @old], path <- ["/hooks/work", "/runs"] do
      assert {path, status(config, path, secret)} == {path, 200}
    end

    for path <- ["/hooks/work", "/hooks/work/waiter", "/runs"] do
      assert {path, status(config, path, "other")} == {path, 401}
    end

    # The files the start wrote name the new secret alone.
    assert [_ | _] = settings(c.home)

    for file <- [Path.join(c.home, "runs.curl") | settings(c.home)] do
      text = File.read!(file)
      assert String.contains?(text, @new), "#{Path.basename(file)} has no current secret"
      refute String.contains?(text, @old), "#{Path.basename(file)} has the previous secret"
    end

    # A later start, past the end: the previous one's file is gone, and the start goes on.
    :ok = stop_supervised({CodingAgentFramework, config.instance})
    File.rm!(c.old)
    config = declare(c, -1)
    start_supervised!({CodingAgentFramework, config})

    for {secret, want} <- [{@new, 200}, {@old, 401}], path <- ["/hooks/work", "/runs"] do
      assert {path, status(config, path, secret)} == {path, want}
    end
  end

  test "no process of the tree shows a secret in its state", c do
    secret!(Path.join(c.home, "intake.secret"), @new)
    secret!(c.old, @old)
    sup = start_supervised!({CodingAgentFramework, declare(c, 3_600)})
    %{intake_http: listener} = CodingAgentFramework.parts(sup)

    pids = processes(sup)
    assert sup in pids and listener in pids

    for pid <- pids do
      status = :sys.get_status(pid, scaled(5_000))
      shown = inspect(status, limit: :infinity, printable_limit: :infinity, structs: false)
      refute shown =~ "hooksecret-878", "#{inspect(pid)} shows a secret"
      printed = to_string(:io_lib.format("~tp", [status]))
      refute printed =~ "hooksecret-878", "#{inspect(pid)} prints a secret"
    end
  end

  test "before the end a previous file that cannot be taken refuses the start by its path", c do
    current = Path.join(c.home, "intake.secret")

    for {text, mode, why} <- [
          {nil, nil, {:secret, c.old, :enoent}},
          {@old <> " two", 0o600, {:bad_secret, c.old}},
          {@old, 0o640, {:secret_readable, c.old}},
          {@old, 0o000, {:secret, c.old, :eacces}}
        ] do
      File.rm(c.old)
      if text, do: secret!(c.old, text, mode)

      log =
        capture_log(fn ->
          assert CodingAgentFramework.start_link(declare(c, 3_600)) == {:refused, why}
        end)

      refute_secret(log)
      refute_secret(inspect(why))
      # Nothing was made for a start that did not happen.
      refute File.exists?(current)
      assert settings(c.home) == []
    end

    # The home is free, and a mended file starts.
    File.rm!(c.old)
    secret!(c.old, @old)
    config = declare(c, 3_600)
    start_supervised!({CodingAgentFramework, config})
    assert status(config, "/hooks/work", @old) == 200
  end

  test "one endpoint crosses the end on both paths with no restart" do
    until = ~U[2027-01-02 00:00:00Z]
    {:ok, clock} = Agent.start_link(fn -> DateTime.add(until, -1, :second) end)
    secrets = Secrets.new(@new, @old, until)

    opts =
      Endpoint.init(
        intake: self(),
        secret: Secrets.checker(secrets, fn -> Agent.get(clock, & &1) end),
        runs: [scheduler: fn -> nil end, units: fn _, _, _ -> {:ok, %{}} end]
      )

    refute_secret(inspect(opts, limit: :infinity, structs: false))

    # No `Intake` answers here, so a hook whose secret was taken is 503.
    asks = [{"/hooks/a", "{}"}, {"/runs", "follow=x/y"}]

    statuses = fn ->
      for secret <- [@new, @old], {path, body} <- asks do
        conn = Plug.Test.conn(:post, path, body)
        headers = [{"x-caf-secret", secret}]
        Endpoint.call(%{conn | remote_ip: {127, 0, 0, 1}, req_headers: headers}, opts).status
      end
    end

    assert statuses.() == [503, 200, 503, 200]
    Agent.update(clock, fn _ -> until end)
    assert statuses.() == [503, 200, 401, 401]
  end

  defp declare(c, seconds) do
    until = DateTime.add(DateTime.utc_now(), seconds, :second)
    {:ok, config} = Config.new(c.fields ++ [previous_secret: %{file: c.old, until: until}])
    config
  end

  defp secret!(path, text, mode \\ 0o600) do
    File.write!(path, text)
    File.chmod!(path, mode)
  end

  defp settings(home), do: Path.wildcard(Path.join(home, "accounts/**/framework/*.settings.json"))

  defp refute_secret(text), do: refute(text =~ "hooksecret-878", "a secret is shown")

  # Every supervised process under `sup` that answers a system message. Two kinds answer none: an
  # acceptor of the listeners, a bare task that blocks in `accept`, and the home's keeper, a bare
  # process that holds the lock's connection.
  defp processes(sup) do
    children =
      for {id, pid, type, _modules} <- Supervisor.which_children(sup), is_pid(pid) do
        cond do
          type == :supervisor -> processes(pid)
          id in [:acceptor, :home_keeper] -> []
          true -> [pid]
        end
      end

    [sup | List.flatten(children)]
  end

  # A post's status. The body is no hook's input, and names no run: each path answers 200 to it
  # once its secret was taken.
  defp status(config, path, secret) do
    port = config.ports.intake
    {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])
    body = "follow=x/y"

    head =
      "POST #{path} HTTP/1.1\r\nhost: x\r\nconnection: close\r\nx-caf-secret: #{secret}\r\n" <>
        "content-length: #{byte_size(body)}\r\n\r\n"

    :ok = :gen_tcp.send(socket, head <> body)
    {:ok, "HTTP/1.1 " <> answer} = :gen_tcp.recv(socket, 0, scaled(10_000))
    :gen_tcp.close(socket)
    answer |> String.slice(0, 3) |> String.to_integer()
  end
end
