defmodule CodingAgentFramework.Link.Heard do
  @moduledoc """
  Whether a host is heard, and since when it is not (`model/tla/Carrier.tla`). It is shown and
  told, and decides nothing: a host that is silent may have every agent of it at work.

      {:ok, heard} = Link.Heard.start_link(host: "mac", notify: notify)
      {:ok, _} = Link.start_link(host: "mac", notify: &Link.Heard.event(heard, &1), …)

  A host is `:unheard` once no hello came for `after:` ms (15,000), counted from the cut that
  `CodingAgentFramework.Link` told, or from this process's start. A shorter cut is never shown. A
  dial that fails does not start the count again. Each hello ends it, also one that agrees on
  nothing: a host that reads `old` or `ahead` is there.

  `since` is when the cut was noticed. The host may have fallen silent earlier, by up to the
  carrier's keepalive, and ssh does not say when it last heard it. So with the default bounds a
  host reads as unheard at most about 24 s after its last word.

  A host that a person removed is `:removed`, and nothing is told of it: no time counts for it. Once
  they take it back, the count starts.

  `told:` is the host's setting: `:state` (shown only, the default) or `{:notice, ms}`, which asks
  for a notice after that long. Whoever sends it leaves it out in the host's quiet hours.

  **Events**, by `notify:`: `{:unheard, since}`, `{:notice, since}` once for each such time, and
  `{:heard, since}` when it ends. Further options: `clock:`, the time in ms, and `timer:`,
  `fun.(message, ms)`, which sends this process `message` after `ms`.

  Supervise it with its `Link` as `:one_for_all`: each alone would miss what the other knew.

  With `table:` (`table/0`) it also writes each change there, and `known/2` reads it with no call to any
  process. One table serves the hosts of an instance. The process that made it must outlive this one.
  """

  use GenServer

  @call 5_000

  @doc "Starts it. `host:` is required."
  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc "Takes an event of `Link`. Those that say nothing of a cut or a hello are passed over."
  @spec event(GenServer.server(), term) :: :ok
  def event(heard, {:state, _}), do: GenServer.cast(heard, :hello)
  def event(heard, {:cut, _}), do: GenServer.cast(heard, :cut)
  def event(heard, event) when event in [:removed, :returned], do: GenServer.cast(heard, event)
  def event(_, _), do: :ok

  @doc """
  `%{host: host, state: :heard | :unheard | :removed, since: ms, age: ms, told: setting}`. `since` and
  `age` are nil unless it is unheard.
  """
  @spec read(GenServer.server()) :: {:ok, map} | {:refused, term} | {:unknown, term}
  def read(heard) do
    GenServer.call(heard, :read, @call)
  catch
    :exit, {:noproc, _} -> {:refused, :not_running}
    :exit, {:timeout, _} -> {:unknown, {:timeout, @call}}
    :exit, {reason, _} -> {:unknown, {:exit, reason}}
  end

  @doc "A new table for the option `table:`, owned by the caller."
  @spec table() :: :ets.table()
  def table, do: :ets.new(__MODULE__, [:public, read_concurrency: true])

  @doc """
  What is known of `host` now, from the table alone: `:heard`, `:removed`, or `{:unheard, since}`. It never
  waits, so a read of many agents may ask it. `since` is nil when nobody can say it: the host's process or
  the table is gone, or no such host was started.

      iex> alias CodingAgentFramework.Link.Heard
      iex> table = Heard.table()
      iex> {:ok, _heard} = Heard.start_link(host: "mac", table: table)
      iex> {Heard.known(table, "mac"), Heard.known(table, "box")}
      {:heard, {:unheard, nil}}
  """
  @spec known(:ets.table(), String.t()) :: :heard | :removed | {:unheard, integer | nil}
  def known(table, host) do
    case :ets.lookup(table, host) do
      [{_host, pid, state, since}] ->
        # The row of a process that ended says what was, and nobody counts for the host now.
        cond do
          not Process.alive?(pid) -> {:unheard, nil}
          state == :unheard -> {:unheard, since}
          true -> state
        end

      [] ->
        {:unheard, nil}
    end
  rescue
    ArgumentError -> {:unheard, nil}
  end

  @impl true
  def init(opts) do
    defaults = [
      table: nil,
      told: :state,
      after: 15_000,
      notify: fn _ -> :ok end,
      clock: fn -> System.os_time(:millisecond) end,
      timer: &Process.send_after(self(), &1, &2)
    ]

    o = defaults |> Keyword.merge(opts) |> Map.new()
    _ = Map.fetch!(o, :host)
    {:ok, written(count(%{o: o, since: nil, shown: false, removed: false, count: 0}))}
  end

  defp written(%{o: %{table: nil}} = s), do: s

  defp written(s) do
    {state, since} = shown(s)
    :ets.insert(s.o.table, {s.o.host, self(), state, since})
    s
  end

  defp shown(%{removed: true}), do: {:removed, nil}
  defp shown(%{shown: true, since: since}), do: {:unheard, since}
  defp shown(_s), do: {:heard, nil}

  # `count` numbers the times without a word, so a timer of an earlier one says nothing.
  defp count(s) do
    s = %{s | since: s.o.clock.(), count: s.count + 1}
    s.o.timer.({:unheard, s.count}, s.o.after)
    with {:notice, ms} <- s.o.told, do: s.o.timer.({:notice, s.count}, max(ms, s.o.after))
    s
  end

  @impl true
  def handle_cast(:returned, s), do: {:noreply, written(count(%{s | removed: false}))}
  def handle_cast(_, %{removed: true} = s), do: {:noreply, s}
  # With no `since`, a timer that is still to come says nothing.
  def handle_cast(:removed, s),
    do: {:noreply, written(%{s | removed: true, since: nil, shown: false})}

  def handle_cast(:cut, %{since: nil} = s), do: {:noreply, count(s)}
  def handle_cast(:cut, s), do: {:noreply, s}

  def handle_cast(:hello, s) do
    now = %{s | since: nil, shown: false}
    # The table before the event: who reads on the event finds what it says.
    if s.shown do
      written(now)
      s.o.notify.({:heard, s.since})
    end

    {:noreply, now}
  end

  @impl true
  def handle_call(:read, _from, s) do
    {state, since} = shown(s)
    age = since && s.o.clock.() - since
    {:reply, {:ok, %{host: s.o.host, state: state, since: since, age: age, told: s.o.told}}, s}
  end

  @impl true
  def handle_info({:unheard, n}, %{count: n, since: since} = s) when since != nil do
    s = written(%{s | shown: true})
    s.o.notify.({:unheard, since})
    {:noreply, s}
  end

  def handle_info({:notice, n}, %{count: n, since: since} = s) when since != nil do
    s.o.notify.({:notice, since})
    {:noreply, s}
  end

  def handle_info(_, s), do: {:noreply, s}
end
