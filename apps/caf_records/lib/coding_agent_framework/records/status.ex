defmodule CodingAgentFramework.Records.Status do
  @moduledoc """
  A feature's statuses and the transition table (`docs/design.md`, "Records"; `Records.tla`'s
  `Edges` and `EventEdges`). A pure module: the one place the table is written in code.

  A move by hand (`operator`, `main`) takes any edge; an event (`event`) only the edges work
  takes forward, and back to `development` when a builder starts again. `blocked` goes back only
  to the status it was blocked from; `landed` is final; `dropped` is left only by hand, to
  `triage`.

      iex> alias CodingAgentFramework.Records.Status
      iex> Status.allowed?("triage", "research", nil, "event")
      true
      iex> Status.allowed?("triage", "blocked", nil, "event")
      false
      iex> Status.allowed?("blocked", "review", "test", "main")
      false
      iex> Status.moves("blocked", "test", "operator")
      ["test", "dropped"]
  """

  @active ~w(triage research development review test landing)
  @statuses @active ++ ~w(landed blocked dropped)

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
  @back [{"research", "triage"}, {"development", "research"} | @again]
  @hold for(s <- @active, do: {s, "blocked"})
  @drop for(s <- @active ++ ["blocked"], do: {s, "dropped"}) ++ [{"dropped", "triage"}]

  @edges @forward ++ @back ++ @hold ++ @drop
  @event_edges @forward ++ @again

  @doc "Every status, in the order work goes through them."
  @spec all() :: [String.t()]
  def all, do: @statuses

  @doc "The movers: `operator` and `main` by hand, `event` (F-431) and `records` (the part)."
  @spec movers() :: [String.t()]
  def movers, do: ~w(operator main event records)

  @doc """
  Whether `mover` may move a feature from `from` to `to`; `blocked_from` is the status a
  blocked feature was blocked from (nil otherwise).
  """
  @spec allowed?(String.t(), String.t(), String.t() | nil, String.t()) :: boolean
  def allowed?("blocked", to, blocked_from, mover) when mover in ~w(operator main),
    do: to in [blocked_from, "dropped"]

  def allowed?(from, to, _blocked_from, mover) when mover in ~w(operator main),
    do: {from, to} in @edges

  def allowed?(from, to, _blocked_from, "event"), do: {from, to} in @event_edges
  def allowed?(_from, _to, _blocked_from, _mover), do: false

  @doc "The statuses `mover` may move a feature to from `from`, in the table's order."
  @spec moves(String.t(), String.t() | nil, String.t()) :: [String.t()]
  def moves(from, blocked_from, mover),
    do: Enum.filter(@statuses, &allowed?(from, &1, blocked_from, mover))
end
