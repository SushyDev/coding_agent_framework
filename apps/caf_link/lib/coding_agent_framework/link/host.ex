defmodule CodingAgentFramework.Link.Host do
  @moduledoc """
  What the instance runs for one other host: whether it is heard (`CodingAgentFramework.Link.Heard`),
  its side of the link (`CodingAgentFramework.Link`) and the ssh that carries it
  (`CodingAgentFramework.Link.Carrier`). One supervisor for each host, which the instance's tree
  starts, so two hosts share nothing.

      {:ok, mac} = Link.Host.start_link(host: "mac", notify: notify,
        link: [path: path, commit: c, apply: apply, lost: lost],
        carrier: [host: host, nc: nc, socket: socket, reaper: reaper])
      {:ok, [1]} = Link.write(Link.Host.part(mac, :link), orders)

  The three start again together (`:one_for_all`). `Heard` and `Link` each know what the other
  missed, and a new `Link` has no carrier until one dials for it. The rows are in the store, so
  nothing is lost.

  Options: `host:`, its name; `link:` and `carrier:`, those of the two modules, less what is set
  here; `heard:`, those of `Heard` (none by default); and `notify:`, which gets `{part, event}` for
  each event of `:heard`, `:link` and `:carrier`.
  """

  use Supervisor

  alias CodingAgentFramework.Link
  alias CodingAgentFramework.Link.{Carrier, Heard}

  @doc "Starts the three for one host."
  @spec start_link(keyword) :: Supervisor.on_start()
  def start_link(opts), do: Supervisor.start_link(__MODULE__, opts)

  @doc "The process that is `:heard`, `:link` or `:carrier` now, or nil while it starts again."
  @spec part(Supervisor.supervisor(), :heard | :link | :carrier) :: pid | nil
  def part(sup, part) do
    Enum.find_value(Supervisor.which_children(sup), fn {id, pid, _, _} ->
      if id == part and is_pid(pid), do: pid
    end)
  end

  @impl true
  def init(opts) do
    # Each finds the one before it here: a child that starts can't ask its supervisor. The table is
    # the supervisor's, so it lives through a restart of all three.
    now = :ets.new(__MODULE__, [:public])
    opts = Keyword.merge([heard: [], notify: fn _ -> :ok end], opts)

    children =
      for part <- [:heard, :link, :carrier],
          do: %{id: part, start: {__MODULE__, :start_part, [part, now, opts]}}

    Supervisor.init(children, strategy: :one_for_all)
  end

  @doc false
  def start_part(part, now, opts) do
    {module, given} = part(part, now, opts[:host], opts[:notify])

    with {:ok, pid} <- module.start_link(Keyword.merge(opts[part], given)) do
      :ets.insert(now, {part, pid})
      {:ok, pid}
    end
  end

  defp part(:heard, _now, host, notify), do: {Heard, host: host, notify: &notify.({:heard, &1})}

  defp part(:link, now, host, notify) do
    heard = :ets.lookup_element(now, :heard, 2)

    told = fn event ->
      Heard.event(heard, event)
      notify.({:link, event})
    end

    {Link, host: host, notify: told}
  end

  # `host:` is the carrier's own option here: the `CodingAgentFramework.Host` that ssh goes to.
  defp part(:carrier, now, _host, notify),
    do: {Carrier, link: :ets.lookup_element(now, :link, 2), notify: &notify.({:carrier, &1})}
end
