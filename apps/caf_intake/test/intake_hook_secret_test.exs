defmodule CodingAgentFramework.IntakeHookSecretTest do
  # F-863: a command hook's text names the secret's file, never the secret, since Claude Code
  # keeps that text in the session's transcript; the shell reads the file when the hook runs.
  # Each test runs both commands with a real sh and curl against a listener of its own. No
  # assert prints the secret: each compares, and fails with a message that does not hold it.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Intake

  setup do
    dir = test_dir()
    file = Path.join(dir, "intake.secret")
    {:ok, secret} = Intake.secret(file)
    opts = [:binary, active: false, ip: {127, 0, 0, 1}]
    {:ok, listen} = :gen_tcp.listen(0, opts)
    {:ok, port} = :inet.port(listen)
    input = Path.join(dir, "input.json")
    File.write!(input, ~s({"hook_event_name":"Stop","session_id":"s1"}))
    paths = %{sh: program!(:sh), curl: program!(:curl)}

    {:ok,
     dir: dir,
     secret_file: file,
     secret: secret,
     listen: listen,
     port: port,
     input: input,
     paths: paths}
  end

  test "neither command holds the secret, and each names its file", c do
    for {name, command} <- commands(c, c.secret_file) do
      held = String.contains?(command, c.secret)
      refute held, "the #{name} hook's command holds the secret"
      assert command =~ "'#{c.secret_file}'"
    end
  end

  test "each command sends the file's secret as it is when the hook runs", c do
    commands = commands(c, c.secret_file)
    # Changed after the commands were built: they read the file, not a copy of it.
    later = "later.secret-1"
    File.write!(c.secret_file, later)

    for {name, command} <- commands do
      task = run(c, command)
      {:ok, socket} = :gen_tcp.accept(c.listen, scaled(10_000))
      sent = String.contains?(head(socket, ""), "\r\nx-caf-secret: #{later}\r\n")
      assert sent, "the #{name} hook did not send the file's secret"
      :ok = :gen_tcp.send(socket, "HTTP/1.1 200 OK\r\ncontent-length: 0\r\n\r\n")
      :gen_tcp.close(socket)
      assert {0, "", ""} = Task.await(task, scaled(15_000))
    end
  end

  # Neither a delivery (the waiter's exit 2) nor a refusal: no post at all, and the exit a
  # failed post has.
  test "a missing, unreadable or unusual file exits 0 before any post", c do
    bad = [
      Path.join(c.dir, "missing.secret"),
      file!(c, "unreadable.secret", "abc", 0o000),
      file!(c, "space.secret", "two words", 0o600),
      file!(c, "config.secret", ~s(x"\nheader = "x-other: 1), 0o600),
      file!(c, "long.secret", String.duplicate("a", 257), 0o600)
    ]

    for file <- bad, {name, command} <- commands(c, file) do
      assert Task.await(run(c, command), scaled(15_000)) == {0, "", ""},
             "#{name} with #{Path.basename(file)}"

      # The command has exited, so a connection it made would be waiting to be accepted.
      assert :gen_tcp.accept(c.listen, 0) == {:error, :timeout}
    end
  end

  defp commands(c, file) do
    {:ok, waiter} = Intake.waiter_hook(c.port, "work", file, c.paths)
    {:ok, start} = Intake.start_hook(c.port, "work", file, c.paths)
    [%{"hooks" => [%{"command" => w}]}] = waiter["Stop"]
    [%{"hooks" => [%{"command" => s}]}] = start["SessionStart"]
    [waiter: w, start: s]
  end

  defp file!(c, name, text, mode) do
    path = Path.join(c.dir, name)
    File.write!(path, text)
    File.chmod!(path, mode)
    path
  end

  # Runs a hook's command as Claude Code does, the input on stdin: its exit status, stdout and
  # stderr.
  defp run(c, command) do
    err = Path.join(c.dir, "stderr-#{System.unique_integer([:positive])}")
    script = ~s(eval "$1" < "$2" 2> "$3")

    Task.async(fn ->
      args = ["-c", script, "sh", command, c.input, err]
      port = Port.open({:spawn_executable, program!(:sh)}, [:binary, :exit_status, args: args])
      collect(port, "", err)
    end)
  end

  defp collect(port, out, err) do
    receive do
      {^port, {:data, data}} -> collect(port, out <> data, err)
      {^port, {:exit_status, status}} -> {status, out, File.read!(err)}
    after
      scaled(10_000) -> {:timeout, out, File.read(err)}
    end
  end

  # The request up to its blank line.
  defp head(socket, got) do
    if String.contains?(got, "\r\n\r\n") do
      got
    else
      {:ok, data} = :gen_tcp.recv(socket, 0, scaled(10_000))
      head(socket, got <> data)
    end
  end
end
