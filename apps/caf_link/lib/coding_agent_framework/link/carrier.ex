defmodule CodingAgentFramework.Link.Carrier do
  @moduledoc """
  Keeps one ssh open from the instance to a host's node, and dials again when it ends
  (`model/tla/Carrier.tla`). The host opens no port, and `CodingAgentFramework.Link` does not
  learn what ssh is: `CodingAgentFramework.Link.Dial` is the carrier that it is given.

      {:ok, carrier} = Link.Carrier.start_link(link: link, host: host, nc: "/run/bin/nc",
        socket: "/var/lib/caf/link/node.sock", reaper: reaper, notify: notify)

  `nc:` is the full path of the netcat of LibreSSL in the host's profile, never the bare name: other
  netcats take `-N` for something else, or know no `-U`.

  Options, beside those: `connect:`, ssh's own bound on a connection, in s (5); `keepalive:`,
  `{every, times}`, the s between two of ssh's questions and how many may go without an answer
  (`{3, 2}`), so a host that falls silent is a cut after about 9 s; `hello:`, the ms from the
  start of a dial to the hello (10,000); `last_word:`, the ms ssh gets to end by itself after a
  line that is no message, which may be its own last word (1,000); `again:`, `{first, most}`, the
  ms before the next dial (`{500, 30_000}`). The wait doubles with each dial that gets no hello,
  and only a hello sets it back. `timer:`, `fun.(message, ms)`, sends this process `message` after `ms`.

  **Events**, by `notify:`: `{:hello, n}` and `{:cut, n, reason, wait}`, `n` the dial's number and
  `wait` the ms until the next one. `CodingAgentFramework.Link.Dial` names the reasons. After `:removed`
  there is no next one, and `wait` is nil: a person removed the host. A start for such a host dials once,
  and no ssh goes out, since the link is asked first. `again/1` says that the host is back.

  A stop ends the ssh.
  """

  use GenServer

  alias CodingAgentFramework.Link.Dial

  @defaults [
    connect: 5,
    keepalive: {3, 2},
    hello: 10_000,
    last_word: 1_000,
    again: {500, 30_000},
    notify: &__MODULE__.quiet/1
  ]
  @call 5_000

  @doc "Starts it and dials."
  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc """
  `%{dial: :dialing | :joined | :waiting | :removed, dials: n, cuts: n, last: reason}`. `cuts` counts
  the connections that ended after their hello, and `last` is why the last dial ended, or nil.
  """
  @spec status(GenServer.server()) :: {:ok, map} | {:refused, term} | {:unknown, term}
  def status(carrier) do
    GenServer.call(carrier, :status, @call)
  catch
    :exit, {:noproc, _} -> {:refused, :no_carrier}
    :exit, {:timeout, _} -> {:unknown, {:timeout, @call}}
    :exit, {reason, _} -> {:unknown, {:exit, reason}}
  end

  @doc """
  The host that was removed is back, so it dials at once. For any other host it changes nothing. Answers
  `:ok` without waiting.
  """
  @spec again(GenServer.server()) :: :ok
  def again(carrier), do: GenServer.cast(carrier, :again)

  @doc false
  def quiet(_), do: :ok

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    o =
      @defaults
      |> Keyword.merge(timer: &Process.send_after(self(), &1, &2))
      |> Keyword.merge(opts)

    o = Map.new(o)
    {first, _} = o.again
    s = %{o: o, dial: :waiting, pid: nil, wait: first, dials: 0, cuts: 0, last: nil, back: false}
    {:ok, s, {:continue, :dial}}
  end

  @impl true
  def handle_continue(:dial, s), do: {:noreply, dial(s)}

  defp dial(s) do
    {:ok, pid} = s.o |> Map.drop([:again, :notify, :timer]) |> Dial.start_link()
    %{s | dial: :dialing, pid: pid, dials: s.dials + 1}
  end

  @impl true
  def handle_call(:status, _from, s),
    do: {:reply, {:ok, Map.take(s, [:dial, :dials, :cuts, :last])}, s}

  @impl true
  def handle_cast(:again, %{dial: :removed} = s), do: {:noreply, dial(s)}
  # The end of a dial that the removal let go may still be on its way here.
  def handle_cast(:again, s), do: {:noreply, %{s | back: true}}

  @impl true
  def handle_info({:dial, n}, %{dial: :waiting, dials: n} = s), do: {:noreply, dial(s)}

  def handle_info({:hello, pid}, %{pid: pid} = s) do
    s.o.notify.({:hello, s.dials})
    {first, _} = s.o.again
    {:noreply, %{s | dial: :joined, wait: first}}
  end

  def handle_info({:EXIT, pid, reason}, %{pid: pid} = s) do
    reason = with {:shutdown, reason} <- reason, do: reason
    {_, most} = s.o.again
    cuts = if s.dial == :joined, do: s.cuts + 1, else: s.cuts
    s = %{s | pid: nil, cuts: cuts, last: reason}

    if reason == :removed and not s.back do
      s.o.notify.({:cut, s.dials, reason, nil})
      {:noreply, %{s | dial: :removed}}
    else
      s.o.timer.({:dial, s.dials}, s.wait)
      s.o.notify.({:cut, s.dials, reason, s.wait})
      {:noreply, %{s | dial: :waiting, wait: min(s.wait * 2, most), back: false}}
    end
  end

  def handle_info(_, s), do: {:noreply, s}

  @impl true
  def terminate(_, %{pid: nil}), do: :ok

  def terminate(_, %{pid: pid}) do
    GenServer.stop(pid, :shutdown, @call)
  catch
    # It ended by itself meanwhile.
    :exit, _ -> :ok
  end
end
