defmodule CodingAgentFramework.Logins.Facts do
  @moduledoc """
  Tells the instance of a node's accounts and their logins (F-891): one fact with the names of all
  the accounts when they changed since they were last told, then one for each row of the node's own
  `logins` that changed. It runs on a node only.

  What was told is a row of `login_told`, and of `accounts_told`, in the node's store. The read of
  the logins, the comparison, that row and the fact are one transaction, the one `write:` runs its
  function in (`CodingAgentFramework.Link.Node.write/2`). So a change is told once, whatever ends
  in between, and a node with a new store tells every row. The time of a check is no change.

  A fact's `kind` is `login`, and its body `account`, `state`, `method`, `expires_at`,
  `refused_at` and, for a `lost` login, `problem`. The problem of a check that could not tell may
  hold what the check printed, so it stays on its host. A login is the host's and no agent's, so
  the fact's `agent` is empty.

  The kind `accounts` has one field, `accounts`. The instance then forgets the logins of every other
  account of this host. So what was told of an account that went is forgotten here too, and one that
  comes back is told anew.

  It reads at its start and at each cue of `Logins`. When the store does not take the facts, it
  logs that and tries again after `again_after:` ms.

  It also asks for the check of each account's login, once, when the link is first up after its
  start: no agent has run yet on a new node, so nothing else asks. The checks run one after the
  other in a process of their own, and what they find comes back as a cue.

      {:ok, facts} = Logins.Facts.start_link(accounts: ["work"],
        write: &Link.Node.write(node, &1), check: &Logins.check(logins, &1))
  """

  use GenServer

  require Logger

  alias CodingAgentFramework.Logins.Table
  alias CodingAgentFramework.Store

  @again 5_000
  @told "CREATE TABLE IF NOT EXISTS login_told (account TEXT PRIMARY KEY, body TEXT NOT NULL)"
  @names "CREATE TABLE IF NOT EXISTS accounts_told (one INTEGER PRIMARY KEY CHECK (one = 1), " <>
           "names TEXT NOT NULL)"

  @doc """
  Starts it. Options: `accounts:`, the names of the node's accounts; `write:`, a function of a
  function of the node's store that answers facts, which runs it in one transaction and answers
  `{:ok, numbers}` or why not; and optionally `check:`, a function that checks an account's login
  (none by default), `up?:`, a function that says if the link is up now (false by default), for a
  start of this process under a link that is up already; and `again_after:` (ms, 5 000 by default).
  """
  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc "What it reads, for `Cues`: `logins`."
  @spec reads() :: %{topics: [String.t()], cue: (pid, map -> :ok)}
  def reads, do: %{topics: ~w(logins), cue: &cue/2}

  @doc "Hands it a cue of `Logins`: the logins are read again. Answers `:ok` at once."
  @spec cue(GenServer.server(), map) :: :ok
  def cue(facts, _cue), do: GenServer.cast(facts, :tell)

  @doc "Tells it that the link is up: the first time, each account's login is checked."
  @spec up(GenServer.server()) :: :ok
  def up(facts), do: GenServer.cast(facts, :up)

  @doc """
  The facts of the node's `accounts` and of their logins in `db` that changed since they were told,
  which are marked told. The names come first. Run it inside the transaction that stores them.
  """
  @spec changed(Store.db(), [String.t()]) :: [map]
  def changed(db, accounts) do
    for table <- [@told, @names], do: Store.query(db, table, [])
    names = names(db, Enum.sort(accounts))
    names ++ logins(db, accounts)
  end

  defp names(db, accounts) do
    text = Store.text(accounts)

    if Store.query(db, "SELECT names FROM accounts_told", []) == [[text]] do
      []
    else
      Store.upsert(db, "accounts_told", one: 1, names: text)
      others = "account NOT IN (SELECT value FROM json_each(?1))"
      Store.query(db, "DELETE FROM login_told WHERE #{others}", [text])
      [%{agent: "", kind: "accounts", fence: 0, body: %{"accounts" => accounts}}]
    end
  end

  defp logins(db, accounts) do
    told = Map.new(Store.query(db, "SELECT account, body FROM login_told", []), &List.to_tuple/1)

    for {account, row} <- Enum.sort(Table.rows(db)),
        account in accounts,
        body = body(row),
        text = Store.text(body),
        told[account] != text do
      Store.upsert(db, "login_told", account: account, body: text)
      %{agent: "", kind: "login", fence: 0, body: body}
    end
  end

  # String keys, whose order in the JSON is the same in every VM, so a restart tells nothing anew.
  defp body(row) do
    %{
      "account" => row.account,
      "state" => row.state,
      "method" => row.method,
      "expires_at" => row.expires_at,
      "refused_at" => row.refused_at,
      "problem" => if(row.state == "lost", do: row.problem)
    }
  end

  @impl true
  def init(opts) do
    s = %{
      accounts: Keyword.fetch!(opts, :accounts),
      write: Keyword.fetch!(opts, :write),
      # Nil once each login was asked for.
      check: Keyword.get(opts, :check),
      again: Keyword.get(opts, :again_after, @again),
      timer: nil
    }

    {:ok, s, {:continue, {:tell, Keyword.get(opts, :up?, fn -> false end)}}}
  end

  @impl true
  def handle_continue({:tell, up?}, s) do
    s = tell(s)
    {:noreply, if(up?.(), do: check(s), else: s)}
  end

  @impl true
  def handle_cast(:tell, s), do: {:noreply, tell(s)}
  def handle_cast(:up, s), do: {:noreply, check(s)}

  @impl true
  def handle_info(:again, s), do: {:noreply, tell(%{s | timer: nil})}
  # The checks ended. What they found is in the rows, a check that could not tell included.
  def handle_info({:DOWN, _ref, :process, _pid, _reason}, s), do: {:noreply, s}

  defp check(%{check: nil} = s), do: s

  defp check(%{check: check, accounts: accounts} = s) do
    spawn_monitor(fn -> Enum.each(accounts, check) end)
    %{s | check: nil}
  end

  defp tell(s) do
    if s.timer, do: Process.cancel_timer(s.timer)

    case s.write.(&changed(&1, s.accounts)) do
      {:ok, _numbers} ->
        %{s | timer: nil}

      no ->
        Logger.warning("logins: not told yet, again in #{s.again} ms: #{inspect(no)}")
        %{s | timer: Process.send_after(self(), :again, s.again)}
    end
  end
end
