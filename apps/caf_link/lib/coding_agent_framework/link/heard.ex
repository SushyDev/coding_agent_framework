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

  @impl true
  def init(opts) do
    defaults = [
      told: :state,
      after: 15_000,
      notify: fn _ -> :ok end,
      clock: fn -> System.os_time(:millisecond) end,
      timer: &Process.send_after(self(), &1, &2)
    ]

    o = defaults |> Keyword.merge(opts) |> Map.new()
    _ = Map.fetch!(o, :host)
    {:ok, count(%{o: o, since: nil, shown: false, removed: false, count: 0})}
  end

  # `count` numbers the times without a word, so a timer of an earlier one says nothing.
  defp count(s) do
    s = %{s | since: s.o.clock.(), count: s.count + 1}
    s.o.timer.({:unheard, s.count}, s.o.after)
    with {:notice, ms} <- s.o.told, do: s.o.timer.({:notice, s.count}, max(ms, s.o.after))
    s
  end

  @impl true
  def handle_cast(:returned, s), do: {:noreply, count(%{s | removed: false})}
  def handle_cast(_, %{removed: true} = s), do: {:noreply, s}
  # With no `since`, a timer that is still to come says nothing.
  def handle_cast(:removed, s), do: {:noreply, %{s | removed: true, since: nil, shown: false}}
  def handle_cast(:cut, %{since: nil} = s), do: {:noreply, count(s)}
  def handle_cast(:cut, s), do: {:noreply, s}

  def handle_cast(:hello, s) do
    if s.shown, do: s.o.notify.({:heard, s.since})
    {:noreply, %{s | since: nil, shown: false}}
  end

  @impl true
  def handle_call(:read, _from, s) do
    {state, since} =
      cond do
        s.removed -> {:removed, nil}
        s.shown -> {:unheard, s.since}
        true -> {:heard, nil}
      end

    age = since && s.o.clock.() - since
    {:reply, {:ok, %{host: s.o.host, state: state, since: since, age: age, told: s.o.told}}, s}
  end

  @impl true
  def handle_info({:unheard, n}, %{count: n, since: since} = s) when since != nil do
    s.o.notify.({:unheard, since})
    {:noreply, %{s | shown: true}}
  end

  def handle_info({:notice, n}, %{count: n, since: since} = s) when since != nil do
    s.o.notify.({:notice, since})
    {:noreply, s}
  end

  def handle_info(_, s), do: {:noreply, s}
end
