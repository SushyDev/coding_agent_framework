defmodule CodingAgentFramework.LentTest do
  # A copy of a login and its way to a host (F-891, unit 3). No remote machine: the host is this
  # one under another name, behind a stand-in for ssh that writes down its own command line and
  # hands the rest to a shell, as sshd does. The tokens are placeholders.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestLog
  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Accounts, Host, InputGate, Logins}
  alias CodingAgentFramework.Logins.{Hosts, Lender, Lent, Table}
  alias CodingAgentFramework.Store

  doctest Lent

  @access "placeholder-access"
  @renewal "placeholder-renewal"

  setup do
    dir = test_dir()
    ssh = Path.join(dir, "ssh")

    File.write!(ssh, """
    #!#{program!(:sh)}
    printf '%s\\n' "$*" >> "#{dir}/lines"
    while :; do case $1 in -o) shift 2 ;; --) shift; break ;; *) break ;; esac; done
    shift
    [ -e "#{dir}/closed" ] && { exec <&-; : > "#{dir}/closed.now"; exec #{program!(:sleep)} 60; }
    # A connection that broke: the input was taken here, and none of it came there.
    [ -e "#{dir}/cut" ] && { read -r _; exec #{program!(:sh)} -c "$*" < /dev/null; }
    exec #{program!(:sh)} -c "$*"
    """)

    File.chmod!(ssh, 0o755)
    at = %{host: Host.ssh("mac", ssh, "mac", program!(:kill)), paths: programs().paths}
    %{dir: dir, at: at, to: Path.join(dir, "there/accounts/work/claude")}
  end

  defp login(more \\ %{}) do
    login = %{accessToken: @access, refreshToken: @renewal, expiresAt: 9_000, scopes: ["s"]}
    JSON.encode!(%{claudeAiOauth: Map.merge(login, more), mcpOAuth: %{other: @renewal}})
  end

  defp copy(more \\ %{}) do
    {:ok, copy} = Lent.copy(login(more))
    copy
  end

  defp lend(c, n, copy), do: Lent.send(c.at, c.to, {n, copy}, timeout: scaled(20_000))
  defp there(c), do: File.read!(Lent.file(c.to))
  defp token(c), do: JSON.decode!(there(c))["claudeAiOauth"]["accessToken"]

  describe "the copy" do
    test "never has the renewal token, nor a field nobody named" do
      copy = copy(%{later: @renewal})
      refute copy.text.value =~ @renewal
      assert copy.text.value =~ @access
    end

    test "is made of a whole login alone" do
      for {text, why} <- [
            {login(%{refreshToken: ""}), :no_login},
            {login(%{accessToken: ""}), :no_login},
            {copy().text.value, :no_login},
            {"{}", :no_login},
            {binary_part(login(), 0, 40), :malformed},
            {"[]", :malformed}
          ],
          do: assert(Lent.copy(text) == {:refused, why})
    end
  end

  describe "a send" do
    test "writes the copy whole, for its owner alone, and leaves nothing beside it", c do
      assert lend(c, 1, copy()) == :ok
      assert there(c) == copy().text.value <> "\n"
      assert Bitwise.band(File.stat!(Lent.file(c.to)).mode, 0o777) == 0o600
      assert Bitwise.band(File.stat!(c.to).mode, 0o777) == 0o700
      assert Enum.sort(File.ls!(c.to)) == ~w(.caf-lent .caf-lent.lock .credentials.json)
    end

    test "never puts an older copy over a newer one", c do
      assert lend(c, 2, copy(%{accessToken: "newer"})) == :ok
      assert lend(c, 1, copy(%{accessToken: "older"})) == {:refused, {:older, 2}}
      assert token(c) == "newer"
      assert lend(c, 3, copy(%{accessToken: "newest"})) == :ok
      assert token(c) == "newest"
    end

    test "that is cut leaves the copy that was there", c do
      assert lend(c, 1, copy()) == :ok
      File.write!(Path.join(c.dir, "cut"), "")
      assert lend(c, 2, copy(%{accessToken: "never-came"})) == {:refused, :cut}
      assert token(c) == @access
    end

    # F-1023: ssh took nothing of the copy.
    test "whose copy nobody read has no answer, and its caller lives on", c do
      File.write!(Path.join(c.dir, "closed"), "")
      closed = Path.join(c.dir, "closed.now")
      wait = fn -> {:ok, _} = await(fn -> File.read(closed) end) end
      opts = [timeout: scaled(20_000), reaper: {:via, InputGate, wait}]

      log =
        capture_log(fn ->
          assert Lent.send(c.at, c.to, {1, copy()}, opts) == {:unknown, :no_answer}
        end)

      assert log =~ "left its input unread"
      refute log =~ @access
      refute File.exists?(Lent.file(c.to))
    end

    test "says what kept it from its end", c do
      File.mkdir_p!(Path.dirname(c.to))
      File.write!(c.to, "a file where the folder goes")
      assert lend(c, 1, copy()) == {:unknown, {:status, 1}}
      no_git = %{c.at | paths: Map.delete(c.at.paths, :git)}
      assert Lent.send(no_git, c.to, {1, copy()}, timeout: 1) == {:refused, {:needs, [:git]}}
    end
  end

  # The one loan of a workstation whose login file the test writes.
  defp lender(c, opts \\ []) do
    me = self()
    db = Path.join(c.dir, "caf.db")
    file = Path.join(c.dir, "login.json")

    renew = fn account ->
      send(me, {:renew, account})
      {:ok, %{status: 0, output: @access}}
    end

    sent = fn loan, {n, copy} ->
      answer = lend(c, n, copy)
      send(me, {:sent, loan.host, n, answer})
      answer
    end

    given = [db: db, loans: [%{host: "mac", account: "work"}], file: fn "work" -> {:ok, file} end]
    given = given ++ [send: sent, renew: renew, every: 10, again_after: 10, clock: fn -> 0 end]
    pid = start_supervised!({Lender, Keyword.merge(given, [renew_before: 1_000] ++ opts)})
    {:ok, db} = Table.open(db)
    %{pid: pid, file: file, db: db}
  end

  # Renamed over, as Claude Code does, so no read meets half a file.
  defp write!(file, text) do
    File.write!(file <> ".new", text)
    File.rename!(file <> ".new", file)
  end

  defp loan(db), do: Table.loan(db, %{host: "mac", account: "work"})

  # What the link's transaction does with a node's fact `n` that its login waits.
  defp waits(db, n) do
    fact = %{kind: "login", n: n, body: %{"account" => "work", "state" => "waiting"}}
    {:ok, [], _} = Store.transaction(db, fn -> Hosts.apply_fact(db, "ws", "mac", fact) end)
  end

  # The process has handled what it was sent before this.
  defp settled(l), do: :sys.get_state(l.pid, scaled(5_000))

  defp lines(log, text), do: log |> String.split(text) |> length() |> Kernel.-(1)

  # The lender's last logged reason of the one renewal is `reason`.
  defp said(l, reason) do
    said = fn ->
      if settled(l).said[{:renew, "work"}] == reason, do: {:ok, 1}, else: {:not_yet, 0}
    end

    assert await_or_timeout(said, scaled(5_000)) == {:ok, 1}
  end

  describe "the lender" do
    test "sends a copy once, and each newer one", c do
      l = lender(c)
      write!(l.file, login())
      assert_receive {:sent, "mac", 1, :ok}, scaled(5_000)
      write!(l.file, login(%{accessToken: "second"}))
      # The number says that no send came between: the first copy went once.
      assert_receive {:sent, "mac", 2, :ok}, scaled(5_000)
      settled(l)
      assert %{n: 2, ends_at: 9_000, problem: nil, hash: hash} = loan(l.db)
      assert hash == copy(%{accessToken: "second"}).hash
      assert token(c) == "second"
      refute_received {:renew, _}
    end

    @tag :capture_log
    test "sends again as a new send when one did not end well, and not at once", c do
      File.write!(Path.join(c.dir, "cut"), "")
      now = :atomics.new(1, [])
      l = lender(c, clock: fn -> :atomics.get(now, 1) end)
      write!(l.file, login())
      assert_receive {:sent, "mac", 1, {:refused, :cut}}, scaled(5_000)
      File.rm!(Path.join(c.dir, "cut"))
      told = fn -> if(loan(l.db).problem == ":cut", do: {:ok, 1}, else: {:not_yet, 0}) end
      assert await_or_timeout(told, scaled(5_000)) == {:ok, 1}
      # Two whole ticks before it is due start nothing.
      for _ <- 1..2, do: send(l.pid, :tick)
      assert %{running: running} = settled(l)
      assert running == %{}
      :atomics.put(now, 1, 10)
      assert_receive {:sent, "mac", 2, :ok}, scaled(5_000)
      settled(l)
      assert loan(l.db).problem == nil
    end

    # `LentLogin.tla`, rules 8 and 9.
    test "sends the same copy once more for each fact that the host waits for it", c do
      l = lender(c)
      write!(l.file, login())
      assert_receive {:sent, "mac", 1, :ok}, scaled(5_000)
      settled(l)
      assert loan(l.db).hash == copy().hash

      # The host was set up again: its node tells that it waits. One fact brought twice is one.
      for _ <- 1..2, do: waits(l.db, 1)
      assert_receive {:sent, "mac", 2, :ok}, scaled(5_000)
      for _ <- 1..2, do: send(l.pid, :tick)
      settled(l)
      assert %{n: 2, waits: 1, hash: hash} = loan(l.db)
      assert hash == copy().hash
      refute_received {:sent, _, _, _}
    end

    test "does not keep the answer of a send from before the host told that it waits", c do
      me = self()

      held = fn _loan, {n, _copy} ->
        send(me, {:sending, n, self()})
        receive do: (:go -> :ok)
      end

      l = lender(c, send: held)
      write!(l.file, login())
      assert_receive {:sending, 1, first}, scaled(5_000)
      waits(l.db, 1)
      send(first, :go)
      # Kept, it would hide that the copy is gone, and no second send would come.
      assert_receive {:sending, 2, second}, scaled(5_000)
      send(second, :go)
      kept = fn -> if(loan(l.db).hash, do: {:ok, 1}, else: {:not_yet, 0}) end
      assert await_or_timeout(kept, scaled(5_000)) == {:ok, 1}
      assert %{n: 2, waits: 1} = loan(l.db)
    end

    test "goes past the number of a host that saw a higher one", c do
      assert lend(c, 40, copy(%{accessToken: "of a store that is lost"})) == :ok
      l = lender(c)
      write!(l.file, login())
      assert_receive {:sent, "mac", 1, {:refused, {:older, 40}}}, scaled(5_000)
      assert_receive {:sent, "mac", 41, :ok}, scaled(5_000)
      assert token(c) == @access
    end

    test "logs a send that fails again and again once for each reason", c do
      {:ok, answers} = Agent.start_link(fn -> {:unknown, :no_answer} end)
      me = self()

      fails = fn _loan, {n, _copy} ->
        send(me, {:tried, n})
        Agent.get(answers, & &1)
      end

      log =
        capture_log(fn ->
          l = lender(c, send: fails, again_after: 0)
          write!(l.file, login())
          assert_receive {:tried, 4}, scaled(5_000)
          Agent.update(answers, fn _ -> {:refused, :busy} end)
          told = fn -> if(loan(l.db).problem == ":busy", do: {:ok, 1}, else: {:not_yet, 0}) end
          assert await_or_timeout(told, scaled(5_000)) == {:ok, 1}
          stop_supervised!(Lender)
        end)

      assert lines(log, "was not sent to mac: :no_answer") == 1
      assert lines(log, "was not sent to mac: :busy") == 1
    end

    test "logs a renewal that did not work once for each reason, and never its output", c do
      {:ok, answers} = Agent.start_link(fn -> {:ok, %{status: 0, output: @access}} end)
      me = self()

      renew = fn "work" ->
        send(me, :renewing)
        Agent.get(answers, & &1)
      end

      answers = fn answer -> Agent.update(answers, fn _ -> answer end) end

      log =
        capture_log(fn ->
          l = lender(c, renew: renew, again_after: 0)
          write!(l.file, login(%{expiresAt: 1}))
          said(l, :not_renewed)
          for _ <- 1..3, do: assert_receive(:renewing, scaled(5_000))
          answers.({:ok, %{status: 7, output: @access}})
          said(l, {:status, 7})
          answers.({:unknown, {:timeout, 60_000}})
          said(l, {:timeout, 60_000})
          stop_supervised!(Lender)
        end)

      for reason <- [":not_renewed", "{:status, 7}", "{:timeout, 60000}"],
          do: assert(lines(log, "the login of work was not renewed: #{reason}") == 1)

      clean!(log)
    end

    test "logs an account that has no login file once", c do
      log =
        capture_log(fn ->
          l = lender(c)
          for _ <- 1..3, do: send(l.pid, :tick)
          settled(l)
          stop_supervised!(Lender)
        end)

      assert lines(log, "the login file of work cannot be lent: :enoent") == 1
    end

    @tag :capture_log
    test "asks for a renewal near a token's end, and for none before", c do
      l = lender(c)
      write!(l.file, login(%{expiresAt: 1_000}))
      assert_receive {:sent, "mac", 1, :ok}, scaled(5_000)
      refute_received {:renew, _}
      write!(l.file, login(%{expiresAt: 999}))
      assert_receive {:renew, "work"}, scaled(5_000)
      # A login that something else renewed is told of again when it next fails.
      said(l, :not_renewed)
      write!(l.file, login())
      said(l, nil)
    end

    @tag :capture_log
    test "lends nothing of a login that is refused here, until it is found again", c do
      {:ok, db} = Table.open(Path.join(c.dir, "caf.db"))
      Table.put(db, "work", %{state: "lost", checked_at: 1, refused_at: 1})
      l = lender(c)
      write!(l.file, login(%{expiresAt: 1}))
      # Two whole ticks.
      for _ <- 1..2, do: send(l.pid, :tick)
      settled(l)
      assert %{running: running} = settled(l)
      assert running == %{}
      Table.put(db, "work", %{state: "logged_in", checked_at: 2, refused_at: nil})
      assert_receive {:sent, "mac", 1, :ok}, scaled(5_000)
      assert_receive {:renew, "work"}, scaled(5_000)
    end
  end

  # The operator's rule: a login crosses as a program's input alone. Everything the send and the
  # lender leave behind or show is read for the placeholder.
  test "the token is in no log, message, row, reason, inspect output or command line", c do
    log =
      capture_log(fn ->
        l = lender(c)
        write!(l.file, login())
        assert_receive {:sent, "mac", 1, :ok} = message, scaled(5_000)
        File.write!(Path.join(c.dir, "cut"), "")
        write!(l.file, login(%{accessToken: @access <> "-2"}))
        assert_receive {:sent, "mac", 2, {:refused, :cut}} = refusal, scaled(5_000)

        clean!([message, refusal, settled(l), :sys.get_status(l.pid, scaled(5_000)), copy()])
        clean!(loan(l.db))

        # A send that raises, and a process that dies with the copy in its hands.
        raises = fn _loan, {_n, copy} -> raise "with #{copy.text.value}" end
        stop_supervised!(Lender)
        l = lender(c, send: raises)
        again = fn -> if(loan(l.db).problem == ":raised", do: {:ok, 1}, else: {:not_yet, 0}) end
        assert await_or_timeout(again, scaled(5_000)) == {:ok, 1}
        Process.flag(:trap_exit, true)
        GenServer.stop(l.pid, :broken)
      end)

    # The log did hold what went wrong.
    assert log =~ "was not sent to mac"
    clean!(log)

    lines = File.read!(Path.join(c.dir, "lines"))
    assert lines =~ c.to
    clean!(lines)
    for file <- Path.wildcard(Path.join(c.dir, "caf.db*")), do: clean!(File.read!(file))
    clean!(File.read!(Path.join(c.to, ".caf-lent")))

    # Where it may be: the copy itself, and never the renewal token.
    assert there(c) =~ @access
    refute there(c) =~ @renewal
  end

  defp clean!(text) when is_binary(text) do
    refute text =~ @access
    refute text =~ @renewal
  end

  defp clean!(term), do: clean!(inspect(term, limit: :infinity, printable_limit: :infinity))

  describe "a login that is a copy" do
    # `claude auth status` reads the file alone, so it says logged in of a copy that ended.
    defp logins(c, lent, more \\ []) do
      home = Path.join(c.dir, "there")
      {:ok, accounts} = Accounts.new(home, ["work"])
      me = self()
      status = ~s({"loggedIn": true, "authMethod": "claude.ai"})
      out = ~s({"loggedIn": false, "authMethod": "none"})

      run = fn "work" ->
        {:ok, %{status: 0, output: if(File.exists?(Lent.file(c.to)), do: status, else: out)}}
      end

      given = [accounts: accounts, host: "mac", db: Path.join(c.dir, "node.db"), run: run]
      given = given ++ [notify: &send(me, {:cue, &1}), tick: 10, lent: lent]
      start_supervised!({Logins, Keyword.merge(given, more)})
    end

    defp row(c) do
      {:ok, db} = Table.open(Path.join(c.dir, "node.db"))
      assert Table.refused(db) == []
      Table.rows(db)["work"]
    end

    test "waits with no prompt until the first copy comes", c do
      pid = logins(c, ["work"])
      assert Logins.check(pid, "work") == {:refused, {:login, :waiting}}
      assert %{state: "waiting", refused_at: nil} = row(c)
      assert Logins.marked(pid, "work") == {:ok, true}
      assert_receive {:cue, %{topic: "logins:mac"}}

      assert lend(c, 1, copy()) == :ok
      assert_receive {:cue, %{topic: "logins:mac"}}, scaled(5_000)
      assert Logins.check(pid, "work") == :ok
      assert Logins.marked(pid, "work") == {:ok, false}
    end

    test "waits when its copy ended, and goes on with the next", c do
      pid = logins(c, ["work"])
      assert lend(c, 1, copy()) == :ok
      came = File.stat!(Lent.file(c.to), time: :posix).mtime
      File.touch!(Lent.file(c.to), came - 3_600)
      assert Logins.check(pid, "work") == :ok
      assert_receive {:cue, _}

      failure = %{session: "s-1", id: 1, at: System.os_time(:millisecond), reason: :expired}
      assert Logins.failed(pid, "work", failure) == {:ok, :marked}
      assert_receive {:cue, _}
      assert %{state: "waiting", problem: "expired"} = row(c)
      assert Logins.check(pid, "work") == {:refused, {:login, :waiting}}

      assert lend(c, 2, copy(%{accessToken: "next"})) == :ok
      assert_receive {:cue, _}, scaled(5_000)
      assert Logins.check(pid, "work") == :ok
    end

    test "is checked once a minute while a check of its new copy cannot tell", c do
      me = self()
      late = :atomics.new(1, [])
      clock = fn -> System.os_time(:millisecond) + :atomics.get(late, 1) end

      run = fn "work" ->
        if File.exists?(Lent.file(c.to)) do
          send(me, :looked)
          {:unknown, :no_answer}
        else
          {:ok, %{status: 0, output: ~s({"loggedIn": false, "authMethod": "none"})}}
        end
      end

      pid = logins(c, ["work"], run: run, clock: clock)
      assert Logins.check(pid, "work") == {:refused, {:login, :waiting}}
      assert lend(c, 1, copy()) == :ok
      assert_receive :looked, scaled(5_000)
      told(pid)
      ticks(pid)
      refute_received :looked

      :atomics.put(late, 1, 60_000)
      assert_receive :looked, scaled(5_000)
      told(pid)
      ticks(pid)
      refute_received :looked
      assert %{state: "waiting", problem: ":no_answer"} = row(c)
    end

    # The check that runs has its answer stored.
    defp told(pid) do
      done = fn ->
        if :sys.get_state(pid, scaled(5_000)).checks == %{}, do: {:ok, 1}, else: {:not_yet, 0}
      end

      assert await_or_timeout(done, scaled(5_000)) == {:ok, 1}
    end

    # Some whole ticks, each followed by what it started.
    defp ticks(pid) do
      for _ <- 1..3 do
        send(pid, :tick)
        told(pid)
      end
    end

    test "does not wait for a turn that failed as the next copy came", c do
      pid = logins(c, ["work"])
      assert lend(c, 1, copy()) == :ok
      failure = %{session: "s-1", id: 1, at: System.os_time(:millisecond), reason: :expired}
      assert Logins.failed(pid, "work", failure) == {:ok, :stale}
      # Long after the copy came, the same failure is the copy's end.
      late = %{failure | at: failure.at + 120_000}
      assert Logins.failed(pid, "work", late) == {:ok, :marked}
    end

    test "is not marked by a screen", c do
      pid = logins(c, ["work"])
      assert lend(c, 1, copy()) == :ok
      assert Logins.check(pid, "work") == :ok
      assert Logins.lost(pid, "work", :expired, session: "s-1") == {:refused, {:lent, "work"}}
      assert Logins.marked(pid, "work") == {:ok, false}
    end

    test "is told from a host's own login, which is lost with a prompt", c do
      pid = logins(c, [])
      assert Logins.check(pid, "work") == {:refused, {:login, :logged_out}}
      {:ok, db} = Table.open(Path.join(c.dir, "node.db"))
      assert [%{account: "work"}] = Table.refused(db)
    end
  end
end
