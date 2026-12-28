defmodule CodingAgentFramework.MCP.HostCaller do
  @moduledoc """
  Makes the calls that agents on other hosts are owed (F-891, unit 8; `model/tla/HostCall.tla`). It runs
  on an instance that has a host with a node, and reads `CodingAgentFramework.MCP.HostCalls`.

  It looks at its start and at each cue `host_calls:<host>` or `host_agents:<host>`. Each row that
  is due has a process of its own, so a call that waits holds up no other but one that names it:

  - `owed`: the call is made with `CodingAgentFramework.MCP.call_once/6`, under its own id. The call
    log's row for that id is written before the act. So a call that a restart cut is answered `unknown`,
    and is never made again. Then the outcome and the order `answer` are one commit.
  - `mail`: the outcome is stored as a message to the agent, under the key `mcp-call:<id>`.

  The agent's fence is read once more just before the call. One that was given up meanwhile gets
  `{:refused, {:old_fence, now}}`, unless the call had begun. Its age is read then too. So is its row: once a
  person removed the host, a call that waits is not made, and what a call answers is told to nobody.

  **A call about a commit** waits until that commit is here, 60 s at most from the time that the call came.
  `commit:` says whether it is, asks for a fetch, and says whether it did. It is asked again at each cue. A
  call that waited in vain is refused `{:commit_not_here, commit, why}`, and one whose branch has the commit
  no more at once, `why` then `{:rewritten, now}`. Nothing acted.

  A step that could not be done, since a store was busy or a part was gone, is logged and done again
  `again_after:` ms later. That repeats no act, because of the call log's row.

  Options: `path:`, the instance's store; `hosts:`, the names of the hosts with a node; `mcp:`; `mailbox:`,
  `{module, server}`; `write:`, a function of a host and a function of its store, as
  `CodingAgentFramework.Link.write/2`; `fence:`, a function of the store, a host and an agent that answers
  the agent's fence; `commit:`, a function of a host, an agent, a commit and whether a fetch was asked for this
  call, that answers as `CodingAgentFramework.HostSeats.Commits.look/6`; `commit_within:`, 60,000 by
  default; and `again_after:`, 5,000 by default.
  """

  use GenServer

  require Logger

  alias CodingAgentFramework.MCP
  alias CodingAgentFramework.MCP.{HostCalls, Later}
  alias CodingAgentFramework.Store
  alias CodingAgentFramework.Store.Queued

  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc "What it reads, for `Cues`: the calls of agents on other hosts, and what was fetched of them."
  @spec reads() :: %{topics: [String.t()], cue: (pid, map -> :ok)}
  def reads, do: %{topics: ~w(host_calls:* host_agents:*), cue: &cue/2}

  @doc "Asks for a look without waiting for it. Answers `:ok` at once."
  @spec cue(pid, map) :: :ok
  def cue(caller, _cue \\ %{}) do
    send(caller, :look)
    :ok
  end

  @impl true
  def init(opts) do
    # Linked, so no call goes on whose caller is gone. An exit of one is read here, and ends nothing.
    Process.flag(:trap_exit, true)

    case HostCalls.open(Keyword.fetch!(opts, :path)) do
      {:ok, db} ->
        send(self(), :look)
        s = Map.new(~w(hosts mcp mailbox write fence commit)a, &{&1, Keyword.fetch!(opts, &1)})
        after_ms = Keyword.get(opts, :again_after, 5_000)
        within = Keyword.get(opts, :commit_within, 60_000)
        # `at`: the row that each process is at.
        s = Map.merge(s, %{db: db, at: %{}, again: nil, again_after: after_ms})
        {:ok, Map.put(s, :commit_within, within)}

      {:refused, reason} ->
        {:stop, reason}
    end
  end

  @impl true
  def handle_info(:look, s) do
    Queued.take(:look)
    # One that waits for its commit looks again too.
    for {pid, {_id, commit}} when commit != nil <- s.at, do: send(pid, :look)
    busy = for {_pid, {id, _commit}} <- s.at, do: id
    rows = Enum.reject(HostCalls.due(s.db, s.hosts), &(id(&1) in busy))

    at =
      for row <- rows, into: s.at, do: {spawn_link(fn -> step(s, row) end), {id(row), row.head}}

    {:noreply, %{s | at: at}}
  rescue
    e in Store.Busy -> {:noreply, again(s, e)}
  end

  def handle_info({:EXIT, pid, reason}, s) do
    {_row, at} = Map.pop(s.at, pid)
    s = %{s | at: at}

    # A row may have become due while this process was at it.
    if reason == :normal,
      do: {:noreply, tap(s, fn _ -> send(self(), :look) end)},
      else: {:noreply, again(s, reason)}
  end

  defp again(s, why) do
    Logger.warning("MCP: a call from another host waits #{s.again_after} ms: #{inspect(why)}")
    %{s | again: Queued.again({:unknown, why}, s.again, :look, s.again_after)}
  end

  defp id(row), do: {row.host, row.agent, row.call}

  defp step(s, row) do
    with not_done when elem(not_done, 0) != :ok <- do_step(s, row),
         do: if(over?(s, row), do: :ok, else: exit({:shutdown, {row.call, not_done}}))
  rescue
    e in Store.Busy -> exit({:shutdown, {row.call, e}})
  end

  defp do_step(s, %{state: "owed"} = row) do
    not_here = if row.head, do: not_here(s, row, false)
    now = s.fence.(s.db, row.host, row.agent)
    given_up = if now != row.fence, do: {:refused, {:old_fence, now}}
    opts = [refusal: given_up || not_here, age: fn -> HostCalls.age(row) end, commit: row.head]

    with false <- over?(s, row) && {:ok, :over},
         {:ok, outcome, early?} <-
           MCP.call_once(s.mcp, row.agent, row.call, row.tool, row.args, opts),
         do: s.write.(row.host, &HostCalls.answered(&1, row, outcome, early?))
  end

  defp do_step(%{mailbox: {mod, server}} = s, %{state: "mail"} = row) do
    text = Later.text(row.call, row.tool, JSON.encode!(row.outcome))

    case mod.notify(server, row.agent, text, key: Later.key(row.call), mode: :now) do
      {:unknown, _} = not_stored -> not_stored
      # The tree has the agent on a host that its mail does not go to yet, so nothing was stored (F-891).
      {:refused, {:on_host, _}} = not_stored -> not_stored
      # A refusal: no such agent is in the tree any more, so nobody is left to tell.
      _ -> s.write.(row.host, &HostCalls.told(&1, row))
    end
  end

  # Its host was removed since the look.
  defp over?(s, row), do: HostCalls.get(s.db, row).state != row.state

  # Why a call about a commit is not made, or nil once that commit is here.
  defp not_here(s, row, asked?) do
    # Each cue that came is answered by this one look, which begins after it.
    Queued.take(:look)
    here = HostCalls.here(row)
    # A clock that was set back does not say how long the call waited, so it waits no longer.
    left = if here < 0, do: 0, else: s.commit_within - here

    case over?(s, row) || s.commit.(row.host, row.agent, row.head, asked?) do
      word when word in [true, :here] ->
        nil

      {:waits, _why, asked?} when left > 0 ->
        receive(do: (:look -> :ok), after: (left -> :ok))
        not_here(s, row, asked?)

      {:waits, why, _asked?} ->
        {:refused, {:commit_not_here, row.head, why}}

      {:rewritten, _now} = why ->
        {:refused, {:commit_not_here, row.head, why}}
    end
  end
end
