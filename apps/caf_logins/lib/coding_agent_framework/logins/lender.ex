defmodule CodingAgentFramework.Logins.Lender do
  @moduledoc """
  Lends the workstation's logins to other hosts (F-891, unit 3; `model/tla/LentLogin.tla`). One
  process per instance. Each `every:` ms it reads the login file of each account it lends:

    * a host that is not known to have the copy of what the file says is sent it, as a new send
      with a number of its own (`CodingAgentFramework.Logins.Lent.send/4`). One send per host and
      account runs at a time, in a process of its own;
    * a login whose token ends within `renew_before:` ms, which no session here renewed, is
      renewed by `renew:`, a run of Claude Code. Nothing else renews a login, and no host can.

  A send or a renewal that did not end well is made again after `again_after:` ms. A host that
  answers it saw a higher number gets the next one above it at once: this store was lost or is an
  older one. An account whose own login is refused here is not sent and not renewed until a
  person logged in.

  `lent_logins` keeps, per host and account, the last number, the hash of the copy the host said
  it has, when that copy's token ends, and why the last send did not end well. It never has a
  token, and neither has this process's state: the file is read again at each tick.

  A host that tells that a login waits for a copy has none that works, as after it was set up again.
  The link's transaction then clears that hash (`Logins.Hosts.apply_fact/4`), so the same copy goes
  once more. The answer of a send from before that is not kept.

  On macOS Claude Code keeps the workstation's login in the Keychain, so there is no file, and
  nothing is lent from there.

  What does not work is one line in the log, and another only when its reason changes: a send, a
  renewal, an account with no login file to lend. No line has what a program printed.

      {:ok, lender} = Lender.start_link(db: db, loans: [%{host: "mac", account: "work"}],
        file: fn "work" -> {:ok, "/srv/work/claude/.credentials.json"} end,
        send: fn loan, {n, copy} -> :ok end,
        renew: fn account -> {:ok, %{status: 0, output: ""}} end)
  """

  use GenServer

  require Logger

  alias CodingAgentFramework.Logins.{Lent, Table}
  alias CodingAgentFramework.Store.Skip

  @every 5_000
  @again 60_000
  # Claude Code renews by itself in the last five minutes of a token, so this is under that.
  @renew_before 4 * 60_000

  @doc """
  Starts it. Options: `db:` (the instance's store file), `loans:` (each `%{host:, account:}`),
  `file:` (a function of an account that answers `{:ok, path}` or why not), `send:` (a function of
  a loan and `{n, copy}`, answering as `Lent.send/4`), `renew:` (a function of an account, answering
  as `CodingAgentFramework.Shell.run/4`), and optionally `every:`, `again_after:`, `renew_before:` (ms)
  and `clock:` (a function answering ms).
  """
  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @impl true
  def init(opts) do
    case Table.open(Keyword.fetch!(opts, :db)) do
      {:ok, db} ->
        s = %{
          db: db,
          loans: Keyword.fetch!(opts, :loans),
          file: Keyword.fetch!(opts, :file),
          send: Keyword.fetch!(opts, :send),
          renew: Keyword.fetch!(opts, :renew),
          every: Keyword.get(opts, :every, @every),
          again: Keyword.get(opts, :again_after, @again),
          renew_before: Keyword.get(opts, :renew_before, @renew_before),
          clock: Keyword.get(opts, :clock, fn -> System.os_time(:millisecond) end),
          # What runs now, by its monitor: a loan's send or an account's renewal.
          running: %{},
          # When a send or a renewal that did not end well may be made again.
          due: %{},
          # The reason last logged of a file or a renewal. A send's is in its row.
          said: %{}
        }

        {:ok, s, {:continue, :tick}}

      {:refused, reason} ->
        {:stop, reason}
    end
  end

  @impl true
  def handle_continue(:tick, s), do: {:noreply, tick(s)}

  @impl true
  def handle_info(:tick, s), do: {:noreply, tick(s)}

  def handle_info({:DOWN, ref, :process, _pid, exit}, s) do
    case Map.pop(s.running, ref) do
      {nil, _} ->
        {:noreply, s}

      {what, running} ->
        s = Skip.tick(__MODULE__, %{s | running: running}, &ended(&1, what, exit))
        {:noreply, s}
    end
  end

  defp tick(s) do
    s = Skip.tick(__MODULE__, s, &look/1)
    Process.send_after(self(), :tick, s.every)
    s
  end

  defp look(s) do
    # `Logins` asks a person for a login that is refused here.
    read =
      for account <- s.loans |> Enum.map(& &1.account) |> Enum.uniq(),
          not refused_here?(s, account),
          do: {account, read(s, account)}

    copies = for {account, {:ok, copy}} <- read, into: %{}, do: {account, copy}
    s = Enum.reduce(read, s, &found/2)

    # Each loan stores its number before its send starts, so a busy store stops between two.
    loans = Enum.filter(s.loans, &is_map_key(copies, &1.account))
    {_, s} = Skip.steps(__MODULE__, s, loans, &lend(&2, &1, copies[&1.account]))
    s
  end

  defp found({account, {:ok, copy}}, s) do
    s = forget(s, {:file, account})

    if copy.ends_at - s.clock.() < s.renew_before,
      do: renew(s, account, copy.ends_at),
      else: forget(s, {:renew, account})
  end

  defp found({account, {_, reason}}, s),
    do: say(s, {:file, account}, reason, "the login file of #{account} cannot be lent")

  defp say(s, key, reason, line) do
    if s.said[key] != reason, do: Logger.warning("#{line}: #{inspect(reason)}")
    %{s | said: Map.put(s.said, key, reason)}
  end

  defp forget(s, key), do: %{s | said: Map.delete(s.said, key)}

  defp read(s, account) do
    with {:ok, path} <- s.file.(account),
         {:ok, text} <- File.read(path),
         do: Lent.copy(text)
  end

  defp refused_here?(s, account) do
    row = Table.rows(s.db)[account]
    row != nil and row.state in ~w(logged_out expired lost)
  end

  defp renew(s, account, ends_at) do
    renew = s.renew

    if free?(s, {:renew, account}),
      do: run(s, {:renew, account}, fn -> ran(renew.(account)) end, ends_at),
      else: s
  end

  # What the run printed ends here, so no exit reason or line has it.
  defp ran({:ok, %{status: 0}}), do: :ok
  defp ran({:ok, %{status: status}}), do: {:refused, {:status, status}}
  defp ran({kind, reason}) when kind in [:refused, :unknown], do: {kind, reason}

  # The number is stored before the copy goes, so a restart never gives it to another copy.
  defp lend(s, loan, copy) do
    row = Table.loan(s.db, loan)

    if row.hash != copy.hash and free?(s, {:send, loan}) do
      n = row.n + 1
      send = s.send
      :ok = Table.put_loan(s.db, loan, n: n)
      of = {row.waits, Map.take(copy, [:hash, :ends_at])}
      run(s, {:send, loan}, fn -> send.(loan, {n, copy}) end, of)
    else
      s
    end
  end

  defp free?(s, key) do
    not Enum.any?(s.running, fn {_ref, {k, _}} -> k == key end) and
      s.clock.() >= Map.get(s.due, key, 0)
  end

  # A raise is an answer of its own and not a report: a report names the call's arguments.
  defp run(s, key, fun, of) do
    {_pid, ref} =
      spawn_monitor(fn ->
        exit({:answer, try(do: fun.(), rescue: (_ -> {:unknown, :raised}))})
      end)

    %{s | running: Map.put(s.running, ref, {key, of})}
  end

  defp ended(s, {{:send, loan} = key, {waits, copy}}, exit) do
    case exit do
      {:answer, :ok} ->
        :ok = Table.sent(s.db, loan, waits, copy)
        %{s | due: Map.delete(s.due, key)}

      {:answer, {:refused, {:older, mark}}} ->
        :ok = Table.put_loan(s.db, loan, n: mark, problem: "older")
        s

      {:answer, {_, reason}} ->
        not_sent(s, loan, reason)

      _died ->
        not_sent(s, loan, :died)
    end
  end

  # The file says whether it was renewed: a run that ended well may have left it as it was.
  defp ended(s, {{:renew, account} = key, ends_at}, exit) do
    why =
      case exit do
        {:answer, :ok} -> if not moved?(s, account, ends_at), do: :not_renewed
        {:answer, {_, reason}} -> reason
        _died -> :died
      end

    s = later(s, key)

    if why,
      do: say(s, key, why, "the login of #{account} was not renewed"),
      else: forget(s, key)
  end

  defp moved?(s, account, ends_at),
    do: match?({:ok, %{ends_at: at}} when at > ends_at, read(s, account))

  defp not_sent(s, loan, reason) do
    problem = inspect(reason)

    if Table.loan(s.db, loan).problem != problem,
      do: Logger.warning("the login of #{loan.account} was not sent to #{loan.host}: #{problem}")

    :ok = Table.put_loan(s.db, loan, problem: problem)
    later(s, {:send, loan})
  end

  defp later(s, key), do: %{s | due: Map.put(s.due, key, s.clock.() + s.again)}
end
