defmodule CodingAgentFramework.Mains.Question do
  @moduledoc """
  The question a main session's resume asks before it leaves the main's own account (F-1093;
  `model/tla/Move.tla`'s Asked), as the `reason` of its `waiting` start row keeps it. A pure
  module, so `Mains`, which writes the row, and `Prompts`, which shows it, read one shape.

  It is a map, as JSON, under the key `ask`:

  - `own`: the main's own account, which was refused, and `why`, that refusal;
  - `to`: the account it asks about, or nil once `own` is refused for another reason and no
    other account has room: the resume then waits and asks nothing;
  - `at`: when it was asked, wall-clock ms, so a later refusal's question is another prompt;
  - `no_room`: why the last yes was not followed, or nil.

      iex> alias CodingAgentFramework.Mains.Question
      iex> q = Question.new("work", {:login, :logged_out}, "spare", 1_000)
      iex> row = %{id: 3, name: "app-main", status: "waiting", waited: nil, reason: Question.text(q)}
      iex> Question.of(row) == q
      true
      iex> Question.id(row, q)
      "limit:start:main:3:spare:1000"
  """

  alias CodingAgentFramework.Store

  @type t :: %{String.t() => term}

  @doc "The question whether the main may resume on `to`, its account `own` refused for `why`."
  @spec new(String.t(), term, String.t() | nil, integer) :: t
  def new(own, why, to, at),
    do: %{"own" => own, "why" => plain(why), "to" => to, "at" => at, "no_room" => nil}

  @doc "The row's `reason` that keeps the question."
  @spec text(t) :: String.t()
  def text(question), do: JSON.encode!(%{"ask" => question})

  @doc "The question a `waiting` row keeps, or nil: a start, or a plain wait for a reset."
  @spec of(map) :: t | nil
  def of(%{status: "waiting", reason: reason}) when is_binary(reason) do
    case JSON.decode(reason) do
      {:ok, %{"ask" => %{"own" => _, "why" => _, "at" => _} = question}} -> question
      _ -> nil
    end
  end

  def of(_row), do: nil

  @doc """
  Whether `why` is the refusal the question was asked for. A usage limit with a later reset is
  another one.

      iex> alias CodingAgentFramework.Mains.Question
      iex> q = Question.new("work", {:allowance, 9_000}, "spare", 1_000)
      iex> {Question.same?(q, {:allowance, 9_000}), Question.same?(q, {:allowance, 9_500})}
      {true, false}
  """
  @spec same?(t, term) :: boolean
  def same?(question, why), do: question["why"] == plain(why)

  @doc "The reset the question's refusal names, wall-clock ms, or nil: no limit refused it."
  @spec reset(t) :: integer | nil
  def reset(%{"why" => ["allowance", at]}) when is_integer(at), do: at
  def reset(_question), do: nil

  @doc "The question after a yes for its account found no room there, for `why`."
  @spec no_room(t, term) :: t
  def no_room(question, why), do: %{question | "no_room" => plain(why)}

  @doc """
  The prompt's id. It names the account, so an answer to an older question of the row is never
  taken as a yes for the account a newer one names.
  """
  @spec id(map, t) :: String.t()
  def id(row, question), do: "limit:start:main:#{row.id}:#{question["to"]}:#{question["at"]}"

  @doc "What the prompt offers."
  @spec options() :: [String.t()]
  def options, do: ~w(resume wait)

  # The refusal as the row's JSON gives it back, so one just read compares with one kept.
  defp plain(why) do
    text = Store.text(why)
    with true <- is_binary(text), {:ok, value} <- JSON.decode(text), do: value, else: (_ -> text)
  end
end
