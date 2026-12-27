defmodule CodingAgentFramework.IntakeSecretsTest do
  # F-878, `model/tla/HookSecret.tla`: the endpoint takes the secret `secret_file` replaced
  # beside the current one until its declared end. The clock is the test's own.
  use ExUnit.Case, async: true

  import CodingAgentFramework.IntakeSetup, only: [body: 1]
  import CodingAgentFramework.TestHost, only: [scaled: 1]

  alias CodingAgentFramework.Intake
  alias CodingAgentFramework.Intake.Secrets

  doctest Secrets

  setup {CodingAgentFramework.IntakeSetup, :intake}

  @until ~U[2027-01-02 00:00:00Z]
  @before ~U[2027-01-01 00:00:00Z]

  describe "a start's read" do
    test "with none declared reads the one file, and never the clock", c do
      path = Path.join(c.dir, "intake.secret")
      assert {:ok, secrets} = Intake.secrets(path, nil, &no_clock/0)
      assert {:ok, current} = Intake.secret(path)
      assert Secrets.current(secrets) == current
      assert Secrets.check(secrets, current, &no_clock/0) == {:ok, :current}
      assert Secrets.check(secrets, "other", &no_clock/0) == :refused
    end

    # Each refusal names the path and nothing of the text, and makes no current secret.
    test "before the end refuses a previous file it cannot take, by its path", c do
      path = Path.join(c.dir, "intake.secret")
      gone = Path.join(c.dir, "gone.secret")
      bad = file!(c, "bad.secret", "a secret of words", 0o600)
      empty = file!(c, "empty.secret", "", 0o600)
      readable = file!(c, "readable.secret", "readable-1", 0o644)
      closed = file!(c, "closed.secret", "closed-1", 0o000)
      folder = Path.join(c.dir, "folder.secret")
      File.mkdir!(folder)

      for {file, why} <- [
            {gone, {:secret, gone, :enoent}},
            {bad, {:bad_secret, bad}},
            {empty, {:bad_secret, empty}},
            {readable, {:secret_readable, readable}},
            {closed, {:secret, closed, :eacces}},
            {folder, {:secret, folder, :eisdir}}
          ] do
        previous = %{file: file, until: @until}
        assert Intake.secrets(path, previous, fn -> @before end) == {:refused, why}
        refute File.exists?(path)
      end
    end

    test "from the end on takes the current one alone, whatever the previous file is", c do
      path = Path.join(c.dir, "intake.secret")
      closed = file!(c, "closed.secret", "closed-1", 0o000)

      for file <- [Path.join(c.dir, "gone.secret"), closed] do
        previous = %{file: file, until: @until}
        assert {:ok, secrets} = Intake.secrets(path, previous, fn -> @until end)
        assert Secrets.check(secrets, "closed-1", fn -> @before end) == :refused
        assert {:ok, :current} = Secrets.check(secrets, Secrets.current(secrets), &no_clock/0)
      end
    end

    # The replacement stopped before its swap: both files hold one secret, which is current.
    test "takes two files that hold one secret", c do
      path = Path.join(c.dir, "intake.secret")
      {:ok, secret} = Intake.secret(path)
      linked = Path.join(c.dir, "linked.secret")
      File.ln!(path, linked)
      previous = %{file: linked, until: @until}
      assert {:ok, secrets} = Intake.secrets(path, previous, fn -> @before end)
      assert Secrets.check(secrets, secret, fn -> @until end) == {:ok, :current}
    end
  end

  describe "the plug" do
    setup c do
      {:ok, intake: c.start.([])}
    end

    # The option as it was, the secret itself, and as the tree gives it with none declared.
    test "with no previous secret answers as with the one secret, in the same order", c do
      one = Intake.Plug.init(intake: c.intake, secret: "new-1")
      check = Secrets.checker(Secrets.new("new-1"), &no_clock/0)
      tree = Intake.Plug.init(intake: c.intake, secret: check)

      asks = [
        {[secret: "new-1"], 200},
        {[secret: "old-1"], 401},
        {[secret: "new-"], 401},
        {[], 401},
        {[secret: "new-1", twice: true], 401},
        {[secret: "old-1", path: "/other"], 404},
        {[secret: "old-1", path: "/hooks/Work"], 404},
        {[secret: "old-1", method: :get], 405},
        {[secret: "old-1", ip: {10, 0, 0, 1}], 403},
        {[secret: "old-1", path: "/hooks/work/waiter"], 401},
        {[secret: "new-1", path: "/hooks/work/waiter", body: "{}"], 400}
      ]

      for {ask, status} <- asks, opts <- [one, tree] do
        assert {ask, call(opts, ask).status} == {ask, status}
      end
    end

    # The path, the method and the address are judged before the secret, and the secret before
    # the body.
    test "asks the check once, after the address and before the body", c do
      me = self()

      check = fn given ->
        send(me, {:checked, given})
        :refused
      end

      opts = Intake.Plug.init(intake: c.intake, secret: check)

      for ask <- [[path: "/other"], [method: :get], [ip: {10, 0, 0, 1}]] do
        call(opts, [secret: "old-1"] ++ ask)
        refute_received {:checked, _}
      end

      for path <- ["/hooks/work", "/hooks/work/waiter"] do
        conn = call(opts, secret: "old-1", path: path, body: "unread")
        assert conn.status == 401
        assert_received {:checked, "old-1"}
        refute_received {:checked, _}
        assert {:ok, "unread", _} = Plug.Conn.read_body(conn)
      end
    end

    test "takes the previous secret until its end, and refuses it from there on", c do
      {:ok, clock} = Agent.start_link(fn -> @before end)
      secrets = Secrets.new("new-1", "old-1", @until)
      check = Secrets.checker(secrets, fn -> Agent.get(clock, & &1) end)
      opts = Intake.Plug.init(intake: c.intake, secret: check)
      # A waiter's body that names no session is 400 once its secret is taken.
      waiter = [path: "/hooks/work/waiter", body: "{}"]

      status = fn ->
        for secret <- ["new-1", "old-1", "other"], ask <- [[], waiter] do
          call(opts, [secret: secret] ++ ask).status
        end
      end

      assert status.() == [200, 400, 200, 400, 401, 401]
      Agent.update(clock, fn _ -> DateTime.add(@until, -1, :microsecond) end)
      assert status.() == [200, 400, 200, 400, 401, 401]
      # The same plug, never started again.
      Agent.update(clock, fn _ -> @until end)
      assert status.() == [200, 400, 401, 401, 401, 401]
    end
  end

  describe "no secret is shown" do
    test "by the struct, the check, the plug's options or a process that holds them" do
      secrets = Secrets.new("new-secret-1", "old-secret-1", @until)
      check = Secrets.checker(secrets)

      held = [
        secrets,
        Secrets.new("new-secret-1"),
        check,
        Intake.Plug.init(intake: self(), secret: check),
        Intake.Plug.init(intake: self(), secret: "new-secret-1")
      ]

      {:ok, pid} = Agent.start_link(fn -> held end)

      for shown <- [held, :sys.get_status(pid, scaled(5_000))], text <- texts(shown) do
        refute_secret(text)
      end

      assert inspect(secrets) =~ "until"
    end

    # A call that raises puts its arguments in the stacktrace, which a crash report prints.
    test "by the error of a check that got no string, or of a clock that failed" do
      secrets = Secrets.new("new-secret-1", "old-secret-1", @until)

      for {given, clock} <- [{nil, &no_clock/0}, {"other", &no_clock/0}, {"other", fn -> nil end}] do
        assert {:raised, text} = raised(fn -> Secrets.check(secrets, given, clock) end)
        refute_secret(text)
      end
    end
  end

  defp raised(fun) do
    {:answered, fun.()}
  rescue
    e -> {:raised, Exception.format(:error, e, __STACKTRACE__) <> inspect(__STACKTRACE__)}
  end

  defp texts(term) do
    [
      inspect(term, limit: :infinity, printable_limit: :infinity, structs: false),
      inspect(term, limit: :infinity, printable_limit: :infinity),
      to_string(:io_lib.format("~tp", [term]))
    ]
  end

  defp refute_secret(text), do: refute(text =~ "secret-1", "a secret is shown")

  defp no_clock, do: raise("the clock was read")

  defp call(opts, ask) do
    path = ask[:path] || "/hooks/work"
    conn = Plug.Test.conn(ask[:method] || :post, path, ask[:body] || body("Stop"))
    header = if ask[:secret], do: [{"x-caf-secret", ask[:secret]}], else: []
    header = if ask[:twice], do: header ++ header, else: header
    conn = %{conn | remote_ip: ask[:ip] || {127, 0, 0, 1}, req_headers: header}
    Intake.Plug.call(conn, opts)
  end

  defp file!(c, name, text, mode) do
    path = Path.join(c.dir, name)
    File.write!(path, text)
    File.chmod!(path, mode)
    path
  end
end
