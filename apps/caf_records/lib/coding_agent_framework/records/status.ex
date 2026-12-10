defmodule CodingAgentFramework.Records.Status do
  @moduledoc """
  A feature's status table (`docs/design.md`, "Records"; `Records.tla`'s `TEdges`). A pure
  module: the default table, caf's feature table, and the check of an app's own table.

  A table has its `states`, its `finals` (states no edge leaves; possibly none), the state a
  `create` writes, its `edges`, and its `events`. Each edge is `{from, to, how}`: `how` is
  `:event` (taken by an event or by hand) or `:hand` (by hand only), and `to` is a state or
  `:left`, the state the feature left for `from`. A move into a state with a `:left` edge keeps
  the state it left (`blocked_from`). `events` names the state each event moves a feature to:
  a delegate's start by its role (`research`, `builder`, `reviewer`) and a proof linked
  (`proves`).

  In the default table, an event takes only the edges work takes forward, and back to
  `development` when a builder starts again; `blocked` goes back only to the state it was
  blocked from; `landed` is final; `dropped` is left only by hand, to `triage`.

      iex> alias CodingAgentFramework.Records.Status
      iex> Status.allowed?("triage", "research", nil, "event")
      true
      iex> Status.allowed?("triage", "blocked", nil, "event")
      false
      iex> Status.allowed?("blocked", "review", "test", "main")
      false
      iex> Status.moves("blocked", "test", "operator")
      ["test", "dropped"]
      iex> {:ok, t} = Status.new(%{states: ~w(open done), finals: [], create: "open",
      ...>   edges: [{"open", "done", :hand}, {"done", "open", :hand}]})
      iex> Status.moves(t, "done", nil, "main")
      ["open"]
      iex> Status.new(%{states: ~w(open done), finals: ["done"], create: "open",
      ...>   edges: [{"done", "open", :hand}]})
      {:refused, {:bad, {:final_edge, {"done", "open"}}}}
  """

  @type t :: %{
          states: [String.t()],
          finals: [String.t()],
          create: String.t(),
          edges: [{String.t(), String.t() | :left, :event | :hand}],
          events: %{String.t() => String.t()}
        }

  @active ~w(triage research development review test landing)

  @forward [
    {"triage", "research"},
    {"triage", "development"},
    {"research", "development"},
    {"development", "review"},
    {"development", "test"},
    {"review", "test"},
    {"test", "landing"},
    {"landing", "landed"}
  ]
  @again [{"review", "development"}, {"test", "development"}, {"landing", "development"}]

  @default %{
    states: @active ++ ~w(landed blocked dropped),
    finals: ~w(landed),
    create: "triage",
    edges:
      for({from, to} <- @forward ++ @again, do: {from, to, :event}) ++
        [{"research", "triage", :hand}, {"development", "research", :hand}] ++
        for(s <- @active, do: {s, "blocked", :hand}) ++
        [{"blocked", :left, :hand}] ++
        for(s <- @active ++ ["blocked"], do: {s, "dropped", :hand}) ++
        [{"dropped", "triage", :hand}],
    events: %{
      "research" => "research",
      "builder" => "development",
      "reviewer" => "review",
      "proves" => "test"
    }
  }

  @doc "caf's feature table: what `Records` uses when the app gives no table."
  @spec default() :: t
  def default, do: @default

  @doc """
  Checks an app's table: `{:ok, table}`, or `{:refused, {:bad, why}}`. `nil` is the default.
  `why` is `:table` (out of shape), `{:unknown_state, state}` (a final, an edge's end or an
  event's state the table does not list), `{:final_edge, {from, to}}` (an edge out of a final
  state), `{:create, state}` (a create state not in the table) or `{:edge, edge}`.
  """
  @spec new(map | nil) :: {:ok, t} | {:refused, {:bad, term}}
  def new(nil), do: {:ok, @default}

  def new(%{states: [_ | _] = states, finals: finals, create: create, edges: edges} = table)
      when is_list(finals) and is_list(edges) do
    events = Map.get(table, :events, %{})
    known = MapSet.new(states)
    unknown = fn s -> not MapSet.member?(known, s) end

    cond do
      not Enum.all?(states, &(is_binary(&1) and &1 != "")) or not is_map(events) ->
        {:refused, {:bad, :table}}

      bad = Enum.find(finals, unknown) ->
        {:refused, {:bad, {:unknown_state, bad}}}

      unknown.(create) ->
        {:refused, {:bad, {:create, create}}}

      bad = Enum.find(edges, &(not edge?(&1))) ->
        {:refused, {:bad, {:edge, bad}}}

      bad = Enum.find_value(edges, &unknown_end(&1, unknown)) ->
        {:refused, {:bad, {:unknown_state, bad}}}

      bad = Enum.find_value(edges, &final_edge(&1, finals)) ->
        {:refused, {:bad, {:final_edge, bad}}}

      bad = Enum.find(Map.values(events), unknown) ->
        {:refused, {:bad, {:unknown_state, bad}}}

      true ->
        {:ok, %{states: states, finals: finals, create: create, edges: edges, events: events}}
    end
  end

  def new(_table), do: {:refused, {:bad, :table}}

  defp edge?({from, to, how}) when how in [:event, :hand],
    do: is_binary(from) and (is_binary(to) or to == :left) and from != to

  defp edge?(_edge), do: false

  defp final_edge({from, to, _}, finals), do: if(Enum.member?(finals, from), do: {from, to})

  defp unknown_end({from, to, _}, unknown) do
    cond do
      unknown.(from) -> from
      to != :left and unknown.(to) -> to
      true -> nil
    end
  end

  @doc "Every state of the default table, in the order work goes through them."
  @spec all() :: [String.t()]
  def all, do: all(@default)

  @doc "Every state of `table`, in its order."
  @spec all(t) :: [String.t()]
  def all(table), do: table.states

  @doc "The movers: `operator` and `main` by hand, `event` (F-431) and `records` (the part)."
  @spec movers() :: [String.t()]
  def movers, do: ~w(operator main event records)

  @doc """
  Whether a move into `to` keeps the state it left (`blocked_from`): `to` has an edge back to
  it.
  """
  @spec keeps_left?(t, String.t()) :: boolean
  def keeps_left?(table, to), do: Enum.any?(table.edges, &match?({^to, :left, _}, &1))

  @doc "As `allowed?/5` on the default table."
  @spec allowed?(String.t(), String.t(), String.t() | nil, String.t()) :: boolean
  def allowed?(from, to, blocked_from, mover),
    do: allowed?(@default, from, to, blocked_from, mover)

  @doc """
  Whether `mover` may move a feature from `from` to `to` along `table`; `blocked_from` is the
  state it left for a blocking state (nil otherwise). `operator` and `main` take any edge,
  `event` only the edges marked `:event`.
  """
  @spec allowed?(t, String.t(), String.t(), String.t() | nil, String.t()) :: boolean
  def allowed?(table, from, to, blocked_from, mover) do
    hows =
      case mover do
        m when m in ~w(operator main) -> [:event, :hand]
        "event" -> [:event]
        _ -> []
      end

    Enum.any?(table.edges, fn {f, t, how} ->
      f == from and how in hows and to == if(t == :left, do: blocked_from, else: t)
    end)
  end

  @doc "As `moves/4` on the default table."
  @spec moves(String.t(), String.t() | nil, String.t()) :: [String.t()]
  def moves(from, blocked_from, mover), do: moves(@default, from, blocked_from, mover)

  @doc "The states `mover` may move a feature to from `from`, in the table's order."
  @spec moves(t, String.t(), String.t() | nil, String.t()) :: [String.t()]
  def moves(table, from, blocked_from, mover),
    do: Enum.filter(table.states, &allowed?(table, from, &1, blocked_from, mover))
end
