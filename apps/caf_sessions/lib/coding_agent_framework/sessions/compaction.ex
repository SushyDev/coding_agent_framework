defmodule CodingAgentFramework.Sessions.Compaction do
  @moduledoc """
  An agent's compaction while it runs (F-884; `docs/design.md`, "An agent's compaction while it
  runs"; `model/tla/Compaction.tla`): what the agent row's `compacting` column keeps of it, and
  what a reader says of it. A pure module, so `Sessions`, which writes the column, and the reads
  that show it judge one shape by one rule.

  An interactive session's field is a map with string keys, as JSON gives it back: `state`
  (`"running"` or `"unknown"`), `since` (wall-clock ms), `why` and `start`, the row's
  `started_at` when it was read, so a later start never shows it. A headless session's is kept
  by `Stream` in its own row, with the same keys but `start`: a resume clears it.

      iex> alias CodingAgentFramework.Sessions.Compaction
      iex> screen = {:ok, %{state: :running, compacting: %{elapsed_s: 3}}}
      iex> {:write, field} = Compaction.seen(nil, screen, 7, 10_000)
      iex> row = %{status: "running", role: "parent", started_at: 7, compacting: JSON.encode!(field)}
      iex> Compaction.of(row)
      %{state: :running, since: 7_000, trigger: nil, why: nil}
      iex> {:write, field} = Compaction.seen(field, {:refused, :no_pane}, 7, 15_000)
      iex> Compaction.of(%{row | compacting: JSON.encode!(field)})
      %{state: :unknown, since: 7_000, trigger: nil, why: "unread"}
      iex> Compaction.seen(field, {:ok, %{state: :idle, box: :empty}}, 7, 20_000)
      {:write, nil}
  """

  alias CodingAgentFramework.Sessions.Agents

  # How far a read's time less the spinner's clock may be from the kept `since` and still be the
  # same compaction's: the clock's whole seconds, and the time a read takes to be written.
  @drift 10_000

  @typedoc """
  A compaction as a reader shows it. `:unknown` is one that ran and whose end nothing read:
  `why` is `"restart"` (nothing was read since the tree came up), `"unread"` (the last read
  failed) or `"retrying"` (a retry line is drawn in the spinner's place). `trigger` is nil while
  it runs, since nothing says it then.
  """
  @type t :: %{
          state: :running | :unknown,
          since: integer,
          trigger: String.t() | nil,
          why: String.t() | nil
        }

  @doc """
  What an agent's `row` says of its compaction (`Compaction.tla`'s Shown), or nil: an interactive
  session's from the row itself, a headless one's from `stream`, its `Stream` row, whose
  `compacting` is the fold's map or its column's text. Nil for a row that does not run and for a
  field of another start.

      iex> row = %{status: "running", role: "delegate", started_at: 7, compacting: nil}
      iex> stream = %{compacting: ~s({"state":"running","since":5,"why":null})}
      iex> CodingAgentFramework.Sessions.Compaction.of(row, stream)
      %{state: :running, since: 5, trigger: nil, why: nil}
      iex> CodingAgentFramework.Sessions.Compaction.of(%{row | status: "stopped"}, stream)
      nil
  """
  @spec of(map | nil, map | nil) :: t | nil
  def of(row, stream \\ nil)

  def of(%{status: "running"} = row, stream) do
    if Agents.headless?(row),
      do: shown(stream[:compacting]),
      else: row |> field() |> shown()
  end

  def of(_row, _stream), do: nil

  @doc "The field of the row's own start in its `compacting` column, or nil."
  @spec field(map) :: map | nil
  def field(%{started_at: start, compacting: text}) when is_binary(text) do
    case JSON.decode(text) do
      {:ok, %{"start" => ^start} = field} -> field
      _ -> nil
    end
  end

  def field(_row), do: nil

  defp shown(%{state: state, since: since} = c) when is_integer(since),
    do: %{state: state, since: since, trigger: nil, why: c[:why]}

  defp shown(%{"state" => state, "since" => since} = field)
       when state in ["running", "unknown"] and is_integer(since) do
    state = if state == "running", do: :running, else: :unknown
    %{state: state, since: since, trigger: nil, why: field["why"]}
  end

  defp shown(text) when is_binary(text) do
    case JSON.decode(text) do
      {:ok, %{} = field} -> shown(field)
      _ -> nil
    end
  end

  defp shown(_none), do: nil

  @doc """
  What a look's `answer` makes of the row's own `field` (`Compaction.tla`'s Apply), for a row of
  start `start` read at `now` (wall-clock ms): `{:write, field}`, `{:write, nil}`, or `:same`
  when nothing changes.

  The spinner of a compaction makes it running. Its `since` is `now` less the spinner's clock,
  and the field's own is kept while the two agree within #{@drift} ms: further apart, it is another
  compaction, whose start no look read. A retry line names no compaction, so it makes a running
  one unknown and starts none. Any other screen ends it. An answer that is no screen (`Inlet`'s
  refusals and unknowns) makes a running one unknown, and never ends one.
  """
  @spec seen(map | nil, term, integer, integer) :: {:write, map | nil} | :same
  def seen(field, {:ok, %{compacting: %{elapsed_s: elapsed}}}, start, now) do
    clock = elapsed && now - elapsed * 1000
    changed(field, %{"state" => "running", "since" => since(field, clock, now), "start" => start})
  end

  def seen(field, {:ok, %{retrying: true}}, _start, _now), do: unknown(field, "retrying")
  def seen(nil, {:ok, _screen}, _start, _now), do: :same
  def seen(_field, {:ok, _screen}, _start, _now), do: {:write, nil}
  def seen(field, _failed, _start, _now), do: unknown(field, "unread")

  defp since(nil, clock, now), do: clock || now
  defp since(%{"since" => since}, nil, _now), do: since

  defp since(%{"since" => since}, clock, _now),
    do: if(abs(clock - since) <= @drift, do: since, else: clock)

  defp changed(field, seen) do
    seen = Map.put(seen, "why", nil)
    if field == seen, do: :same, else: {:write, seen}
  end

  defp unknown(%{"state" => "running"} = field, why),
    do: {:write, %{field | "state" => "unknown", "why" => why}}

  defp unknown(_field, _why), do: :same

  @doc """
  A row's own field after a restart of the tree (`Compaction.tla`'s Up): a running one is unknown
  until a look of this life reads the pane. Nil when nothing changes.
  """
  @spec after_restart(map | nil) :: map | nil
  def after_restart(field) do
    case unknown(field, "restart") do
      {:write, field} -> field
      :same -> nil
    end
  end
end
