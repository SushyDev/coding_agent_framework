defmodule CodingAgentFramework.Logins.Facts do
  @moduledoc """
  Tells the instance of a node's logins (F-891, unit 3): one fact for each row of the node's own
  `logins` that changed since it was last told. It runs on a node only.

  What was told is a row of `login_told`, in the node's store. The read of the logins, the
  comparison, that row and the fact are one transaction, the one `write:` runs its function in
  (`CodingAgentFramework.Link.Node.write/2`). So a change is told once, whatever ends in between,
  and a node with a new store tells every row. The time of a check is no change.

  A fact's `kind` is `login`, and its body `account`, `state`, `method`, `expires_at`,
  `refused_at` and, for a `lost` login, `problem`. The problem of a check that could not tell may
  hold what the check printed, so it stays on its host. A login is the host's and no agent's, so
  the fact's `agent` is empty.

  It reads at its start and at each cue of `Logins`. When the store does not take the facts, it
  logs that and tries again after `again_after:` ms.

      {:ok, facts} = Logins.Facts.start_link(write: &Link.Node.write(node, &1))
  """

  use GenServer

  require Logger

  alias CodingAgentFramework.Logins.Table
  alias CodingAgentFramework.Store

  @again 5_000
  @told "CREATE TABLE IF NOT EXISTS login_told (account TEXT PRIMARY KEY, body TEXT NOT NULL)"

  @doc """
  Starts it. Options: `write:`, a function of a function of the node's store that answers facts,
  which runs it in one transaction and answers `{:ok, numbers}` or why not; and `again_after:`
  (ms, 5 000 by default).
  """
  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc "What it reads, for `Cues`: `logins`."
  @spec reads() :: %{topics: [String.t()], cue: (pid, map -> :ok)}
  def reads, do: %{topics: ~w(logins), cue: &cue/2}

  @doc "Hands it a cue of `Logins`: the logins are read again. Answers `:ok` at once."
  @spec cue(GenServer.server(), map) :: :ok
  def cue(facts, _cue), do: GenServer.cast(facts, :tell)

  @doc """
  The facts of the logins in `db` that changed since they were told, which are marked told. Run
  it inside the transaction that stores them.
  """
  @spec changed(Store.db()) :: [map]
  def changed(db) do
    Store.query(db, @told, [])
    told = Map.new(Store.query(db, "SELECT account, body FROM login_told", []), &List.to_tuple/1)

    for {account, row} <- Enum.sort(Table.rows(db)),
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
    again = Keyword.get(opts, :again_after, @again)
    {:ok, %{write: Keyword.fetch!(opts, :write), again: again, timer: nil}, {:continue, :tell}}
  end

  @impl true
  def handle_continue(:tell, s), do: {:noreply, tell(s)}

  @impl true
  def handle_cast(:tell, s), do: {:noreply, tell(s)}

  @impl true
  def handle_info(:again, s), do: {:noreply, tell(%{s | timer: nil})}

  defp tell(s) do
    if s.timer, do: Process.cancel_timer(s.timer)

    case s.write.(&changed/1) do
      {:ok, _numbers} ->
        %{s | timer: nil}

      no ->
        Logger.warning("logins: not told yet, again in #{s.again} ms: #{inspect(no)}")
        %{s | timer: Process.send_after(self(), :again, s.again)}
    end
  end
end
