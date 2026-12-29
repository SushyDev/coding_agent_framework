defmodule CodingAgentFramework.Delegates.OnHost do
  @moduledoc """
  What a delegate's start on another host asks for (F-891, unit 7f), beside the checks that every start
  has: whether the host takes one now, which of the start's options can go there, and one cap over all
  hosts. `Delegates` calls it. It starts no process and calls none, apart from the functions it was given.

  `open/3` takes those, a map of three functions, or nil for an instance with no nodes:

    * `host:`, `fun.(name)`, what is known of a host now: `{:ok, t:host/0}`, or a refusal or an unknown,
      which the start is then answered. It runs in `Delegates`' own process, so it must be short;
    * `base:`, `fun.(project)`, the full id of the commit a new branch begins at: `{:ok, commit}`, or a
      refusal or an unknown. It may fetch, so it runs in the caller's process, and has a bound of its own;
    * `asked:`, `fun.(host)`, told after a start was stored. It must only send.

  `notify` takes the cue `host_agents:<host>` once a start here or there changed what a host's row says of a
  name (`tell/2`), always after the commit.
  """

  alias CodingAgentFramework.Delegates.{HostIdle, HostReports}
  alias CodingAgentFramework.HostSeats
  alias CodingAgentFramework.Mailbox.Transport.Waiter
  alias CodingAgentFramework.Sessions.Orders
  alias CodingAgentFramework.Store

  @typedoc """
  A host as it is now: its `cap`, or nil when its config gives none; the accounts it is lent, and those of
  them that its own check read as `logged_in`; why it is `closed` to new work, or nil: a person holds it, it has
  quiet hours until a time in ms or without an end, or neither could be read; and what each launch there
  begins with.
  """
  @type host :: %{
          cap: pos_integer | nil,
          lend: [String.t()],
          logged_in: [String.t()],
          closed: nil | {:held, term} | {:quiet, integer | nil} | {:unknown, term},
          permission_mode: String.t(),
          viewer: {pos_integer, pos_integer}
        }

  @type t :: %{db: HostSeats.db(), host: fun, base: fun, asked: fun, notify: fun} | nil

  @doc "The hosts' side of `Delegates`, with its tables in the store file at `path`, and `Delegates`' `notify`."
  @spec open(map | nil, String.t(), (map -> any)) :: {:ok, t} | {:refused, term}
  def open(nil, _path, _notify), do: {:ok, nil}

  def open(%{host: _, base: _, asked: _} = given, path, notify) do
    with {:ok, db} <- HostReports.open(path),
         do: {:ok, Map.merge(given, %{db: db, notify: notify})}
  end

  @doc """
  Cues the newest row that a host has for `name`, if any, for who shows it. Call it after the commit that
  changed the row: a cue before it would be read too early, and none would follow (`TrackerCue.tla`).
  """
  @spec tell(t, String.t()) :: :ok
  def tell(nil, _name), do: :ok

  def tell(%{db: db, notify: notify}, name) do
    for host <- List.wrap(HostSeats.last_host(db, name)),
        do: notify.(%{topic: "host_agents:#{host}", ids: [name]})

    :ok
  end

  @doc """
  One cue with no ids for each host that has a row, for the start of `Delegates`: the one before it may have
  died after a commit and before its `tell/2` (`TrackerCue.tla`'s Started).
  """
  @spec started(t) :: :ok
  def started(nil), do: :ok

  def started(%{db: db, notify: notify}),
    do: Enum.each(HostSeats.hosts(db), &notify.(%{topic: "host_agents:#{&1}"}))

  @doc """
  The host `name`, when it takes agents. Refused: `{:no_node, name}` and `{:no_cap, name}`. A host that is
  `closed` now takes a start all the same: it waits there, and `ask/6` says why.

      iex> alias CodingAgentFramework.Delegates.OnHost
      iex> OnHost.host(nil, "mac")
      {:refused, {:no_node, "mac"}}
      iex> OnHost.host(%{host: fn "mac" -> {:ok, %{cap: nil, closed: nil}} end}, "mac")
      {:refused, {:no_cap, "mac"}}
      iex> night = %{cap: 2, closed: {:quiet, 1_796_000_000_000}}
      iex> OnHost.host(%{host: fn "mac" -> {:ok, night} end}, "mac")
      {:ok, night}
  """
  @spec host(t, term) :: {:ok, host} | {:refused, term} | {:unknown, term}
  def host(nil, name), do: {:refused, {:no_node, name}}

  def host(%{host: read}, name) do
    with {:ok, %{cap: nil}} <- read.(name), do: {:refused, {:no_cap, name}}
  end

  @doc """
  Whether `account` is logged in on the host `name`, as its own check read it: the `usable:` of
  `Usage.pick/4`.
  """
  @spec logged_in(host, String.t(), String.t()) :: :ok | {:refused, {:not_logged_in, String.t()}}
  def logged_in(host, name, account),
    do: if(account in host.logged_in, do: :ok, else: {:refused, {:not_logged_in, name}})

  @doc """
  The launch variables of a start's checked options. An order carries nothing else of them, so any other
  option is refused by its name: it would be lost without a word.

      iex> alias CodingAgentFramework.Delegates.OnHost
      iex> OnHost.variables(%{env: %{"CAF_DB_PREFIX" => "unit_1"}})
      {:ok, %{"CAF_DB_PREFIX" => "unit_1"}}
      iex> OnHost.variables(%{env: %{"APP_MODE" => "review"}})
      {:refused, {:bad_option, :env, {:not_on_a_host, "APP_MODE"}}}
      iex> OnHost.variables(%{add_dirs: ["/a"]})
      {:refused, {:bad_option, :add_dirs, :not_on_a_host}}
  """
  @spec variables(map) :: {:ok, map} | {:refused, {:bad_option, atom, term}}
  def variables(options) do
    {env, others} = Map.pop(options, :env, %{})

    case {Enum.sort(Map.keys(others)), Enum.sort(Map.keys(env) -- Orders.variables())} do
      {[], []} -> {:ok, env}
      {[option | _], _} -> {:refused, {:bad_option, option, :not_on_a_host}}
      {[], [name | _]} -> {:refused, {:bad_option, :env, {:not_on_a_host, name}}}
    end
  end

  @doc """
  Whether `name` may start on this host under `parent`: no host has it, and with `here`, its parent's
  agents on this host as `{name, why}`, the start's own among them, the hosts' agents fit in the `cap`.
  """
  @spec fits(t, HostSeats.db(), {String.t(), String.t()}, [HostSeats.holder()], integer) ::
          :ok | {:refused, term}
  def fits(on_host, db, {name, parent}, here, cap) do
    there = if on_host, do: finished(HostSeats.holding(db, parent), db), else: []
    host = on_host && HostSeats.taken_by(db, name)
    holders = Enum.uniq_by(here ++ there, &elem(&1, 0))

    # The start's own name is in the count. The refusal names the others, so a parent sees which
    # delegate to stop or wait for.
    cond do
      host != nil ->
        {:refused, {:taken, host}}

      length(holders) <= cap ->
        :ok

      true ->
        others = for {n, why} <- holders, n != name, do: %{name: n, why: why}
        {:refused, {:cap, cap, others}}
    end
  end

  @doc """
  The same in the transaction that writes the row of a start on this host, where it also makes the name
  one of here (`HostSeats.here/2`).
  """
  @spec claim(t, HostSeats.db(), {String.t(), String.t()}, [HostSeats.holder()], integer) ::
          :ok | {:refused, term}
  def claim(nil, _db, _who, _here, _cap), do: :ok

  def claim(on_host, db, {name, _parent} = who, here, cap),
    do: with(:ok <- fits(on_host, db, who, here, cap), do: HostSeats.here(db, name))

  @doc """
  A resume of `name` on this host, before anything of it is stored: as a start here does, it makes the name
  one of here, and it is refused `{:taken, host}` while a host has it.
  """
  @spec resumes(t, HostSeats.db(), String.t()) :: :ok | {:refused, {:taken, String.t()}}
  def resumes(nil, _db, _name), do: :ok

  def resumes(on_host, db, name) do
    with :ok <- Store.transaction(db, fn -> HostSeats.here(db, name) end),
         do: tell(on_host, name)
  end

  @doc """
  The start that `host` has for `name` already: `{:ok, start}` with `already: true` for the same parent, a
  refusal for another one, or `:new`. A caller may ask again after an unknown answer, at a time when a new
  start would be refused. So this is looked at before anything that changes with time.
  """
  @spec already(t, term, String.t(), String.t()) ::
          :new | {:ok, map} | {:refused, {:other_parent, String.t()}}
  def already(nil, _host, _name, _parent), do: :new

  def already(%{db: db}, host, name, parent) do
    if HostSeats.taken_by(db, name) == host do
      case HostSeats.newest(db, host, name) do
        %{parent: ^parent, id: id} ->
          uuid = HostSeats.first(db, id)["uuid"]
          {:ok, %{name: name, host: host, start_id: id, brief_uuid: uuid, already: true}}

        %{} ->
          {:refused, {:other_parent, name}}
      end
    else
      :new
    end
  end

  @doc """
  Stores a start on the host `start.host` (`HostSeats.ask/3`), which waits there for its order. `here` is
  as in `fits/5`, and `taken?` answers whether an agent of this host has a name. `clear`, a function of no
  arguments, ends the messages that an earlier agent of the name never took. It runs once
  `HostSeats.may/3` has passed, and before its first message is stored. A start that is refused after it, for
  its branch or an option, has ended them too, which harms nothing: that agent is over. A repeated start is
  `already/4`'s, asked before this.

  The answer has `waits:`, the reason, for a host that is `closed` now. The start goes on by itself once the
  host is open.
  """
  @spec ask(t, map, [HostSeats.holder()], (String.t() -> boolean), integer, (-> :ok
                                                                                | {:refused, term})) ::
          {:ok, map} | {:refused, term}
  def ask(
        %{db: db} = on_host,
        %{host: host, name: name} = start,
        here,
        taken?,
        cap,
        clear
      ) do
    {columns, rows} = start.viewer

    work = %{
      "account" => start.account,
      "model" => start.model,
      "effort" => start.effort,
      "meta" => start.meta,
      "permission_mode" => start.permission_mode,
      "viewer" => [columns, rows],
      "variables" => start.variables,
      # A mark that the brief quotes must not settle another message, as here.
      "first" => %{"uuid" => start.brief_uuid, "text" => Waiter.quoted(start.brief)}
    }

    ask = Map.take(start, [:project, :branch, :host, :base, :parent])
    ask = Map.merge(ask, %{agent: name, work: work})
    # `ask/3` adds the new start to the count by itself.
    held = List.keydelete(here, name, 0)
    opts = [cap: cap, taken: fn _db, n -> taken?.(n) end, holding: fn _db, _parent -> held end]

    with :ok <- HostSeats.may(db, ask, opts),
         :ok <- clear.(),
         {:ok, row} <- HostSeats.ask(db, ask, opts) do
      on_host.asked.(host)
      tell(on_host, name)
      own = Map.take(start, [:name, :host, :account, :brief_uuid])
      own = if start.closed, do: Map.put(own, :waits, start.closed), else: own
      {:ok, Map.merge(own, %{start_id: row.id, session_id: nil})}
    else
      {:refused, {:cap, cap, holders}} -> {:refused, {:cap, cap, named(holders, db)}}
      refused -> refused
    end
  end

  # A finished one holds its place until its end is told, so its parent sees which to stop.
  defp finished(holders, db) do
    done = MapSet.new(HostIdle.finished(db), & &1.agent)
    for {name, why} <- holders, do: {name, if(name in done, do: :finished, else: why)}
  end

  defp named(holders, db) do
    for {name, why} <- finished(Enum.map(holders, &{&1.name, &1.why}), db),
        do: %{name: name, why: why}
  end
end
