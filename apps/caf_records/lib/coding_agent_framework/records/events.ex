defmodule CodingAgentFramework.Records.Events do
  @moduledoc """
  The starts of delegates that move a feature (F-431; `docs/design.md`, "Records";
  `Records.tla`'s `Event`): a reader of `Delegates`' rows and of the agent rows `Sessions`
  keeps, both read only. `CodingAgentFramework.Records` writes what it reads.

  A start is a row of `delegates`, one per start of a delegate, keyed `start:<host>:<id>`. It
  started once its row is past the call of `Sessions` (`running`, `resuming`, `going_on`,
  `finished` or `failed`); a `refused` row never started, and a `waiting` or `starting` row is
  pending until it settles. The feature it works on and its role are two keys of the `meta` its
  agent row keeps, which the app's start gives: `feature` (a key, a prefixed key or an alias)
  and `role` (`research`, `builder` or `reviewer`). A start without both is not tied to a
  feature and moves nothing. Never a branch's name or a brief's text (Principle 6).

      iex> alias CodingAgentFramework.Records.Events
      iex> Events.tie(%{"feature" => "FEAT-3", "role" => "builder"})
      {:ok, "FEAT-3", "development"}
      iex> Events.tie(%{"feature" => "FEAT-3"})
      :untied
  """

  alias CodingAgentFramework.Delegates.Table, as: DelegatesTable
  alias CodingAgentFramework.Sessions.Agents
  alias CodingAgentFramework.Sessions.Table, as: SessionsTable
  alias CodingAgentFramework.Store

  # Each role to the status its start moves a feature to (`Records.tla`'s `EventEdges`).
  @roles %{"research" => "research", "builder" => "development", "reviewer" => "review"}
  @started ~w(running resuming going_on finished failed)
  @pending ~w(waiting starting)
  @batch 200

  @typedoc "What the reader reads: the file of `Delegates`' and `Sessions`' tables, and the host."
  @type t :: %{delegates: Store.db(), sessions: Store.db(), host: String.t()}

  @typedoc """
  A start read: its `source` key, the delegate's row `id` and `name`, and what it is: `:started`
  with the agent row's `meta`, `:pending`, or `:never` (refused).
  """
  @type start :: %{source: String.t(), id: integer, name: String.t(), state: atom, meta: map}

  @doc "Opens the reader on the file at `path`, `host`'s rows."
  @spec open(String.t(), String.t()) :: {:ok, t} | {:refused, term}
  def open(path, host) do
    with {:ok, delegates} <- DelegatesTable.open_read(path),
         {:ok, sessions} <- SessionsTable.open_read(path),
         do: {:ok, %{delegates: delegates, sessions: sessions, host: host}}
  end

  @doc "The most rows one read takes past the place."
  @spec batch() :: pos_integer
  def batch, do: @batch

  @doc "The roles a start's `meta` may name."
  @spec roles() :: [String.t()]
  def roles, do: Map.keys(@roles)

  @doc """
  The feature a start's `meta` ties it to and the status its role moves it to, or `:untied`.
  """
  @spec tie(map) :: {:ok, String.t(), String.t()} | :untied
  def tie(%{"feature" => key, "role" => role}) when is_binary(key) and is_map_key(@roles, role),
    do: {:ok, key, @roles[role]}

  def tie(_meta), do: :untied

  @doc "The newest row's id, or 0: where a first read starts, so no older start moves anything."
  @spec ends(t) :: non_neg_integer
  def ends(src) do
    [[id]] =
      Store.query(src.delegates, "SELECT MAX(id) FROM delegates WHERE host = ?1", [src.host])

    id || 0
  end

  @doc """
  The starts in the rows past `place` (at most `batch/0`) and in the rows `pending` names, and
  the new place: the newest id read.
  """
  @spec read(t, non_neg_integer, [integer]) :: {[start], non_neg_integer}
  def read(src, place, pending) do
    rows =
      Store.query(
        src.delegates,
        "SELECT id, name, status FROM delegates WHERE host = ?1 AND id > ?2 ORDER BY id LIMIT ?3",
        [src.host, place, @batch]
      )

    again = for id <- pending, row = DelegatesTable.get(src.delegates, id), do: row
    new = for [id, name, status] <- rows, do: %{id: id, name: name, status: status}
    place = Enum.reduce(new, place, &max(&1.id, &2))
    {Enum.map(again ++ new, &start(src, &1)), place}
  end

  @doc "The source key of start `id` on `host`, and the id back from one."
  @spec source(String.t(), integer) :: String.t()
  def source(host, id), do: "start:#{host}:#{id}"

  @spec id(String.t()) :: integer
  def id(source), do: source |> String.split(":") |> List.last() |> String.to_integer()

  defp start(src, row) do
    state =
      cond do
        row.status in @started -> :started
        row.status in @pending -> :pending
        true -> :never
      end

    meta =
      if state == :started,
        do: Agents.meta(SessionsTable.get(src.sessions, src.host, row.name) || %{}),
        else: %{}

    %{source: source(src.host, row.id), id: row.id, name: row.name, state: state, meta: meta}
  end
end
