defmodule CodingAgentFramework.Intake.RefusedPosts do
  @moduledoc """
  How many posts `Intake.Plug` refused for their secret, by the account in the path, and when
  the last one came (F-878). After the end of a replaced secret, a session that still holds it
  goes silent, and this count is what shows it. It cannot name the session: the plug refuses
  before it reads the body.

  Its accounts are fixed when it is made, so posts to any other path add nothing and it never
  grows. The counts sit in one `:atomics` array, so a refused post writes no row and no log
  line, and waits on no process. The tree makes one at each start, while a previous secret is
  declared.

      iex> alias CodingAgentFramework.Intake.RefusedPosts
      iex> refused = RefusedPosts.new(["home", "work"])
      iex> for account <- ["work", "work", "other"], do: RefusedPosts.add(refused, account, 9)
      [:ok, :ok, :ok]
      iex> RefusedPosts.read(refused)
      %{"home" => %{count: 0, last_at: nil}, "work" => %{count: 2, last_at: 9}}
  """

  @enforce_keys [:places, :counts]
  defstruct [:places, :counts]

  @opaque t :: %__MODULE__{}

  @doc "No refused post yet, for each of `accounts`."
  @spec new([String.t()]) :: t
  def new(accounts) do
    accounts = Enum.uniq(accounts)
    # Two numbers an account: the count, and the last one's time. An array holds one at least.
    counts = :atomics.new(max(2 * length(accounts), 1), signed: true)
    %__MODULE__{places: accounts |> Enum.with_index() |> Map.new(), counts: counts}
  end

  @doc "Counts a post refused for `account` at `at` (wall-clock ms), when it is one of its own."
  @spec add(t, String.t(), integer) :: :ok
  def add(%__MODULE__{} = r, account, at) do
    case r.places do
      %{^account => i} ->
        :atomics.put(r.counts, 2 * i + 2, at)
        :atomics.add(r.counts, 2 * i + 1, 1)

      _ ->
        :ok
    end
  end

  @doc "Each account's count and the time of its last refused post, in ms, or nil with none."
  @spec read(t) :: %{String.t() => %{count: non_neg_integer, last_at: integer | nil}}
  def read(%__MODULE__{} = r) do
    Map.new(r.places, fn {account, i} ->
      # The time is written first, so a count above zero always has one.
      count = :atomics.get(r.counts, 2 * i + 1)
      {account, %{count: count, last_at: if(count > 0, do: :atomics.get(r.counts, 2 * i + 2))}}
    end)
  end
end
