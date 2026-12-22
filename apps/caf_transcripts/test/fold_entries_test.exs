defmodule CodingAgentFramework.FoldEntriesTest do
  @moduledoc """
  `Fold.entries/2` against the fold before F-772, kept here as the reference: it marked the
  calls each line ended by mapping over every entry before it, so its cost grew with the square
  of the lines. The answers must be the same over generated lines.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias CodingAgentFramework.Transcripts.Fold

  property "the same answers as the reference, over calls opened, ended, ended twice and early" do
    check all(
            lines <- list_of(line(), max_length: 40),
            limit <- integer(1..40),
            open <- member_of([%{}, %{"tu-3" => %{name: "Read", started_at: 1_000}}]),
            tail <- member_of(["", ~s({"type":"user")])
          ) do
      bytes = Enum.map_join(lines, &(&1 <> "\n")) <> tail
      opts = [limit: limit, open: open, at: 7]
      assert Fold.entries(bytes, opts) == reference(bytes, opts)
    end
  end

  # The fold before F-772, as it was but for reading each line through `Fold.line_entries/4`.
  defp reference(bytes, opts) do
    acc = %{
      entries: [],
      count: 0,
      used: 0,
      open: Keyword.get(opts, :open, %{}),
      queue: Keyword.get(opts, :queue, []),
      limit: Keyword.fetch!(opts, :limit),
      at: Keyword.get(opts, :at, 0),
      agent: Keyword.get(opts, :agent)
    }

    acc = reference_lines(acc, bytes)
    %{entries: Enum.reverse(acc.entries), used: acc.used, open: acc.open, queue: acc.queue}
  end

  defp reference_lines(acc, bytes) do
    case :binary.split(bytes, "\n") do
      [_partial] ->
        acc

      [line, rest] ->
        base = %{at: nil, uuid: nil, offset: acc.at + acc.used, agent: acc.agent}
        boundary = Enum.find(acc.entries, &(&1[:subtype] == "compact_boundary"))
        ctx = %{open: acc.open, queue: acc.queue, agent: acc.agent, boundary: boundary}
        find = fn id -> Enum.find(acc.entries, &(Fold.call_id(&1) == id)) end

        %{new: new, open: open, ended: ended, queue: queue} =
          Fold.line_entries(line, base, ctx, find)

        if acc.count > 0 and acc.count + length(new) > acc.limit do
          acc
        else
          entries = Enum.map(acc.entries, &Map.get(ended, Fold.call_id(&1), &1))

          acc = %{
            acc
            | entries: Enum.reverse(new, entries),
              count: acc.count + length(new),
              used: acc.used + byte_size(line) + 1,
              open: open,
              queue: queue
          }

          if acc.count >= acc.limit, do: acc, else: reference_lines(acc, rest)
        end
    end
  end

  # Few ids, so a call is often opened twice, ended twice, or ended before it opens.
  defp id, do: member_of(["tu-1", "tu-2", "tu-3"])

  defp at, do: map(integer(0..9), &"2026-12-22T00:00:0#{&1}Z")

  defp line do
    one_of([
      map({list_of(id(), min_length: 1, max_length: 3), at(), boolean()}, fn {ids, at, text?} ->
        uses = Enum.map(ids, &%{type: "tool_use", id: &1, name: "Bash", input: %{command: &1}})
        texts = if text?, do: [%{type: "text", text: "Looking."}], else: []
        encode(%{type: "assistant", uuid: "a", timestamp: at, message: %{content: texts ++ uses}})
      end),
      map({list_of(id(), min_length: 1, max_length: 3), at(), boolean()}, fn {ids, at, error?} ->
        results =
          Enum.map(
            ids,
            &%{type: "tool_result", tool_use_id: &1, content: "out", is_error: error?}
          )

        encode(%{type: "user", uuid: "u", timestamp: at, message: %{content: results}})
      end),
      map(at(), &encode(%{type: "user", uuid: "p", timestamp: &1, message: %{content: "Go."}})),
      map(at(), fn at ->
        meta = %{trigger: "auto", preTokens: 9}

        encode(%{
          type: "system",
          subtype: "compact_boundary",
          timestamp: at,
          compactMetadata: meta
        })
      end),
      constant(
        encode(%{type: "user", isCompactSummary: true, message: %{content: "1. Before."}})
      ),
      constant("{not json")
    ])
  end

  defp encode(map), do: JSON.encode!(map)
end
