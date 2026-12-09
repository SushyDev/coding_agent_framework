defmodule CodingAgentFramework.TurnCosts.Fold do
  @moduledoc """
  The pure fold of a transcript's turns into cost rows (F-487): `Transcripts.Fold` hands it
  each line it reads, as an event, and `take/1` gives the rows of the messages read since the
  last take, which `CodingAgentFramework.TurnCosts.write/5` writes in the transaction that
  saves the transcript's fold.

  Each file is a stream: the session's own file (`nil`) and each subagent's own file (by its
  agent id). A stream keeps its chain, the uuid of the prompt that began the turns since, and
  its cause, and the last message it read, so a message whose lines a read cut in two is one
  row with the usage of its last line read.

  The causes of the session's own file, read from the chain's prompt: the session's first
  prompt is `start`, a prompt with a `[delivery <uuid>]` marker is `message` with that uuid, a
  `[wake <uuid>]` is `wake`, and any other is `operator`. A first prompt's `cause_id` is its
  marker's uuid, when it has one. Turns read before any prompt of a fold that began at a cut
  are `unknown`, with no chain. Every turn of a subagent's file is `subagent`, its `cause_id`
  the parent's `Agent` call. A tool's result, a task's notification and a text queued into a
  running turn continue the chain.

      iex> alias CodingAgentFramework.TurnCosts.Fold
      iex> costs = Fold.new() |> Fold.prompt(nil, "u1", "Review it. [delivery d-1]")
      iex> usage = %{input: 10, output: 2, cache_read: 0, cache_write: 0}
      iex> costs = Fold.message(costs, nil, %{id: "m1", at: 5, model: "x", usage: usage,
      ...>   calls: [{"tu-1", "Read"}]})
      iex> {%{rows: [row]}, _} = Fold.take(costs)
      iex> {row.cause_kind, row.cause_id, row.chain, row.tools}
      {"start", "d-1", "u1", ["Read"]}
  """

  # A subagent's stream is dropped, its oldest first, past this many; the session's own never is.
  @kept_streams 50
  @delivery ~r/\[delivery ([^\]\s]+)\]/
  @wake ~r/\[wake ([^\]\s]+)\]/
  @zero %{input: 0, output: 0, cache_read: 0, cache_write: 0}

  @type key :: String.t() | nil
  @type t :: %{streams: map, rows: map, results: map, seq: non_neg_integer}

  @doc "A fold that has read nothing."
  @spec new() :: t
  def new, do: %{streams: %{}, rows: %{}, results: %{}, seq: 0}

  @doc """
  Marks stream `key` as read from a cut, as a bounded first read takes a file's last part: the
  rows of what it reads until `uncut/2` are `partial`, and its first prompt is not known to be
  the session's first.
  """
  @spec cut(t, key) :: t
  def cut(costs, key), do: update(costs, key, &%{&1 | cut: true, prompted: true})

  @doc "Ends the cut `cut/2` began: what the stream reads after it is read whole."
  @spec uncut(t, key) :: t
  def uncut(costs, key), do: update(costs, key, &%{&1 | cut: false})

  @doc "Forgets stream `key`, a file read again from its start; the rows it gave stay given."
  @spec forget(t, key) :: t
  def forget(costs, key), do: %{costs | streams: Map.delete(costs.streams, key)}

  @doc """
  A prompt line of stream `key`, with its `uuid` and its text: it begins a new chain. In a
  subagent's file the cause stays `subagent`.
  """
  @spec prompt(t, key, String.t() | nil, String.t()) :: t
  def prompt(costs, nil, uuid, text) do
    update(costs, nil, fn s ->
      {kind, id} = cause(text, s.prompted)
      %{s | chain: uuid, kind: kind, cause: id, prompted: true}
    end)
  end

  def prompt(costs, agent, uuid, _text),
    do: update(costs, agent, &%{&1 | chain: uuid, prompted: true})

  defp cause(text, prompted) do
    marker =
      case {Regex.run(@delivery, text), Regex.run(@wake, text)} do
        {[_, uuid], _} -> {"message", uuid}
        {nil, [_, uuid]} -> {"wake", uuid}
        {nil, nil} -> {"operator", nil}
      end

    if prompted, do: marker, else: {"start", elem(marker, 1)}
  end

  @doc """
  An assistant line of stream `key`: its API message's `id`, `at` (ms), `model`, `usage` (the
  message's usage so far: `input`, `output`, `cache_read`, `cache_write`; nil keeps the last) and `calls`, its
  `tool_use` blocks as `{id, name}`. `cause` is a subagent's parent call, for a subagent's file.
  A line of the stream's last message replaces its usage and adds its calls.
  """
  @spec message(t, key, map) :: t
  def message(costs, key, %{id: id} = line) do
    costs = update(costs, key, & &1)
    s = costs.streams[key]

    row =
      case s.last do
        %{message_id: ^id} = last ->
          known = MapSet.new(last.calls, &elem(&1, 0))
          calls = last.calls ++ Enum.reject(line.calls, &MapSet.member?(known, elem(&1, 0)))

          %{
            last
            | calls: calls,
              tools: Enum.map(calls, &elem(&1, 1)),
              model: line.model || last.model,
              partial: last.partial or s.cut,
              cause_id: if(key, do: line[:cause] || last.cause_id, else: last.cause_id)
          }
          |> Map.merge(line.usage || %{})

        _ ->
          Map.merge(
            %{
              message_id: id,
              at: line.at,
              model: line.model,
              subagent: key,
              chain: s.chain,
              cause_kind: if(key, do: "subagent", else: s.kind),
              cause_id: if(key, do: line[:cause], else: s.cause),
              calls: line.calls,
              tools: Enum.map(line.calls, &elem(&1, 1)),
              partial: s.cut
            },
            Map.merge(@zero, line.usage || %{})
          )
      end

    costs = put_in(costs, [:streams, key, :last], row)
    %{costs | rows: Map.put(costs.rows, id, row)}
  end

  @doc """
  The results read, each `{tool_use_id, bytes}`: the byte size of the result's `content` as
  the line holds it, JSON-encoded.
  """
  @spec results(t, [{String.t(), non_neg_integer}]) :: t
  def results(costs, []), do: costs
  def results(costs, results), do: %{costs | results: Map.merge(costs.results, Map.new(results))}

  @doc """
  The rows and results read since the last take, and the fold without them: what the reader
  writes with its fold, in one transaction.
  """
  @spec take(t) :: {%{rows: [map], results: [{String.t(), non_neg_integer}]}, t}
  def take(costs) do
    rows = costs.rows |> Map.values() |> Enum.sort_by(&{&1.at || 0, &1.message_id})
    {%{rows: rows, results: Enum.sort(costs.results)}, %{costs | rows: %{}, results: %{}}}
  end

  @doc "Whether the fold holds rows or results not yet taken."
  @spec pending?(t) :: boolean
  def pending?(costs), do: costs.rows != %{} or costs.results != %{}

  defp update(costs, key, fun) do
    seq = costs.seq + 1
    s = Map.get(costs.streams, key, stream(key))
    streams = Map.put(costs.streams, key, %{fun.(s) | seq: seq})
    %{costs | streams: bounded(streams, key), seq: seq}
  end

  defp stream(nil),
    do: %{chain: nil, kind: "unknown", cause: nil, prompted: false, cut: false, last: nil, seq: 0}

  defp stream(_agent), do: %{stream(nil) | kind: "subagent"}

  defp bounded(streams, key) when map_size(streams) > @kept_streams + 1 do
    {oldest, _} =
      streams
      |> Map.drop([nil, key])
      |> Enum.min_by(fn {_, s} -> s.seq end)

    Map.delete(streams, oldest)
  end

  defp bounded(streams, _key), do: streams
end
