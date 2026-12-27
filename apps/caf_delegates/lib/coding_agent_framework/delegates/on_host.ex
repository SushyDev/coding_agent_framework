defmodule CodingAgentFramework.Delegates.OnHost do
  @moduledoc """
  What a delegate's start on another host asks for (F-891, unit 7f), beside the checks that every start
  has: whether the host takes one now, which of the start's options can go there, and one cap over all
  hosts. `Delegates` calls it. It starts no process and calls none, apart from the functions it was given.

  `open/2` takes those, a map of three functions, or nil for an instance with no nodes:

    * `host:`, `fun.(name)`, what is known of a host now: `{:ok, t:host/0}`, or a refusal or an unknown,
      which the start is then answered. It runs in `Delegates`' own process, so it must be short;
    * `base:`, `fun.(project)`, the full id of the commit a new branch begins at: `{:ok, commit}`, or a
      refusal or an unknown. It may fetch, so it runs in the caller's process, and has a bound of its own;
    * `asked:`, `fun.(host)`, told after a start was stored. It must only send.
  """

  alias CodingAgentFramework.HostSeats
  alias CodingAgentFramework.Mailbox.Transport.Waiter
  alias CodingAgentFramework.Sessions.Orders

  @typedoc """
  A host as it is now: its `cap`, or nil when its config gives none; the accounts it is lent, and those of
  them that its own check read as `logged_in`; why a person holds it, or nil; whether it has quiet hours,
  with the time they end in ms, or nil when that is not known; and what each launch there begins with.
  """
  @type host :: %{
          cap: pos_integer | nil,
          lend: [String.t()],
          logged_in: [String.t()],
          held: String.t() | nil,
          quiet: nil | {:until, integer | nil},
          permission_mode: String.t(),
          viewer: {pos_integer, pos_integer}
        }

  @type t :: %{db: HostSeats.db(), host: fun, base: fun, asked: fun} | nil

  @doc "The hosts' side of `Delegates`, with its tables in the store file at `path`."
  @spec open(map | nil, String.t()) :: {:ok, t} | {:refused, term}
  def open(nil, _path), do: {:ok, nil}

  def open(%{host: _, base: _, asked: _} = given, path),
    do: with({:ok, db} <- HostSeats.open(path), do: {:ok, Map.put(given, :db, db)})

  @doc """
  The host `name`, when it takes a start now. Refused: `{:no_node, name}`, `{:no_cap, name}`,
  `{:host_held, name, why}` until a person releases it, and `{:host_quiet, name, until}`.

      iex> alias CodingAgentFramework.Delegates.OnHost
      iex> OnHost.host(nil, "mac")
      {:refused, {:no_node, "mac"}}
      iex> night = %{cap: 2, held: nil, quiet: {:until, 1_796_000_000_000}}
      iex> OnHost.host(%{host: fn "mac" -> {:ok, night} end}, "mac")
      {:refused, {:host_quiet, "mac", 1_796_000_000_000}}
  """
  @spec host(t, term) :: {:ok, host} | {:refused, term} | {:unknown, term}
  def host(nil, name), do: {:refused, {:no_node, name}}

  def host(%{host: read}, name) do
    case read.(name) do
      {:ok, %{cap: nil}} -> {:refused, {:no_cap, name}}
      {:ok, %{held: why}} when why != nil -> {:refused, {:host_held, name, why}}
      {:ok, %{quiet: {:until, at}}} -> {:refused, {:host_quiet, name, at}}
      other -> other
    end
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
    there = if on_host, do: HostSeats.holding(db, parent), else: []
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
  Stores a start on the host `start.host` (`HostSeats.ask/3`), which waits there for its order. `here` is
  as in `fits/5`, and `taken?` answers whether an agent of this host has a name.

  A second start of the same delegate, by the same parent on the same host, answers the first one with
  `already: true`, so a caller may retry after an unknown answer.
  """
  @spec ask(t, map, [HostSeats.holder()], (String.t() -> boolean), integer) ::
          {:ok, map} | {:refused, term}
  def ask(
        %{db: db} = on_host,
        %{host: host, name: name, parent: parent} = start,
        here,
        taken?,
        cap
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

    case HostSeats.ask(db, ask, opts) do
      {:ok, row} ->
        on_host.asked.(host)
        own = Map.take(start, [:name, :host, :account, :brief_uuid])
        {:ok, Map.merge(own, %{start_id: row.id, session_id: nil})}

      {:refused, {:taken, ^host}} = refused ->
        case HostSeats.newest(db, host, name) do
          %{parent: ^parent, id: id} ->
            {:ok, %{name: name, host: host, start_id: id, already: true}}

          %{} ->
            {:refused, {:other_parent, name}}

          nil ->
            refused
        end

      refused ->
        refused
    end
  end
end
