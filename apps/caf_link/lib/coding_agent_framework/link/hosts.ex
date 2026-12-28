defmodule CodingAgentFramework.Link.Hosts do
  @moduledoc """
  Runs one `CodingAgentFramework.Link.Host` for each host with a node, and keeps the failures of one
  away from the others and from the tree it is in.

      {:ok, links} = Link.Hosts.start_link(hosts: [[host: "mac", link: link, carrier: carrier]],
        restarts: %{max_restarts: 3, max_seconds: 5}, notify: notify)
      {:ok, link} = Link.Hosts.part(links, "mac", :link)

  A host whose parts end more often than `restarts:` allows stays down, and so does one that could
  not start, such as one whose store does not open. No supervisor counts that end (`:temporary`).
  It is in sight: `read/1` says since when and what ended last, one line is logged, and `notify:`
  gets `{host, :ended}`. It starts again when `start/3` asks for it, never by itself. What was
  written for it is in the store.

  `notify:` also gets `{host, {part, :started}}` for each start of a part, a restart too: the part before it may
  have ended between a commit and its cue.

  **An end is named by its `at`** (`model/tla/HostDown.tla`), the wall clock's ms, or one more than
  the host's last end when the clock says no later. So two ends of a host never have one name while
  this process runs, also when they come in the same millisecond or the clock was set back.

  The hosts start after `init/1` has returned, one after the other, so the tree never waits for
  one. A start waits at most for a busy store, as long as `Link` says.

  **What ended last** is `{part, name}`: the name of the crash's reason, with none of what it holds,
  since a reason can have a message's text (`Store.Hushed.tag/1`). It is `{:group, name}` when the
  host's supervisor itself was ended, and `:not_known` when no word of it came. The end of the
  supervisor can be read before those of its parts, so it takes theirs first, and waits at most a
  second for each.

  Options, beside those: `hosts:`, the options of each `Link.Host`; and `clock:`, a function that
  answers the wall clock's ms.
  """

  use GenServer, shutdown: 30_000

  require Logger

  alias CodingAgentFramework.Link
  alias CodingAgentFramework.Store.Hushed

  @call 5_000
  # Under this process's own `shutdown`.
  @stop 25_000
  # How long it waits for the next end of a part whose supervisor has ended. A call has 5 s.
  @last_end 1_000

  @type last :: {:heard | :link | :reads | :carrier | :group, atom} | :not_known
  @type state :: :starting | :running | {:ended, last, at :: integer}

  @doc "Starts it. The hosts follow."
  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc "Each host's state, by name."
  @spec read(GenServer.server()) ::
          {:ok, %{String.t() => state}} | {:refused, term} | {:unknown, term}
  def read(hosts), do: call(hosts, :read)

  @doc """
  The process that is a host's `:heard`, `:link`, `:reads` or `:carrier` now. It may end at any time, and
  another takes its place. So ask at each use and never keep it. When the answer is a refusal, or
  the process is gone, ask again at the next cue.
  """
  @spec part(GenServer.server(), String.t(), :heard | :link | :reads | :carrier) ::
          {:ok, pid} | {:refused, :unknown_host | state} | {:unknown, term}
  def part(hosts, host, part), do: call(hosts, {:part, host, part})

  @doc """
  Starts a host that ended, with a new budget. `at` says which end, as `read/1` has it. It is refused
  with `:unknown_host`, `:running` or `:starting`, and with `{:ended, last, at}`, the end it is at
  now, when that is another one or when it could not start.
  """
  @spec start(GenServer.server(), String.t(), integer) ::
          :ok | {:refused, :unknown_host | state} | {:unknown, term}
  def start(hosts, host, at), do: call(hosts, {:start, host, at})

  defp call(hosts, request) do
    GenServer.call(hosts, request, @call)
  catch
    :exit, {:noproc, _} -> {:refused, :no_links}
    :exit, {:timeout, _} -> {:unknown, {:timeout, @call}}
    :exit, {reason, _} -> {:unknown, {:exit, Hushed.tag(reason)}}
  end

  @impl true
  def init(opts) do
    # So a stop runs `terminate/2`, which waits for the hosts' ends.
    Process.flag(:trap_exit, true)
    {:ok, sup} = DynamicSupervisor.start_link(strategy: :one_for_one)
    groups = Map.new(opts[:hosts], &{&1[:host], %{opts: &1, state: :starting, mon: nil}})

    s = %{
      sup: sup,
      groups:
        Map.new(groups, fn {host, g} ->
          {host, Map.merge(g, %{parts: %{}, last: nil, at: 0})}
        end),
      restarts: Keyword.get(opts, :restarts, %{max_restarts: 3, max_seconds: 5}),
      notify: Keyword.get(opts, :notify, fn _ -> :ok end),
      clock: Keyword.get(opts, :clock, fn -> System.os_time(:millisecond) end),
      mons: %{}
    }

    {:ok, s, {:continue, :start}}
  end

  @impl true
  def handle_continue(:start, s) do
    send(self(), {:start, Enum.sort(Map.keys(s.groups))})
    {:noreply, s}
  end

  @impl true
  def handle_call(:read, _from, s),
    do: {:reply, {:ok, Map.new(s.groups, fn {host, g} -> {host, g.state} end)}, s}

  def handle_call({:part, host, part}, _from, s) do
    answer =
      case s.groups[host] do
        nil -> {:refused, :unknown_host}
        %{state: :running, parts: %{^part => pid}} -> {:ok, pid}
        # Its last process ended, and the next has not started.
        %{state: :running} -> {:refused, :starting}
        %{state: state} -> {:refused, state}
      end

    {:reply, answer, s}
  end

  def handle_call({:start, host, at}, _from, s) do
    case s.groups[host] do
      nil ->
        {:reply, {:refused, :unknown_host}, s}

      %{state: {:ended, _, ^at}} ->
        s = start_group(s, host)
        state = s.groups[host].state
        {:reply, if(state == :running, do: :ok, else: {:refused, state}), s}

      %{state: state} ->
        {:reply, {:refused, state}, s}
    end
  end

  @impl true
  # One at a time, so a call is answered between two of them.
  def handle_info({:start, []}, s), do: {:noreply, s}

  def handle_info({:start, [host | rest]}, s) do
    send(self(), {:start, rest})
    {:noreply, start_group(s, host)}
  end

  def handle_info({:part, host, part, pid}, s) do
    mon = Process.monitor(pid)
    s = put_in(s.groups[host].parts[part], pid)
    s.notify.({host, {part, :started}})
    {:noreply, put_in(s.mons[mon], {host, part, pid})}
  end

  def handle_info({:DOWN, mon, :process, _, reason}, s) do
    case Map.pop(s.mons, mon) do
      {{host, :group}, mons} ->
        {:noreply, group_down(%{s | mons: mons}, host, reason)}

      {{host, part, pid}, mons} ->
        {:noreply, part_down(%{s | mons: mons}, host, part, pid, reason)}

      {nil, _} ->
        {:noreply, s}
    end
  end

  def handle_info({:EXIT, sup, reason}, %{sup: sup} = s), do: {:stop, reason, s}
  def handle_info(_, s), do: {:noreply, s}

  defp start_group(s, host) do
    me = self()

    opts =
      Keyword.merge(s.groups[host].opts,
        restarts: s.restarts,
        started: &send(me, {:part, host, &1, &2})
      )

    child = Supervisor.child_spec({Link.Host, opts}, restart: :temporary)
    s = update_in(s.groups[host], &%{&1 | parts: %{}, last: nil})

    case DynamicSupervisor.start_child(s.sup, child) do
      {:ok, pid} ->
        # A group that is gone by now gives a `:DOWN` too, with `:noproc`.
        s = put_in(s.mons[Process.monitor(pid)], {host, :group})
        s = put_in(s.groups[host].state, :running)
        s.notify.({host, :running})
        s

      {:error, {:shutdown, {:failed_to_start_child, part, reason}}} ->
        ended(s, host, {part, name(reason)}, "it could not start")

      {:error, reason} ->
        ended(s, host, {:group, name(reason)}, "it could not start")
    end
  end

  # A part that the group's supervisor stopped says nothing of why, nor does one that was gone
  # before it was watched.
  defp part_down(s, host, part, pid, reason) do
    s =
      update_in(s.groups[host].parts, fn parts ->
        if parts[part] == pid, do: Map.delete(parts, part), else: parts
      end)

    case reason do
      quiet when quiet in [:shutdown, :noproc] -> s
      {:shutdown, _} -> s
      reason -> put_in(s.groups[host].last, {part, name(reason)})
    end
  end

  # A supervisor that spent its budget ends with `:shutdown`, whatever its part ended with.
  defp group_down(s, host, reason) when reason in [:shutdown, :noproc] do
    s = last_ends(s, host)
    %{max_restarts: n, max_seconds: seconds} = s.restarts
    last = s.groups[host].last || :not_known
    ended(s, host, last, "its parts ended more than #{n} times in #{seconds} s")
  end

  defp group_down(s, host, reason), do: ended(s, host, {:group, name(reason)}, "it was ended")

  # The parts ended before their supervisor did. But no order holds between the messages of two
  # processes, so the supervisor's end can be read before theirs, and one of theirs has the reason
  # (F-928). They are on their way: it takes each in the order they came, and stops at the first
  # that does not come in time.
  defp last_ends(s, host) do
    parts = for {mon, {^host, _part, _pid} = part} <- s.mons, into: %{}, do: {mon, part}

    receive do
      {:DOWN, mon, :process, pid, reason} when is_map_key(parts, mon) ->
        {^host, part, ^pid} = parts[mon]

        last_ends(
          part_down(update_in(s.mons, &Map.delete(&1, mon)), host, part, pid, reason),
          host
        )
    after
      if(parts == %{}, do: 0, else: @last_end) -> s
    end
  end

  defp ended(s, host, last, what) do
    Logger.error(
      "link: #{host} is down: #{what}; last: #{said(last)}. It stays down until it is started."
    )

    at = max(s.clock.(), s.groups[host].at + 1)
    s = update_in(s.groups[host], &%{&1 | state: {:ended, last, at}, at: at})
    s.notify.({host, :ended})
    s
  end

  defp said(:not_known), do: "not known"
  defp said({part, name}), do: "#{part}, #{inspect(name)}"

  # A crash's reason has its stack behind it.
  defp name({reason, stack}) when is_list(stack), do: Hushed.tag(reason)
  defp name(reason), do: Hushed.tag(reason)

  @impl true
  def format_status(status), do: Link.Wire.hide(status)

  @impl true
  def terminate(_, s) do
    DynamicSupervisor.stop(s.sup, :shutdown, @stop)
  catch
    # It ended by itself, or it is killed with this process, to which it is linked.
    :exit, _ -> :ok
  end
end
