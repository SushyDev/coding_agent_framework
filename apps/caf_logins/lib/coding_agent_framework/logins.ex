defmodule CodingAgentFramework.Logins do
  @moduledoc """
  Each account's login, checked with `claude auth status` under the launch's own environment
  and kept a while, read before a start or a resume (F-181; F-177's new-2). Files alone cannot
  tell: on macOS the login is in the Keychain, and an expired or revoked one leaves every file
  in place, so a session started on it waits on Claude Code's own login screen.

  The framework reads no credential: `claude auth status` reads it, as the launch would, and
  prints whether it is logged in (`CodingAgentFramework.Logins.Status`). The embedding app
  gives `run:`, a function of an account's name that runs it there and answers as
  `CodingAgentFramework.Shell.run/4` does; the library builds no command line of its own.

  A check's state is kept for `max_age` ms (default 10 minutes), logged in or refused, in
  `CodingAgentFramework.Logins.Table`; one that could not tell (the run refused, timed out or
  printed what is not its JSON) is written with its problem and kept for no time, so the next
  read checks again. A refused login is a `login` prompt (`CodingAgentFramework.Prompts`)
  from its first refusal until a check finds it logged in: a person logs in (`bin/caf-login`)
  and answers it `check`, which is `recheck/3`. Every write that changes a row's state cues
  `logins:<host>`.

  **A login from the panel** (F-482, `model/tla/Login.tla`). The operator logs an account in
  without a terminal: `login_start/3` runs `claude auth login` in a window of the instance's
  own tmux server (`CodingAgentFramework.Logins.Window`), `screen/3` reads that window, by the
  login's id or by its account, and `send/4` types one line into it, the code the browser
  shows. One login runs per account at a time. Each running login's window is read every `tick:` ms. Once the program exits, or its
  window is gone, a check of `claude auth status` decides: logged in is `done`, anything else
  `failed` with the check's answer as its reason. A login still running after `login_max:` ms
  is `failed` with reason `:expired`. An ended login's window is killed by its pane id, again
  at each tick until tmux answers it gone. Each change of a login is a cue `%{topic:
  "logins:<host>", login: {:login, id, :screen | :done | :failed}}`. Only the operator starts
  or drives a login: the app's surface and the operator's MCP tools call it. Claude Code's
  onboarding screens at the account's first start are left to that start.

  Every check of `claude auth status` runs in a process of its own, which this one monitors,
  so a read or a send never waits behind one. Each login window's session and pane id are
  stored (`Logins.Table`) from before tmux is asked to open it until tmux answers it gone, and
  a start kills each stored one by its own pane id: a restart leaves no window. A window's text
  and URL, and a code on its way, are held in a `Logins.Secret`, which inspect never shows: no
  crash report or `:sys.get_status/1` holds them.

  **A lent login** (`lent:`, F-891, `model/tla/LentLogin.tla`). On a host whose accounts run on
  copies the instance sends (`CodingAgentFramework.Logins.Lender`), a login that is refused is
  `waiting`: its copy ended or never came. It has no refusal time and so no prompt, as no person
  can log in there. Once a newer copy is in the account's folder, it is checked, and the wait ends.

  The caller's supervision tree starts one per instance, named, if at all, in the instance's
  own registry (`name:`).

      {:ok, logins} = Logins.start_link(accounts: accounts, host: "laptop", db: db, run: run)
      Logins.check(logins, "work")
      #=> :ok
      Logins.check(logins, "home")
      #=> {:refused, {:login, :logged_out}}
      {:ok, id} = Logins.login_start(logins, "home")
      Logins.screen(logins, id)
      #=> {:ok, %{id: id, account: "home", state: :running, url: "https://…", text: "…"}}
      Logins.login_start(logins, "home")
      #=> {:refused, {:login_running, id}}
      Logins.screen(logins, {:account, "home"})
      #=> {:ok, %{id: id, account: "home", state: :running, url: "https://…", text: "…"}}
      Logins.send(logins, id, "the-code-from-the-browser")
      #=> {:ok, :sent}
  """

  use GenServer

  alias CodingAgentFramework.{Accounts, Tmux}
  alias CodingAgentFramework.Logins.{Lent, Secret, Status, Table, Window}
  alias CodingAgentFramework.Store
  alias CodingAgentFramework.Store.Skip

  @max_age 10 * 60 * 1000
  # A check runs Claude Code once; its own run is bounded by the app's `run`.
  @call 60_000
  @login_max 15 * 60 * 1000
  @tick 1_000
  # The longest one request of a turn runs on the login it was started with.
  @just_came 60_000
  # The shortest time between two checks of a new copy that could not tell.
  @look_again 60_000

  @doc """
  Starts it. Options: `accounts:` (an `Accounts`), `host:` (for the topic), `db:` (its SQLite
  path), `run:` (a function of an account's name, answering `{:ok, %{status: status, output:
  output}}`, `{:refused, reason}` or `{:unknown, reason}`), and optionally `max_age:` (ms),
  `notify:` (a function of one cue) and `clock:` (a function answering ms).

  A login from the panel also needs `tmux:` (the instance's `Tmux` server), `sh:` (the host's
  shell's path) and `login:` (a function of an account's name answering `{:ok, argv}`, the
  `claude auth login` command with the launch's environment, or a refusal); without them
  `login_start/2` is refused `:no_login`. `login_max:` (ms, default 15 minutes) bounds a
  login, and `tick:` (ms, default 1 000) is how often a running login's window is read, and the
  folder of a lent login that waits. `lent:` names the accounts whose login here is lent (none by
  default).
  """
  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))

  @doc "The topics of the cues it writes (`CodingAgentFramework.Cues`): `logins:<host>`."
  @spec writes() :: [String.t()]
  def writes, do: ~w(logins:*)

  @doc """
  `account`'s login, checked now unless a check younger than `max_age` says it: `:ok` (logged
  in), `{:refused, {:login, :logged_out | :expired | :lost}}` (`:lost`: see `lost/4`),
  `{:refused, {:login, :waiting}}` (a lent login whose copy ended or never came),
  `{:refused, {:unknown_account, name}}`,
  or `{:unknown, reason}` when the check could not tell. Option `:timeout` (ms).
  """
  @spec check(GenServer.server(), String.t(), keyword) ::
          :ok | {:refused, term} | {:unknown, term}
  def check(logins, account, opts \\ []), do: call(logins, {:check, account, false}, opts)

  @doc """
  Marks `account`'s login lost (F-563, `Login.tla`'s Read): a session's screen ended a turn on
  "Login expired" (`reason` `:expired`; a refresh refused, or a plan on hold) or "Not logged in"
  (`:logged_out`). The row reads `lost`, with the reason as its `problem`, and its `login`
  prompt opens; a refusal already kept keeps its time, so the prompt opens once. The mark stays
  until `recheck/3` reads the account logged in, a login from the panel ends `done`, or a
  session that failed under it ends a turn (`stopped/4`): `check/3` answers `{:refused,
  {:login, :lost}}` meanwhile and runs no status check, which may read logged in what the
  server refuses. Option `session:` (the session's id) records that session as failed under
  the mark, at the time of the mark (F-857). Answers `:ok`, or `{:refused, {:unknown_account,
  name}}`. A lent login is marked by a failed turn alone (`failed/4`), so a screen's word on one
  is `{:refused, {:lent, name}}` (F-891). Option `:timeout` (ms).

      Logins.lost(logins, "home", :expired, session: "s-1")
      #=> :ok
  """
  @spec lost(GenServer.server(), String.t(), :expired | :logged_out, keyword) ::
          :ok | {:refused, term} | {:unknown, term}
  def lost(logins, account, reason, opts \\ []) when reason in [:expired, :logged_out],
    do: call(logins, {:lost, account, reason, opts[:session]}, opts)

  @doc """
  Marks `account`'s login lost from a session's hook event (F-857, `Login.tla`'s Take): a
  `StopFailure` with `error: "authentication_failed"`, as `CodingAgentFramework.LoginEvents`
  reads it from `Intake`'s row. `failure` is `%{session: id, id: row_id, at: ms, reason:
  :expired | :logged_out}`, with the row's id and its `written_at`. A failure at or before the
  row's `login_at`, a tie too, is stale and marks nothing: `{:ok, :stale}`. Else it marks as
  `lost/4` does, keeping a first mark, so many sessions failing open one prompt, and records the
  session as failed under the mark, once: `{:ok, :marked}`. `{:refused, {:unknown_account,
  name}}` otherwise. Option `:timeout` (ms).

      Logins.failed(logins, "home", %{session: "s-1", id: 41, at: 1_000, reason: :expired})
      #=> {:ok, :marked}
  """
  @spec failed(GenServer.server(), String.t(), map, keyword) ::
          {:ok, :marked | :stale} | {:refused, term} | {:unknown, term}
  def failed(logins, account, %{reason: reason} = failure, opts \\ [])
      when reason in [:expired, :logged_out],
      do: call(logins, {:failed, account, failure}, opts)

  @doc """
  A session's turn ended on `account` with no error (F-857, `Login.tla`'s Take of a Stop):
  `stop` is `%{session: id, id: row_id, at: ms}`, its `Intake` row's id and `written_at`. The
  server took a request on the login, so a mark under which that session failed clears, when
  the Stop came after its failure: by row order when both are rows, else by time. The row reads
  logged in, its `login_at` the Stop's time, and its `login` prompt closes: `{:ok, :cleared}`.
  A Stop of any other session clears nothing (`{:ok, :kept}`): it may run on a login a person
  replaced on disk, and say nothing of this one. `{:refused, {:unknown_account, name}}`
  otherwise. Option `:timeout` (ms).

      Logins.stopped(logins, "home", %{session: "s-1", id: 57, at: 2_000})
      #=> {:ok, :cleared}
  """
  @spec stopped(GenServer.server(), String.t(), map, keyword) ::
          {:ok, :cleared | :kept} | {:refused, term} | {:unknown, term}
  def stopped(logins, account, %{session: _, id: _, at: _} = stop, opts \\ []),
    do: call(logins, {:stopped, account, stop}, opts)

  @doc """
  A session's pane shows the success line of a person's `/login` (F-857, `Login.tla`'s
  PaneRead): the mark holds the session's mailbox, so no turn may come to clear it. When that
  session failed under the mark, the login is checked now, as `recheck/3`, and answers as it
  does; a check that reads it logged in clears the mark. Any other session's line runs nothing
  (`{:refused, :not_failed}`): a line may stay on a screen from an earlier login. Option
  `:timeout` (ms).

      Logins.pane_login(logins, "home", "s-1")
      #=> :ok
  """
  @spec pane_login(GenServer.server(), String.t(), String.t(), keyword) ::
          :ok | {:refused, term} | {:unknown, term}
  def pane_login(logins, account, session, opts \\ []),
    do: call(logins, {:pane, account, session}, opts)

  @doc """
  Whether `account` is marked lost (`lost/4`), or a check since read it logged out or expired,
  read from its row with no check:
  `{:ok, true}` or `{:ok, false}`, or `{:refused, {:unknown_account, name}}`. `Mailbox` holds a
  session's rows by it, and lets one into a screen that reads logged out only once it reads
  false (F-582, `Login.tla`'s Pickup). Option `:timeout` (ms).

      Logins.marked(logins, "home")
      #=> {:ok, false}
  """
  @spec marked(GenServer.server(), String.t(), keyword) ::
          {:ok, boolean} | {:refused, term} | {:unknown, term}
  def marked(logins, account, opts \\ []), do: call(logins, {:marked, account}, opts)

  @doc "As `check/3`, but checked now whatever the last check said: a `login` prompt's answer."
  @spec recheck(GenServer.server(), String.t(), keyword) ::
          :ok | {:refused, term} | {:unknown, term}
  def recheck(logins, account, opts \\ []), do: call(logins, {:check, account, true}, opts)

  @doc """
  Whether a launch may run on `account` now: prepared (`Accounts.ready/2`) and logged in
  (`check/3`). Answers `{:ok, account}` (the `Accounts.Account`), or the refusal of the first
  that fails, or `{:unknown, reason}`: the rule `Mains`, `Delegates` and the `Mover` share, given
  to `CodingAgentFramework.Usage.pick/4` as its `usable:`.
  """
  @spec usable(GenServer.server(), Accounts.t(), String.t()) ::
          {:ok, Accounts.Account.t()} | {:refused, term} | {:unknown, term}
  def usable(logins, accounts, name) do
    with {:ok, account} <- Accounts.ready(accounts, name),
         :ok <- check(logins, name),
         do: {:ok, account}
  end

  @doc """
  Starts `claude auth login` on `account` in a window of its own, the account's config
  directory made first when it is missing. Answers `{:ok, login_id}`, or `{:refused, reason}`:
  `:unknown_account`, `{:login_running, id}` (login `id` runs on the account; `screen/3` reads
  it), `:login_starting` (another start's status check runs, and no login has an id yet),
  `:already_logged_in` (a check
  now reads it logged in; no check runs for an account marked `lost`, `lost/4`), `:no_login`
  (no `tmux:`, `sh:` or `login:`), or the login command's
  or tmux's refusal. When tmux's answer to the window's start is unknown, the login is kept
  running all the same and answers `{:unknown, {:login, id, reason}}`: its next read finds the
  window by its session's tag, or ends the login when there is none. Option `:timeout` (ms).
  """
  @spec login_start(GenServer.server(), String.t(), keyword) ::
          {:ok, String.t()} | {:refused, term} | {:unknown, term}
  def login_start(logins, account, opts \\ []),
    do: call(logins, {:login_start, account}, opts)

  @doc """
  Login `id` as its window last showed: `{:ok, %{id, account, state, text, url, reason}}`, with
  `state` `:running`, `:done` or `:failed`, `url` the login link the screen shows (nil when
  none), and `reason` why a login failed (nil otherwise). The newest login of each account is
  kept after it ends. `{:refused, :unknown_login}` for any other id.

  `{:account, account}` in place of an id answers that account's newest login, running or
  ended, so a panel that did not start it can open it. It is refused `:no_login` when the
  account has had none since this process started, and `:unknown_account` for an account
  not in the config.

      Logins.screen(logins, {:account, "home"})
      #=> {:ok, %{id: "home-12", account: "home", state: :done, text: "…", url: nil, reason: nil}}
  """
  @spec screen(GenServer.server(), String.t() | {:account, String.t()}, keyword) ::
          {:ok, map} | {:refused, term} | {:unknown, term}
  def screen(logins, id, opts \\ []), do: call(logins, {:screen, id}, opts)

  @doc """
  Types `text` into login `id`'s window, then Enter: the code the browser shows. Refused when
  the login is not running (`:not_running`, `:unknown_login`), its window is not found yet
  (`:no_window`), or the text is not one short
  line (`Window.line/1`: no control character, at most 2 048 bytes). Answers `{:ok, :sent}`
  or tmux's answer.
  """
  @spec send(GenServer.server(), String.t(), term, keyword) ::
          {:ok, :sent} | {:refused, term} | {:unknown, term}
  def send(logins, id, text, opts \\ []),
    do: call(logins, {:send, id, %Secret{value: text}}, opts)

  defp call(logins, request, opts) do
    timeout = Keyword.get(opts, :timeout, @call)
    GenServer.call(logins, request, timeout)
  catch
    :exit, {:noproc, _} -> {:refused, :no_logins}
    :exit, {:timeout, _} -> {:unknown, {:timeout, Keyword.get(opts, :timeout, @call)}}
    :exit, {reason, _} -> {:unknown, {:exit, reason}}
  end

  @impl true
  def init(opts) do
    with {:ok, db} <- Table.open(Keyword.fetch!(opts, :db)) do
      tmux = Keyword.get(opts, :tmux)

      s = %{
        accounts: Keyword.fetch!(opts, :accounts),
        host: Keyword.fetch!(opts, :host),
        run: Keyword.fetch!(opts, :run),
        max_age: Keyword.get(opts, :max_age, @max_age),
        notify: Keyword.get(opts, :notify, fn _ -> :ok end),
        clock: Keyword.get(opts, :clock, fn -> System.os_time(:millisecond) end),
        db: db,
        tmux: tmux,
        sh: Keyword.get(opts, :sh),
        login: Keyword.get(opts, :login),
        login_max: Keyword.get(opts, :login_max, @login_max),
        tick: Keyword.get(opts, :tick, @tick),
        ticking: false,
        logins: %{},
        # The status checks running off this process: each monitor's ref, its account, when it
        # began, and what its answer is for.
        checks: %{},
        # The accounts whose start waits on its status check: a second start is refused.
        starting: MapSet.new(),
        # The windows of ended logins whose kill tmux has not confirmed, by session: pane or nil.
        kills: %{},
        # The accounts whose login here is a copy the instance lends (F-891).
        lent: Keyword.get(opts, :lent, []),
        # When the last check of a new copy began, by account, until one says logged in.
        looked: %{}
      }

      # The windows a run before this one left (its stored rows): each is killed by its own pane
      # id, then forgotten, so one login per account holds across a restart.
      s = if tmux, do: %{s | kills: Table.windows(db)}, else: s
      {:ok, s |> kill_pending() |> ticking()}
    else
      {:refused, reason} -> {:stop, reason}
    end
  end

  @impl true
  # Every call makes no write after it acts outside the process: a kept check's read, a
  # status check's start, a screen or a send. Their writes happen when a check answers.
  def handle_call(request, from, state),
    do: Skip.call(state, fn -> handle_request(request, from, state) end)

  defp handle_request({:check, account, again}, from, s) do
    if account in s.accounts.names do
      # One clock read per check: the kept row's age and the check's start share it, so a
      # refusal's time is the time of the check that refused (F-205).
      now = s.clock.()

      case kept(s, account, again, now) do
        nil -> {:noreply, checking(s, account, {:reply, from}, now)}
        outcome -> {:reply, outcome, s}
      end
    else
      {:reply, {:refused, {:unknown_account, account}}, s}
    end
  end

  defp handle_request({:login_start, account}, from, s) do
    with true <- account in s.accounts.names or {:refused, :unknown_account},
         true <- account not in s.starting or {:refused, :login_starting},
         nil <- Enum.find_value(running(s, account), &{:refused, {:login_running, &1.id}}),
         true <- (s.tmux && s.sh && s.login && true) || {:refused, :no_login} do
      if lost?(s, account) do
        {reply, s} = open_login(s, account)
        {:reply, reply, ticking(s)}
      else
        s = %{s | starting: MapSet.put(s.starting, account)}
        {:noreply, checking(s, account, {:start, from})}
      end
    else
      refused -> {:reply, refused, s}
    end
  end

  defp handle_request({:marked, account}, _from, s) do
    if account in s.accounts.names,
      do: {:reply, {:ok, marked?(s, account)}, s},
      else: {:reply, {:refused, {:unknown_account, account}}, s}
  end

  # A look's failure has no `Intake` row, so it is kept by the look's time.
  defp handle_request({:lost, account, reason, session}, _from, s) do
    cond do
      account not in s.accounts.names ->
        {:reply, {:refused, {:unknown_account, account}}, s}

      # A screen cannot say which copy failed, and the next copy is the instance's to send.
      account in s.lent ->
        {:reply, {:refused, {:lent, account}}, s}

      true ->
        now = s.clock.()
        mark(s, account, reason, session, %{"at" => now}, now)
        {:reply, :ok, ticking(s)}
    end
  end

  # `Login.tla`'s Take of a failure row: stale at or before the last login, a tie too.
  defp handle_request({:failed, account, %{session: session, id: id, at: at, reason: why}}, _, s) do
    row = Table.rows(s.db)[account]

    cond do
      account not in s.accounts.names ->
        {:reply, {:refused, {:unknown_account, account}}, s}

      stale?(row, at) or just_came?(s, account, at) ->
        {:reply, {:ok, :stale}, s}

      true ->
        mark(s, account, why, session, %{"id" => id, "at" => at}, s.clock.())
        {:reply, {:ok, :marked}, ticking(s)}
    end
  end

  # `Login.tla`'s Take of a Stop row: it clears the mark only for a session that failed under
  # it, and only when it came after that failure (`StopClears`; any other Stop is "AnyStop").
  defp handle_request({:stopped, account, %{session: session} = stop}, _from, s) do
    row = Table.rows(s.db)[account]

    cond do
      account not in s.accounts.names ->
        {:reply, {:refused, {:unknown_account, account}}, s}

      marked_row?(row) and after?(stop, failed(row)[session]) ->
        login_at = max(stop.at, row.login_at || stop.at)
        fields = %{state: "logged_in", problem: nil, refused_at: nil, checked_at: s.clock.()}
        id = Table.put(s.db, account, Map.merge(fields, %{login_at: login_at, failed: nil}))
        s.notify.(%{topic: "logins:#{s.host}", ids: [id]})
        {:reply, {:ok, :cleared}, s}

      true ->
        {:reply, {:ok, :kept}, s}
    end
  end

  # `Login.tla`'s PaneRead: a person logged in at that session's pane, so a status read now is
  # fair; it runs only for a session that failed under the mark.
  defp handle_request({:pane, account, session}, from, s) do
    row = Table.rows(s.db)[account]

    cond do
      account not in s.accounts.names ->
        {:reply, {:refused, {:unknown_account, account}}, s}

      marked_row?(row) and Map.has_key?(failed(row), session) ->
        {:noreply, checking(s, account, {:reply, from})}

      true ->
        {:reply, {:refused, :not_failed}, s}
    end
  end

  # An account keeps at most one login (`add/2` drops its ended one, and a start is refused
  # while one runs), so the one found is its newest.
  defp handle_request({:screen, {:account, account}}, _from, s) do
    reply =
      cond do
        account not in s.accounts.names -> {:refused, :unknown_account}
        login = Enum.find(Map.values(s.logins), &(&1.account == account)) -> shown(login)
        true -> {:refused, :no_login}
      end

    {:reply, reply, s}
  end

  defp handle_request({:screen, id}, _from, s) do
    case s.logins[id] do
      nil -> {:reply, {:refused, :unknown_login}, s}
      login -> {:reply, shown(login), s}
    end
  end

  defp handle_request({:send, id, %Secret{value: text}}, _from, s) do
    reply =
      case s.logins[id] do
        nil -> {:refused, :unknown_login}
        %{state: :running, pane: nil} -> {:refused, :no_window}
        %{state: :running} = l -> with(:ok <- Window.line(text), do: type(s, l, text))
        _ended -> {:refused, :not_running}
      end

    {:reply, reply, s}
  end

  @impl true
  def handle_info(:tick, s) do
    # Each write in a tick is a step of its own (`write/3`), so a busy store never undoes a kill
    # or a cue; `Skip.tick/3` keeps the count of skipped writes.
    s =
      Skip.tick(__MODULE__, %{s | ticking: false}, fn s ->
        s = kill_pending(s)
        s = Enum.reduce(running(s), s, &if(&1.checking, do: &2, else: read_login(&2, &1)))
        Enum.reduce(waiting(s), s, &look_for_copy/2)
      end)

    {:noreply, ticking(s)}
  end

  def handle_info({:DOWN, ref, :process, _pid, exit}, s) do
    case Map.pop(s.checks, ref) do
      {nil, _} ->
        {:noreply, s}

      {{account, at, purpose}, checks} ->
        result =
          case exit do
            {:checked, result} -> result
            other -> {:unknown, {:exit, other}}
          end

        s = %{s | checks: checks}

        s =
          case Skip.write(__MODULE__, s, fn -> record(s, account, result, at) end) do
            {:ok, outcome} -> checked(s, account, outcome, purpose)
            {:busy, s} -> unchecked(s, account, purpose)
          end

        {:noreply, ticking(s)}
    end
  end

  # What a status check's answer is for: a caller's reply, a start, or a login's end.
  defp checked(s, _account, outcome, {:reply, from}) do
    GenServer.reply(from, outcome)
    s
  end

  defp checked(s, account, outcome, {:start, from}) do
    s = %{s | starting: MapSet.delete(s.starting, account)}

    {reply, s} =
      if outcome == :ok,
        do: {{:refused, :already_logged_in}, s},
        else: open_login(s, account)

    GenServer.reply(from, reply)
    s
  end

  defp checked(s, account, :ok, :came), do: %{s | looked: Map.delete(s.looked, account)}
  defp checked(s, _account, _outcome, :came), do: s

  defp checked(s, _account, outcome, {:settle, id}) do
    case s.logins[id] do
      %{state: :running} = login when outcome == :ok -> ended(s, login, :done, nil)
      %{state: :running} = login -> ended(s, login, :failed, outcome)
      _gone -> s
    end
  end

  # A check whose answer met a busy store is not kept: a caller hears so, and a login is read and
  # checked again at the next tick, inside its bound.
  defp unchecked(s, _account, {:reply, from}) do
    GenServer.reply(from, {:unknown, :store_busy})
    s
  end

  defp unchecked(s, account, {:start, from}) do
    GenServer.reply(from, {:unknown, :store_busy})
    %{s | starting: MapSet.delete(s.starting, account)}
  end

  defp unchecked(s, _account, :came), do: s

  defp unchecked(s, _account, {:settle, id}) do
    case s.logins[id] do
      %{state: :running} = login -> put(s, %{login | checking: false})
      _gone -> s
    end
  end

  # The window's session is stored before tmux is asked, so a restart finds a window whose start
  # answered unknown. An unknown start keeps the login running with no pane: the next read finds
  # the pane by the session's tag, or settles the login when there is none.
  defp open_login(s, account) do
    with {:ok, dir} <- Accounts.config_dir(s.accounts, account),
         :ok <- mkdir(dir),
         {:ok, argv} <- s.login.(account) do
      id = "#{account}-#{System.unique_integer([:positive])}"
      session = "login-" <> id

      case Skip.write(__MODULE__, s, fn -> Table.put_window(s.db, session, nil) end) do
        {:ok, _} -> open_window(s, account, id, session, argv)
        {:busy, s} -> {{:unknown, :store_busy}, s}
      end
    else
      refused -> {refused, s}
    end
  end

  defp open_window(s, account, id, session, argv) do
    login = %{
      id: id,
      account: account,
      session: session,
      pane: nil,
      started_at: s.clock.(),
      state: :running,
      checking: false,
      screen: %Secret{value: %{text: "", url: nil}},
      reason: nil
    }

    case Tmux.new_session(s.tmux, session, Window.argv(s.sh, argv), size: Window.size()) do
      {:ok, pane} ->
        s = stored(s, fn -> Table.put_window(s.db, session, pane) end)
        {{:ok, id}, add(s, %{login | pane: pane})}

      {:unknown, reason} ->
        {{:unknown, {:login, id, reason}}, add(s, login)}

      # A row a busy store kept is forgotten by the kill list, which finds no window by its tag.
      refused ->
        case Skip.write(__MODULE__, s, fn -> Table.forget_window(s.db, session) end) do
          {:ok, _} -> {refused, s}
          {:busy, s} -> {refused, %{s | kills: Map.put(s.kills, session, nil)}}
        end
    end
  end

  # A window's pane that a busy store did not keep leaves its row with no pane: a restart finds
  # the pane by the session's tag, as it does after a start that answered unknown.
  defp stored(s, write) do
    case Skip.write(__MODULE__, s, write) do
      {:ok, _} -> s
      {:busy, s} -> s
    end
  end

  defp add(s, login),
    do: %{s | logins: Map.put(drop_ended(s.logins, login.account), login.id, login)}

  defp mkdir(dir) do
    case File.mkdir_p(dir) do
      :ok -> :ok
      {:error, reason} -> {:unknown, {:mkdir, reason}}
    end
  end

  defp type(s, login, text) do
    Tmux.write(s.tmux, login.pane, login.session, {:line, text})
  end

  # The newest login of an account is kept once it ended, for its last screen; an older one goes.
  defp drop_ended(logins, account),
    do: Map.reject(logins, fn {_, l} -> l.account == account and l.state != :running end)

  defp running(s), do: for({_, %{state: :running} = l} <- s.logins, do: l)
  defp running(s, account), do: for(%{account: ^account} = l <- running(s), do: l)

  defp ticking(%{ticking: false} = s) do
    if running(s) != [] or s.kills != %{} or waiting(s) != [] do
      Process.send_after(self(), :tick, s.tick)
      %{s | ticking: true}
    else
      s
    end
  end

  defp ticking(s), do: s

  # The lent logins here whose copy ended, or never came (`LentLogin.tla`'s Refused).
  defp waiting(%{lent: []}), do: []

  defp waiting(s) do
    rows = Table.rows(s.db)
    for a <- s.lent, match?(%{state: "waiting"}, rows[a]), do: rows[a]
  end

  # A copy that came since the wait began, or since its last check, is checked once (GoesOn). A
  # file's time is in whole seconds. A check that could not tell leaves the copy as new, so the next
  # one waits its time.
  defp look_for_copy(%{account: account, checked_at: at}, s) do
    checking? = Enum.any?(s.checks, fn {_ref, {a, _, why}} -> a == account and why == :came end)
    came = came_at(s, account)
    now = s.clock.()
    due? = now >= Map.get(s.looked, account, now - @look_again) + @look_again

    if came && came + 999 >= at && due? && not checking?,
      do: checking(%{s | looked: Map.put(s.looked, account, now)}, account, :came),
      else: s
  end

  # When the file of `account`'s copy was written, or nil. Its content is not read.
  defp came_at(s, account) do
    with {:ok, dir} <- Accounts.config_dir(s.accounts, account),
         {:ok, %{mtime: seconds}} <- File.stat(Lent.file(dir), time: :posix) do
      seconds * 1_000
    else
      _ -> nil
    end
  end

  # A turn that failed soon after a copy came may have asked with the one before it. So the new
  # one is not taken for ended: the next failure says that.
  defp just_came?(s, account, failed_at) do
    came = if account in s.lent, do: came_at(s, account)
    came != nil and came + @just_came >= failed_at
  end

  # One read of a running login (`Login.tla`): expired past its bound, else its window read, and
  # once the program ended (its marker shows, or its window is gone) the status check decides.
  defp read_login(s, login) do
    cond do
      s.clock.() - login.started_at >= s.login_max -> ended(s, login, :failed, :expired)
      login.pane == nil -> find_window(s, login)
      true -> capture(s, login)
    end
  end

  defp find_window(s, login) do
    case pane_of(s, login.session) do
      {:ok, nil} ->
        settle(s, login)

      {:ok, pane} ->
        s = stored(s, fn -> Table.put_window(s.db, login.session, pane) end)
        login = %{login | pane: pane}
        capture(put(s, login), login)

      # A list that failed is tried again at the next tick, and the bound still holds.
      _unknown ->
        s
    end
  end

  defp capture(s, login) do
    case Tmux.capture(s.tmux, login.pane, login.session) do
      {:ok, %{text: screen}} ->
        read = Window.read(screen)
        was = login.screen.value
        login = %{login | screen: %Secret{value: %{text: read.text, url: read.url || was.url}}}
        s = if read.text != was.text, do: cue(s, login, :screen), else: s
        if read.ended, do: settle(s, login), else: put(s, login)

      {:refused, why} when why in [:no_pane, :no_server] ->
        settle(s, login)

      # A read that failed otherwise is tried again at the next tick, and the bound still holds.
      _unknown ->
        s
    end
  end

  defp settle(s, login) do
    s = put(s, %{login | checking: true})
    checking(s, login.account, {:settle, login.id})
  end

  # The window goes on the kill list, killed now and again at each tick until tmux confirms it.
  defp ended(s, login, state, reason) do
    login = %{login | state: state, reason: reason, checking: false}
    s = kill(%{s | kills: Map.put(s.kills, login.session, login.pane)}, login.session)
    cue(put(s, login), login, state)
  end

  defp kill_pending(s), do: Enum.reduce(Map.keys(s.kills), s, &kill(&2, &1))

  defp kill(s, session) do
    case kill_answer(s, session, s.kills[session]) do
      # A row a busy store kept stays on the kill list, and the next tick forgets it.
      :gone ->
        case Skip.write(__MODULE__, s, fn -> Table.forget_window(s.db, session) end) do
          {:ok, _} -> %{s | kills: Map.delete(s.kills, session)}
          {:busy, s} -> s
        end

      :unknown ->
        s
    end
  end

  # Gone once tmux answers the pane killed, or no longer there under this session's tag. A
  # window with no known pane is looked up by its session's tag first, never by a pattern.
  defp kill_answer(s, session, nil) do
    case pane_of(s, session) do
      {:ok, nil} -> :gone
      {:ok, pane} -> kill_answer(s, session, pane)
      _unknown -> :unknown
    end
  end

  defp kill_answer(s, session, pane) do
    case Tmux.kill_pane(s.tmux, pane, session) do
      {:ok, :killed} -> :gone
      {:refused, why} when why in [:no_pane, :no_server, :untagged] -> :gone
      {:refused, {:tagged_for, _other}} -> :gone
      _unknown -> :unknown
    end
  end

  # The pane tagged with `session` on the instance's server, nil when none is.
  defp pane_of(s, session) do
    case Tmux.list_panes(s.tmux) do
      {:ok, panes} ->
        {:ok, Enum.find_value(panes, &(is_map(&1) and &1.tag == session and &1.pane))}

      {:refused, :no_server} ->
        {:ok, nil}

      other ->
        other
    end
  end

  defp shown(login),
    do: {:ok, Map.merge(Map.take(login, ~w(id account state reason)a), login.screen.value)}

  defp put(s, login), do: %{s | logins: Map.put(s.logins, login.id, login)}

  defp cue(s, login, event) do
    s.notify.(%{topic: "logins:#{s.host}", login: {:login, login.id, event}})
    put(s, login)
  end

  # The kept outcome of `account`'s last check, or nil when a check must run.
  defp kept(s, account, again, now) do
    row = Table.rows(s.db)[account]
    if not again and fresh?(row, now, s.max_age), do: outcome(row)
  end

  # A login a screen found lost is kept whatever its age, until a check asked again (`recheck/3`).
  # So is one that waits for its next copy: `look_for_copy/2` checks that copy.
  defp fresh?(%{state: state}, _now, _max_age) when state in ["lost", "waiting"], do: true

  defp fresh?(%{state: state, checked_at: at}, now, max_age) when state != "unknown",
    do: now - at < max_age

  defp fresh?(_row, _now, _max_age), do: false

  # `claude auth status` runs in a process of its own, so a screen or a send never waits behind
  # it; its answer comes back as that process's exit, which this process monitors.
  defp checking(s, account, purpose, now \\ nil) do
    run = s.run
    {_pid, ref} = spawn_monitor(fn -> exit({:checked, run.(account)}) end)
    %{s | checks: Map.put(s.checks, ref, {account, now || s.clock.(), purpose})}
  end

  # Writes a check's answer, begun at `now`, to `account`'s row; answers its outcome.
  defp record(s, account, result, now) do
    row = Table.rows(s.db)[account]

    fields =
      case result do
        {:ok, %{status: status, output: output}} ->
          case Status.parse(status, output, now) do
            {:ok, %{method: method, expires_at: at}} ->
              %{state: "logged_in", method: method, expires_at: at, problem: nil, refused_at: nil}

            {:refused, why} ->
              %{state: Atom.to_string(why), problem: nil, refused_at: refused_at(row, now)}

            {:malformed, why} ->
              %{state: "unknown", problem: inspect({:malformed, why})}
          end

        {_, reason} ->
          %{state: "unknown", problem: inspect(reason)}
      end

    # A check that could not tell ends no wait, and the copy it was for is checked again.
    fields =
      if fields.state == "unknown" and match?(%{state: "waiting"}, row),
        do: %{state: "waiting", problem: fields.problem, checked_at: row.checked_at},
        else: fields |> Map.put(:checked_at, now) |> lent(s, account)

    # A refused login found again (`Login.tla`'s Cleared): each failure written up to the check's
    # start is stale from now on, and no session has failed under a mark.
    fields =
      if fields.state == "logged_in" and marked_row?(row),
        do: Map.merge(fields, %{login_at: now, failed: nil}),
        else: fields

    id = Table.put(s.db, account, fields)

    if row == nil or row.state != fields.state,
      do: s.notify.(%{topic: "logins:#{s.host}", ids: [id]})

    outcome(Map.merge(row || %{}, fields))
  end

  # A lent login is never lost here: its copy ended, and the next one comes from the instance. So
  # it has no refusal, and no prompt.
  defp lent(%{state: state} = fields, s, account) do
    if state in ~w(logged_out expired lost) and account in s.lent,
      do: Map.merge(fields, %{state: "waiting", refused_at: nil}),
      else: fields
  end

  # The first refusal since the account was last logged in opens the prompt; later ones keep it.
  defp refused_at(%{refused_at: at}, _now) when is_integer(at), do: at
  defp refused_at(_row, now), do: now

  defp outcome(%{state: "logged_in"}), do: :ok

  defp outcome(%{state: "waiting"}), do: {:refused, {:login, :waiting}}

  defp outcome(%{state: state}) when state in ["logged_out", "expired", "lost"],
    do: {:refused, {:login, String.to_existing_atom(state)}}

  defp outcome(%{problem: problem}), do: {:unknown, {:login_check, problem}}

  defp lost?(s, account), do: match?(%{state: "lost"}, Table.rows(s.db)[account])

  # Any refusal on record keeps a logged-out screen shut: a recheck that reads the account
  # logged out or expired replaces the mark, and only a login clears it (F-582).
  defp marked?(s, account), do: marked_row?(Table.rows(s.db)[account])

  defp marked_row?(row), do: match?(%{state: state} when state != "logged_in", row)

  # The first mark keeps its row's refusal time, and a second changes nothing but the sessions
  # that failed under it: each is recorded once, with its first failure (`Login.tla`'s
  # `failedAt`).
  defp mark(s, account, reason, session, failure, now) do
    row = Table.rows(s.db)[account]
    was = failed(row)

    failed =
      if is_binary(session) and not Map.has_key?(was, session),
        do: Map.put(was, session, failure),
        else: was

    marked = match?(%{state: state} when state in ["lost", "waiting"], row)

    cond do
      marked and failed == was ->
        :ok

      marked ->
        # The upsert's row must hold the NOT NULL columns, so it repeats the row's own.
        fields = %{state: row.state, checked_at: row.checked_at, failed: Store.text(failed)}
        Table.put(s.db, account, fields)

      true ->
        fields = %{state: "lost", problem: Atom.to_string(reason), checked_at: now}

        fields =
          fields
          |> Map.merge(%{refused_at: refused_at(row, now), failed: Store.text(failed)})
          |> lent(s, account)

        id = Table.put(s.db, account, fields)
        s.notify.(%{topic: "logins:#{s.host}", ids: [id]})
    end
  end

  # The sessions that failed under the mark, by session id.
  defp failed(%{failed: text}) when is_binary(text) do
    case JSON.decode(text) do
      {:ok, %{} = failed} -> failed
      _ -> %{}
    end
  end

  defp failed(_row), do: %{}

  defp stale?(%{login_at: at}, failed_at) when is_integer(at), do: failed_at <= at
  defp stale?(_row, _failed_at), do: false

  # A Stop after a failure: by `Intake`'s row order when both are rows, else by time, since a
  # look's failure has no row.
  defp after?(%{id: id}, %{"id" => failed}) when is_integer(id) and is_integer(failed),
    do: id > failed

  defp after?(%{at: at}, %{"at" => failed}) when is_integer(failed), do: at > failed
  defp after?(_stop, _failure), do: false
end
