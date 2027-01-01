defmodule CodingAgentFramework.Sessions.Share do
  @moduledoc """
  The prompt that asks whether a main session may leave an account at its weekly share (F-1089;
  `model/tla/Share.tla`), as the row's `share_ask` column keeps it. A pure module, so the healer
  (`CodingAgentFramework.Limits`), `Sessions`, which writes the column, and `Prompts`, which shows
  the prompt, read one shape.

  The column is a map, as JSON, of an account to its entry, so a main that comes back to an
  account in the same week finds its answer there. An entry has:

  - `until`: the account's weekly reset, Unix seconds: with the account, the crossing asked about;
  - `to`: the account the main would go to, the only one a yes agrees to;
  - `used`: the percent of the weekly allowance used when it was asked;
  - `opened_at`: wall-clock ms;
  - `step`: `ask` (the prompt is open), `yes` (answered "move", and not begun), `stay` (answered
    "stay": not asked again in that window), `done` (the yes was taken) or `stays` (it was taken,
    and the main could not move; `why` says it);
  - `by`: who answered.

  The entry of the account the main runs on is the one that counts (`entry/1`). Its prompt shows
  (`shown/1`) while the main runs, no move of it is under way and no usage limit holds it: the
  limit's own prompt may offer a move, and a person never sees two (`OnePrompt`).

      iex> alias CodingAgentFramework.Sessions.Share
      iex> e = %{"until" => 9, "to" => "spare", "used" => 91.0, "opened_at" => 5, "step" => "ask"}
      iex> row = %{kind: "main", status: "running", move: nil, usage_limit: nil, account: "work",
      ...>   share_ask: Share.put(%{share_ask: nil}, "work", e)}
      iex> Share.shown(row) == e
      true
      iex> Share.shown(%{row | usage_limit: ~s({"until":7,"step":"look"})})
      nil
      iex> {Share.shown(%{row | account: "spare"}), Share.shown(%{row | move: "draining"})}
      {nil, nil}
      iex> {:ok, yes} = Share.answer(row, {"work", 9}, "move", "sam")
      iex> {yes["step"], yes["by"]}
      {"yes", "sam"}
      iex> Share.answer(row, {"work", 10}, "move", "sam")
      {:refused, :settled}
      iex> Share.answer(row, {"work", 9}, "spare", "sam")
      {:refused, {:bad, :choice}}
  """

  alias CodingAgentFramework.Sessions.Agents

  @steps %{"move" => "yes", "stay" => "stay"}

  @doc "Every entry of the row, by account."
  @spec of(map) :: %{String.t() => map}
  def of(row) do
    with text when is_binary(text) <- Map.get(row, :share_ask),
         {:ok, %{} = entries} <- JSON.decode(text) do
      entries
    else
      _ -> %{}
    end
  end

  @doc "The entry of the account the row runs on, or nil."
  @spec entry(map) :: map | nil
  def entry(row), do: of(row)[row.account]

  @doc "The entry whose prompt a person sees now, or nil."
  @spec shown(map) :: map | nil
  def shown(%{kind: "main", status: "running", move: nil} = row) do
    with %{"step" => "ask"} = entry <- entry(row), nil <- Agents.limit(row) do
      entry
    else
      _ -> nil
    end
  end

  def shown(_row), do: nil

  @doc "What the prompt offers."
  @spec options() :: [String.t()]
  def options, do: ~w(move stay)

  @doc """
  The entry after `by` answers the prompt of crossing `{account, until}`, or `{:refused,
  :settled}` where the row shows no such prompt now, `{:refused, {:bad, :choice}}` for a choice it
  does not offer.
  """
  @spec answer(map, {String.t(), integer}, term, String.t()) :: {:ok, map} | {:refused, term}
  def answer(row, {account, until}, choice, by) do
    case shown(row) do
      %{"until" => ^until} = entry when row.account == account ->
        if step = @steps[choice],
          do: {:ok, Map.merge(entry, %{"step" => step, "by" => by})},
          else: {:refused, {:bad, :choice}}

      _ ->
        {:refused, :settled}
    end
  end

  @doc "The column's text with `account`'s entry written, or removed for nil."
  @spec put(map, String.t(), map | nil) :: String.t() | nil
  def put(row, account, entry) do
    entries = if entry, do: Map.put(of(row), account, entry), else: Map.delete(of(row), account)
    if entries != %{}, do: JSON.encode!(entries)
  end
end
