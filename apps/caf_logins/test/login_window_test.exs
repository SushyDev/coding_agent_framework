defmodule CodingAgentFramework.LoginWindowTest do
  # A login from the panel (F-482, `model/tla/Login.tla`) on a real tmux server this test owns,
  # in this VM's own directory. A stand-in plays `claude auth login`: it prints a URL, reads one
  # line, and writes a marker in the config directory for the code `good-code` alone. The test's
  # `run` plays `claude auth status`, logged in while the marker is there. Nothing starts the real
  # Claude Code.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost
  import CodingAgentFramework.TestLog

  alias CodingAgentFramework.{Accounts, Logins, Store, Tmux}
  alias CodingAgentFramework.Logins.{Secret, Table, Window}
  alias CodingAgentFramework.Tmux.CLI

  doctest Window
  doctest Secret

  @logged_in ~s({"loggedIn": true, "authMethod": "claude.ai", "loginExpiresAt": null})
  @logged_out ~s({"loggedIn": false, "authMethod": "none", "loginExpiresAt": null})
  @url "https://claude.test/oauth/authorize?code=true&client_id=stand-in&state=abc"

  @stand_in """
  dir=$1
  printf 'Browser did not open? Use the url below to sign in:\\n\\n%s\\n\\n' '#{@url}'
  printf 'Paste code here if prompted > '
  read -r code
  if [ "$code" = good-code ]; then
    : > "$dir/logged-in"
    printf 'Login successful.\\n'
    exit 0
  fi
  printf 'OAuth error: invalid code\\n'
  exit 1
  """

  setup do
    dir = test_dir()

    {:ok, server} =
      CLI.new(programs(), {:socket, Path.join(dir, "tmux.sock")}, timeout: scaled(5_000))

    on_exit(fn -> Tmux.kill_server(server) end)
    script = Path.join(dir, "claude-login.sh")
    File.write!(script, @stand_in)
    {:ok, accounts} = Accounts.new(Path.join(dir, "home"), ~w(work home))
    {:ok, clock} = Agent.start_link(fn -> 1_000_000 end)
    me = self()

    marker = fn name ->
      {:ok, config} = Accounts.config_dir(accounts, name)
      Path.join(config, "logged-in")
    end

    run = fn name ->
      if File.exists?(marker.(name)),
        do: {:ok, %{status: 0, output: @logged_in}},
        else: {:ok, %{status: 1, output: @logged_out}}
    end

    login = fn name ->
      {:ok, config} = Accounts.config_dir(accounts, name)
      {:ok, [program!(:sh), script, config]}
    end

    opts = [
      accounts: accounts,
      host: "h",
      db: Path.join(dir, "logins.db"),
      run: run,
      notify: &send(me, &1),
      clock: fn -> Agent.get(clock, & &1) end,
      tmux: server,
      sh: program!(:sh),
      login: login,
      login_max: 60_000,
      tick: 50
    ]

    {:ok, logins} = Logins.start_link(opts)
    {:ok, logins: logins, server: server, clock: clock, accounts: accounts, opts: opts}
  end

  # The login's screen once it shows its URL. A screen read before the stand-in printed it is
  # also `{:ok, screen}`, so it is a not-yet answer, never passed through (F-568).
  defp url_shown(logins, id) do
    await(fn ->
      case Logins.screen(logins, id) do
        {:ok, %{url: @url} = screen} -> {:ok, screen}
        other -> {:not_yet, other}
      end
    end)
  end

  # tmux ends a server with its last session, so a server gone has no session either.
  defp sessions(server) do
    case Tmux.list_panes(server) do
      {:ok, panes} -> for %{session: session} <- panes, do: session
      {:refused, :no_server} -> []
    end
  end

  test "start makes the config dir, shows the URL, and a good code ends it done", ctx do
    {:ok, config} = Accounts.config_dir(ctx.accounts, "work")
    refute File.dir?(config)
    assert {:ok, id} = Logins.login_start(ctx.logins, "work")
    assert File.dir?(config)
    assert_receive %{topic: "logins:h", login: {:login, ^id, :screen}}, scaled(5_000)
    {:ok, screen} = url_shown(ctx.logins, id)
    assert %{account: "work", state: :running, reason: nil} = screen
    assert screen.text =~ "Paste code here"

    assert Logins.send(ctx.logins, id, "good-code") == {:ok, :sent}
    assert_receive %{topic: "logins:h", login: {:login, ^id, :done}}, scaled(5_000)
    assert {:ok, %{state: :done, text: text}} = Logins.screen(ctx.logins, id)
    assert text =~ "Login successful."
    # The window is ended, and the status is kept: the account can be used.
    refute ("login-" <> id) in sessions(ctx.server)
    assert Logins.check(ctx.logins, "work") == :ok
    assert Logins.send(ctx.logins, id, "again") == {:refused, :not_running}
    assert Logins.login_start(ctx.logins, "work") == {:refused, :already_logged_in}
  end

  # F-563: `claude auth status` reads the account logged in, but a session's screen found its
  # login lost; the panel's login goes on, and its done clears the mark.
  test "a login of an account a screen found lost starts without the logged-in check", ctx do
    {:ok, config} = Accounts.config_dir(ctx.accounts, "work")
    File.mkdir_p!(config)
    File.write!(Path.join(config, "logged-in"), "")
    assert Logins.check(ctx.logins, "work") == :ok
    assert Logins.login_start(ctx.logins, "work") == {:refused, :already_logged_in}

    assert Logins.lost(ctx.logins, "work", :expired) == :ok
    assert {:ok, id} = Logins.login_start(ctx.logins, "work")
    {:ok, _} = url_shown(ctx.logins, id)
    assert Logins.send(ctx.logins, id, "good-code") == {:ok, :sent}
    assert_receive %{topic: "logins:h", login: {:login, ^id, :done}}, scaled(5_000)
    assert Logins.check(ctx.logins, "work") == :ok
  end

  test "a wrong code fails with the screen's last text", ctx do
    {:ok, id} = Logins.login_start(ctx.logins, "home")
    {:ok, _} = url_shown(ctx.logins, id)
    assert Logins.send(ctx.logins, id, "wrong-code") == {:ok, :sent}
    assert_receive %{topic: "logins:h", login: {:login, ^id, :failed}}, scaled(5_000)

    assert {:ok, %{state: :failed, reason: {:refused, {:login, :logged_out}}, text: text}} =
             Logins.screen(ctx.logins, id)

    assert text =~ "OAuth error: invalid code"
    refute ("login-" <> id) in sessions(ctx.server)
    # A failed login frees the account for the next.
    assert {:ok, next} = Logins.login_start(ctx.logins, "home")
    assert next != id
    assert Logins.screen(ctx.logins, id) == {:refused, :unknown_login}
  end

  test "one login per account; others and unknown accounts are refused", ctx do
    {:ok, id} = Logins.login_start(ctx.logins, "work")
    assert Logins.login_start(ctx.logins, "work") == {:refused, {:login_running, id}}
    assert Logins.login_start(ctx.logins, "nope") == {:refused, :unknown_account}
    assert {:ok, other} = Logins.login_start(ctx.logins, "home")
    {:ok, _} = url_shown(ctx.logins, id)
    {:ok, _} = url_shown(ctx.logins, other)
    assert Logins.screen(ctx.logins, "work-0") == {:refused, :unknown_login}
  end

  # F-572: a panel that did not start a login opens it by its account, or by the id a refused
  # start names.
  test "an account's newest login reads by account, running, done and failed", ctx do
    assert Logins.screen(ctx.logins, {:account, "work"}) == {:refused, :no_login}
    assert Logins.screen(ctx.logins, {:account, "nope"}) == {:refused, :unknown_account}

    {:ok, id} = Logins.login_start(ctx.logins, "work")
    {:ok, _} = url_shown(ctx.logins, id)
    # The id a refused start names opens the login, as the account does.
    assert {:refused, {:login_running, ^id}} = Logins.login_start(ctx.logins, "work")
    assert {:ok, %{id: ^id, state: :running, url: @url}} = Logins.screen(ctx.logins, id)

    assert {:ok, %{id: ^id, account: "work", state: :running, url: @url}} =
             Logins.screen(ctx.logins, {:account, "work"})

    assert Logins.screen(ctx.logins, {:account, "home"}) == {:refused, :no_login}

    assert Logins.send(ctx.logins, id, "wrong-code") == {:ok, :sent}
    assert_receive %{topic: "logins:h", login: {:login, ^id, :failed}}, scaled(5_000)

    assert {:ok, %{id: ^id, account: "work", state: :failed, reason: {:refused, _}}} =
             Logins.screen(ctx.logins, {:account, "work"})

    {:ok, next} = Logins.login_start(ctx.logins, "work")
    {:ok, _} = url_shown(ctx.logins, next)
    assert {:ok, %{id: ^next, state: :running}} = Logins.screen(ctx.logins, {:account, "work"})
    assert Logins.send(ctx.logins, next, "good-code") == {:ok, :sent}
    assert_receive %{topic: "logins:h", login: {:login, ^next, :done}}, scaled(5_000)

    assert {:ok, %{id: ^next, state: :done, reason: nil, text: text}} =
             Logins.screen(ctx.logins, {:account, "work"})

    assert text =~ "Login successful."
  end

  test "a start refused while another start's check runs names no login yet", ctx do
    me = self()

    run = fn _ ->
      send(me, {:checking, self()})

      receive do
        :answer -> {:ok, %{status: 1, output: @logged_out}}
      after
        scaled(5_000) -> {:unknown, :no_answer}
      end
    end

    opts = Keyword.merge(ctx.opts, run: run, db: Path.join(test_dir(), "starting.db"))
    {:ok, logins} = Logins.start_link(opts)
    start = Task.async(fn -> Logins.login_start(logins, "work") end)
    assert_receive {:checking, checker}, scaled(5_000)
    assert Logins.login_start(logins, "work") == {:refused, :login_starting}
    assert Logins.screen(logins, {:account, "work"}) == {:refused, :no_login}
    send(checker, :answer)
    assert {:ok, id} = Task.await(start, scaled(5_000))
    assert {:ok, %{id: ^id}} = Logins.screen(logins, {:account, "work"})
  end

  test "a login past its bound is failed expired, and its window killed", ctx do
    {:ok, id} = Logins.login_start(ctx.logins, "work")
    {:ok, _} = url_shown(ctx.logins, id)
    assert ("login-" <> id) in sessions(ctx.server)
    Agent.update(ctx.clock, &(&1 + 60_000))
    assert_receive %{topic: "logins:h", login: {:login, ^id, :failed}}, scaled(5_000)
    assert {:ok, %{state: :failed, reason: :expired}} = Logins.screen(ctx.logins, id)
    refute ("login-" <> id) in sessions(ctx.server)
    assert Logins.send(ctx.logins, id, "good-code") == {:refused, :not_running}
  end

  test "a send with a control character or over 2 KB is refused, and nothing is typed", ctx do
    {:ok, id} = Logins.login_start(ctx.logins, "work")
    {:ok, _} = url_shown(ctx.logins, id)

    for text <- ["good-code\n", "good\e[201~", "a\tb", <<7>>] do
      assert Logins.send(ctx.logins, id, text) == {:refused, {:bad_text, :control}}
    end

    assert Logins.send(ctx.logins, id, "") == {:refused, {:bad_text, :empty}}
    assert Logins.send(ctx.logins, id, <<255>>) == {:refused, {:bad_text, :invalid}}

    assert Logins.send(ctx.logins, id, String.duplicate("x", 2_049)) ==
             {:refused, {:too_long, 2_048}}

    # Still waiting on its code: nothing reached it.
    assert {:ok, %{state: :running}} = Logins.screen(ctx.logins, id)
    refute_received %{login: {:login, ^id, :done}}
  end

  test "without a tmux server, a shell and a login command, a start is refused" do
    {:ok, accounts} = Accounts.new(Path.join(test_dir(), "bare"), ~w(work))

    {:ok, logins} =
      Logins.start_link(
        accounts: accounts,
        host: "h",
        db: Path.join(test_dir(), "bare.db"),
        run: fn _ -> {:ok, %{status: 1, output: @logged_out}} end
      )

    assert Logins.login_start(logins, "work") == {:refused, :no_login}
  end

  # A tmux server whose answers to a start or a kill are lost the first `lost` times: the command
  # ran (a start) or did not (a kill), and the answer is unknown. Every other call is the CLI's.
  defmodule Lossy do
    @moduledoc false
    defstruct [:cli, :lost]

    def new(cli, lost), do: %__MODULE__{cli: cli, lost: elem(Agent.start_link(fn -> lost end), 1)}

    defp lost?(%{lost: agent}, kind),
      do: Agent.get_and_update(agent, &{&1[kind] > 0, Map.update!(&1, kind, fn n -> n - 1 end)})

    def new_session(s, session, argv, opts) do
      answer = Tmux.new_session(s.cli, session, argv, opts)
      if lost?(s, :start), do: {:unknown, :lost}, else: answer
    end

    def kill_pane(s, pane, session) do
      if lost?(s, :kill), do: {:unknown, :lost}, else: Tmux.kill_pane(s.cli, pane, session)
    end

    def list_panes(s), do: Tmux.list_panes(s.cli)
    def capture(s, pane, session), do: Tmux.capture(s.cli, pane, session)
    def write(s, pane, session, input), do: Tmux.write(s.cli, pane, session, input)
    def bound(s), do: Tmux.bound(s.cli)
  end

  defp lossy(ctx, lost) do
    tmux = Lossy.new(ctx.server, lost)
    opts = Keyword.merge(ctx.opts, tmux: tmux, db: Path.join(test_dir(), "lossy.db"))
    {:ok, logins} = Logins.start_link(opts)
    logins
  end

  # A list made while tmux ends its server, after the last window's kill, can answer "no current
  # target": that read tells nothing, so the wait reads again.
  defp gone(server, session) do
    await(fn ->
      case Tmux.list_panes(server) do
        {:ok, panes} ->
          if session in for(%{session: name} <- panes, do: name),
            do: {:waiting, session},
            else: {:ok, :gone}

        {:refused, :no_server} ->
          {:ok, :gone}

        {:unknown, reason} ->
          {:waiting, reason}
      end
    end)
  end

  test "a kill whose answer is unknown is tried again at each tick until tmux answers", ctx do
    logins = lossy(ctx, %{start: 0, kill: 2})
    {:ok, id} = Logins.login_start(logins, "work")
    {:ok, _} = url_shown(logins, id)
    Agent.update(ctx.clock, &(&1 + 60_000))
    assert_receive %{topic: "logins:h", login: {:login, ^id, :failed}}, scaled(5_000)
    # The first kill was lost: the window stays until a later tick's kill is answered.
    assert {:ok, :gone} = gone(ctx.server, "login-" <> id)
  end

  test "a start whose answer is unknown keeps the login, finds its window, and expires it", ctx do
    logins = lossy(ctx, %{start: 1, kill: 0})
    assert {:unknown, {:login, id, :lost}} = Logins.login_start(logins, "work")
    assert Logins.login_start(logins, "work") == {:refused, {:login_running, id}}
    # The next read finds the window by its session's tag.
    {:ok, %{state: :running}} = url_shown(logins, id)
    Agent.update(ctx.clock, &(&1 + 60_000))
    assert_receive %{topic: "logins:h", login: {:login, ^id, :failed}}, scaled(5_000)
    assert {:ok, %{reason: :expired}} = Logins.screen(logins, id)
    assert {:ok, :gone} = gone(ctx.server, "login-" <> id)
  end

  test "a restart kills each window the last run stored, by its pane id", ctx do
    {:ok, id} = Logins.login_start(ctx.logins, "work")
    {:ok, _} = url_shown(ctx.logins, id)
    {:ok, db} = Table.open(ctx.opts[:db])
    assert ["%" <> _] = Map.values(Table.windows(db))
    assert Map.keys(Table.windows(db)) == ["login-" <> id]
    :ok = GenServer.stop(ctx.logins)
    assert ("login-" <> id) in sessions(ctx.server)

    {:ok, again} = Logins.start_link(ctx.opts)
    refute ("login-" <> id) in sessions(ctx.server)
    assert Table.windows(db) == %{}
    assert {:ok, _next} = Logins.login_start(again, "work")
  end

  test "no stored row, status or crash report holds the code, the screen or the URL", ctx do
    {:ok, id} = Logins.login_start(ctx.logins, "work")
    {:ok, _} = url_shown(ctx.logins, id)
    # A code the stand-in refuses, so the window echoes it and the login fails.
    assert Logins.send(ctx.logins, id, "wrong-code") == {:ok, :sent}
    assert_receive %{topic: "logins:h", login: {:login, ^id, :failed}}, scaled(5_000)
    assert {:ok, %{text: text}} = Logins.screen(ctx.logins, id)
    assert text =~ "wrong-code"

    {:ok, db} = Table.open(ctx.opts[:db])
    tables = Store.query(db, "SELECT name FROM sqlite_master WHERE type = 'table'", [])
    stored = inspect(for [t] <- tables, do: Store.query(db, "SELECT * FROM #{t}", []))
    status = inspect(:sys.get_status(ctx.logins, scaled(5_000)))

    Process.flag(:trap_exit, true)

    log =
      capture_log([level: :error], fn ->
        catch_exit(GenServer.call(ctx.logins, :not_a_call))
        assert_receive {:EXIT, _, _}, scaled(5_000)
      end)

    assert log =~ "not_a_call"

    for kept <- [stored, status, log], secret <- ["wrong-code", @url, "Paste code"] do
      refute kept =~ secret
    end
  end

  test "a status check runs off the process: a read answers while one runs", ctx do
    me = self()

    run = fn _ ->
      send(me, {:checking, self()})

      receive do
        :answer -> {:ok, %{status: 1, output: @logged_out}}
      after
        scaled(5_000) -> {:unknown, :no_answer}
      end
    end

    opts = Keyword.merge(ctx.opts, run: run, db: Path.join(test_dir(), "slow.db"))
    {:ok, logins} = Logins.start_link(opts)
    check = Task.async(fn -> Logins.check(logins, "work") end)
    assert_receive {:checking, checker}, scaled(5_000)
    assert Logins.screen(logins, "work-0", timeout: scaled(1_000)) == {:refused, :unknown_login}
    send(checker, :answer)
    assert Task.await(check, scaled(5_000)) == {:refused, {:login, :logged_out}}
  end
end
