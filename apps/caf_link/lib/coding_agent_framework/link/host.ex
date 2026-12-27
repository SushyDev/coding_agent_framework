defmodule CodingAgentFramework.Link.Host do
  @moduledoc """
  What the instance runs for one other host: whether it is heard (`CodingAgentFramework.Link.Heard`),
  its side of the link (`CodingAgentFramework.Link`), the questions over it
  (`CodingAgentFramework.Link.Reads`) and the ssh that carries it (`CodingAgentFramework.Link.Carrier`).
  `CodingAgentFramework.Link.Hosts` starts one for each host.

      {:ok, _} = Link.Host.start_link(host: "mac", notify: notify, started: started,
        link: [path: path, commit: c, apply: apply, lost: lost],
        carrier: [host: host, nc: nc, socket: socket, reaper: reaper])

  The four start again together (`:one_for_all`). `Heard` and `Link` each know what the other
  missed, and a new `Link` has no carrier until one dials for it. The rows are in the store, so
  nothing is lost.

  Options: `host:`, its name; `link:` and `carrier:`, those of the two modules, less what is set
  here; `heard:` and `reads:`, those of `Heard` and `Reads` (none by default); `restarts:`, the budget, `%{max_restarts: 3,
  max_seconds: 5}` by default; `notify:`, which gets `{part, event}` for each event of `:heard`,
  `:link` and `:carrier`; and `started:`, `fun.(part, pid)`, told of each start of a part.
  """

  use Supervisor

  alias CodingAgentFramework.Link
  alias CodingAgentFramework.Link.{Carrier, Heard, Reads}

  @defaults [
    heard: [],
    reads: [],
    restarts: %{max_restarts: 3, max_seconds: 5},
    notify: &__MODULE__.quiet/1,
    started: &__MODULE__.quiet/2
  ]
  # Each part gets 5 s to stop, one after the other.
  @stop 20_000

  @doc "The child of one host, its id with the host's name in it."
  @spec child_spec(keyword) :: Supervisor.child_spec()
  def child_spec(opts) do
    %{
      id: {__MODULE__, Keyword.fetch!(opts, :host)},
      start: {__MODULE__, :start_link, [opts]},
      type: :supervisor,
      shutdown: @stop
    }
  end

  @doc "Starts the four for one host."
  @spec start_link(keyword) :: Supervisor.on_start()
  def start_link(opts), do: Supervisor.start_link(__MODULE__, Keyword.merge(@defaults, opts))

  @doc false
  def quiet(_, _ \\ nil), do: :ok

  @impl true
  def init(opts) do
    # Each finds the one before it here: a child that starts can't ask its supervisor. The
    # supervisor runs each start itself, so only it writes, and the table outlives the four.
    now = :ets.new(__MODULE__, [:protected])

    # The reads come before the carrier, so the first hello names what they answer.
    children =
      for part <- [:heard, :link, :reads, :carrier],
          do: %{id: part, start: {__MODULE__, :start_part, [part, now, opts]}}

    %{max_restarts: n, max_seconds: s} = opts[:restarts]
    Supervisor.init(children, strategy: :one_for_all, max_restarts: n, max_seconds: s)
  end

  @doc false
  def start_part(part, now, opts) do
    {module, given} = part(part, now, opts[:host], opts[:notify])

    with {:ok, pid} <- module.start_link(Keyword.merge(opts[part], given)) do
      :ets.insert(now, {part, pid})
      opts[:started].(part, pid)
      {:ok, pid}
    end
  end

  defp part(:heard, _now, host, notify), do: {Heard, host: host, notify: &notify.({:heard, &1})}

  defp part(:link, now, host, notify) do
    heard = :ets.lookup_element(now, :heard, 2)

    told = fn event ->
      Heard.event(heard, event)
      # The carrier starts after this one, and asks the link itself then.
      if event == :returned,
        do: for({:carrier, pid} <- :ets.lookup(now, :carrier), do: Carrier.again(pid))

      notify.({:link, event})
    end

    {Link, host: host, notify: told}
  end

  defp part(:reads, now, _host, _notify), do: {Reads, link: :ets.lookup_element(now, :link, 2)}

  # `host:` is the carrier's own option here: the `CodingAgentFramework.Host` that ssh goes to.
  defp part(:carrier, now, _host, notify),
    do: {Carrier, link: :ets.lookup_element(now, :link, 2), notify: &notify.({:carrier, &1})}
end
