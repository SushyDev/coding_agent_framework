defmodule CodingAgentFramework.Sessions.Limit do
  @moduledoc """
  The usage limit on an agent row and its remedy's phase (`docs/design.md`, "Usage limits";
  `model/tla/Limit.tla`'s row variables), as the `usage_limit` column keeps it: a pure module,
  so the limit's healer (`CodingAgentFramework.Limits`), `Sessions`, which writes the column,
  and `Prompts`, which shows a person's prompts from it, read one shape.

  The field is a map with string keys, as JSON gives it back:

  - `until`: the reset, Unix seconds; a map without it is no limit, only the counts the row
    keeps after one (`goes`, `noted`);
  - `window`, `line` (the record it was read from: a transcript line's uuid, or a stream's
    result) and `spend` (the record says the account can spend usage credits);
  - `step`: the phase, one of `steps/0`;
  - `label` (the menu's option to press) and `by` (the person whose answer it is; none for the
    framework's own press), `options` (the menu's labels as read), `deadline` (wall-clock ms,
    the `usage_credits` prompt's), `why` (what opened the `limit` prompt), `menu` (the person's
    clears of a press, or moves, so a press or a move after one is a new act);
  - `away` (the limit whose move was claimed, or asked of a person: once per limit), `move_to`
    (the account a `limit` prompt offers to move to) and `act` (the move's row in `Acts`);
  - `goes` (go-ons in a row that each hit a limit again) and `noted` (the limit whose word the
    count took last), kept when the limit clears, so the count runs across limits;
  - `session` and `read_on` (F-498): the session the record was read from and the account it
    was read on. A limit is the row's only while the row runs as that session on that account
    (`belongs?/2`); an account's mark (`account`) names its account alone.

      iex> alias CodingAgentFramework.Sessions.Limit
      iex> l = %{"until" => 100, "step" => "prompt", "goes" => 3, "noted" => 100}
      iex> Limit.answer(l, "limit", "go_on", "sam")
      {:ok, %{"until" => 100, "step" => "look", "goes" => 0, "noted" => 100, "menu" => 1,
              "by" => "sam"}}
      iex> Limit.answer(%{l | "step" => "idle"}, "limit", "go_on", "sam")
      {:refused, :settled}
  """

  # Limit.tla's Steps: look, own, credits, press, unknown, idle, send, word, prompt; left, the
  # `limit` prompt answered "leave": nothing acts until a turn runs or a new record comes; and
  # move and moved (F-191): a move to another account claimed (its act in `act`), and done.
  @steps ~w(look own credits press unknown idle send word prompt left move moved)

  @doc "The remedy's phases (`Limit.tla`'s `Steps`, and `left`)."
  @spec steps() :: [String.t()]
  def steps, do: @steps

  @doc """
  The row's field as written, a limit or only the counts kept after one, or nil.
  `Sessions.Agents.limit/1` reads only a limit.

      iex> CodingAgentFramework.Sessions.Limit.of(%{usage_limit: ~s({"goes":2,"noted":9})})
      %{"goes" => 2, "noted" => 9}
  """
  @spec of(map | nil) :: map | nil
  def of(%{usage_limit: text}) when is_binary(text) do
    case JSON.decode(text) do
      {:ok, %{} = field} -> field
      _ -> nil
    end
  end

  def of(_), do: nil

  @doc """
  Whether the field is the limit of `row` now (F-498, `Limit.tla`'s `Own`): read on the account
  the row runs on and from the session it runs as. A row started under a new session id, or
  running on another account after a resume or a move, runs where the limit does not apply: no
  turn of it can follow the record, which is in another transcript. An account's mark (F-416b)
  names its account alone. A field that names no session or account is the row's.

      iex> alias CodingAgentFramework.Sessions.Limit
      iex> l = %{"until" => 9, "session" => "s1", "read_on" => "work"}
      iex> row = %{account: "work", session_id: "s1"}
      iex> {Limit.belongs?(l, row), Limit.belongs?(l, %{row | session_id: "s2"}),
      ...>  Limit.belongs?(l, %{row | account: "spare"})}
      {true, false, false}
      iex> Limit.belongs?(%{l | "session" => nil} |> Map.put("account", true), %{row | session_id: "s2"})
      true
  """
  @spec belongs?(map, map) :: boolean
  def belongs?(limit, row) do
    on = limit["read_on"]
    session = if limit["account"] == true, do: nil, else: limit["session"]

    (not is_binary(on) or on == Map.get(row, :account)) and
      (not is_binary(session) or session == Map.get(row, :session_id))
  end

  @doc "The step the field names, or nil for none (no limit)."
  @spec step(map | nil) :: String.t() | nil
  def step(%{"until" => _, "step" => step}), do: step
  def step(_), do: nil

  @doc """
  The prompt a person sees for the field, or nil: `"limit"` while its step is `prompt`,
  `"usage_credits"` while it is `credits`.

      iex> CodingAgentFramework.Sessions.Limit.prompt(%{"until" => 1, "step" => "credits"})
      "usage_credits"
  """
  @spec prompt(map | nil) :: String.t() | nil
  def prompt(%{"until" => _, "step" => "prompt"}), do: "limit"
  def prompt(%{"until" => _, "step" => "credits"}), do: "usage_credits"
  def prompt(_), do: nil

  @doc """
  The choices a prompt offers: the `limit` prompt `go_on` (before the reset, the wait) and
  `leave`, and `move` where it names an account to move to (`move_to`, F-191: a main's limit far
  from its reset); the `usage_credits` prompt the menu's stop and its usage credits' option, by
  their labels as read.

      iex> alias CodingAgentFramework.Sessions.Limit
      iex> Limit.options(%{"step" => "prompt", "move_to" => "spare"})
      ["go_on", "move", "leave"]
      iex> Limit.options(%{"step" => "credits", "options" => ["Stop and wait for limit to reset",
      ...>   "Wait here, then continue automatically at 9pm", "Use usage credits"]})
      ["Stop and wait for limit to reset", "Use usage credits"]
  """
  @spec options(map) :: [String.t()]
  def options(%{"step" => "prompt", "move_to" => to}) when is_binary(to), do: ~w(go_on move leave)
  def options(%{"step" => "prompt"}), do: ~w(go_on leave)

  def options(%{"step" => "credits"} = l) do
    labels = l["options"] || []
    stop = stop_label(labels)
    spend = Enum.reject(labels, &(&1 == stop or wait?(&1)))
    Enum.reject([stop | spend], &is_nil/1)
  end

  def options(_), do: []

  @doc """
  The menu's option that stops and waits for the reset, found by its label (2.1.322: "Stop and
  wait for limit to reset"), or nil.
  """
  @spec stop_label([String.t()]) :: String.t() | nil
  def stop_label(labels), do: Enum.find(labels, &String.starts_with?(&1, "Stop and wait"))

  defp wait?(label), do: String.starts_with?(label, "Wait here")

  @doc """
  A person's answer of the prompt `kind` the field shows, as `by` (`Limit.tla`'s `AnswerLimit`
  and `AnswerCredits`): the field after it, or `{:refused, :settled}` when the field shows no
  such prompt now, `{:refused, {:bad, :choice}}` for a choice it does not offer.

  - `limit`, `"go_on"`: the go-ons in a row start again, the screen is read again, and a press
    whose outcome was unknown is cleared (`menu`), so the menu may be pressed once more (a
    row limited by the account's record alone, F-416b, waits for the reset: `idle`);
  - `limit`, `"leave"`: nothing more acts on this limit (`left`);
  - `limit`, `"move"`, offered where the prompt names `move_to`: the move is the person's
    (`move`), a new act, and the go-ons in a row start again;
  - `usage_credits`, a label it offers: that option is pressed, a person's answer.
  """
  @spec answer(map | nil, String.t(), term, String.t()) :: {:ok, map} | {:refused, term}
  def answer(limit, kind, choice, by) do
    cond do
      prompt(limit) != kind -> {:refused, :settled}
      choice not in options(limit) -> {:refused, {:bad, :choice}}
      true -> {:ok, answered(limit, kind, choice, by)}
    end
  end

  # A row limited by the account's record alone (F-416b) has no screen at a limit to read: it
  # waits for the reset as it is.
  defp answered(l, "limit", "go_on", by) do
    step = if l["account"] == true, do: "idle", else: "look"
    Map.merge(l, %{"step" => step, "goes" => 0, "menu" => (l["menu"] || 0) + 1, "by" => by})
  end

  defp answered(l, "limit", "leave", by), do: Map.merge(l, %{"step" => "left", "by" => by})

  # Limit.tla's AnswerMove: the move is the person's, a new act, to the account the prompt
  # named; the go-ons in a row start again.
  defp answered(l, "limit", "move", by) do
    l
    |> Map.drop(["act"])
    |> Map.merge(%{"step" => "move", "goes" => 0, "menu" => (l["menu"] || 0) + 1, "by" => by})
  end

  defp answered(l, "usage_credits", label, by),
    do: Map.merge(l, %{"step" => "press", "label" => label, "by" => by})

  @doc """
  What the row keeps once its limit clears (`Limit.tla`'s `Continued`): the counts, and the
  `until` whose deadline the healer acted on (`deadline_went`), which `Prompts` reads for a
  close found late; no `until`, so `Sessions.Agents.limit/1` reads no limit. Nil when there
  are no counts to keep.

      iex> CodingAgentFramework.Sessions.Limit.cleared(%{"until" => 9, "step" => "word", "goes" => 1, "noted" => 9})
      %{"goes" => 1, "noted" => 9}
  """
  @spec cleared(map | nil) :: map | nil
  def cleared(limit) do
    kept = Map.take(limit || %{}, ~w(goes noted deadline_went))
    if kept["goes"] in [nil, 0], do: nil, else: kept
  end
end
