defmodule CodingAgentFramework.Handover.Facts do
  @moduledoc """
  Reads an agent's facts for the handover (F-788): the release and model its live process
  runs, and the account it runs on, judged against what the app wants for it.

  The reading is the agent's `CodingAgentFramework.Registry` row as a plain map: `alive`,
  `version` (the release its session file names) and `line_model` (the model id its newest
  status line drew), with `line_at` (when a read first found that drawing, in ms). The caller
  adds `account`, the account the agent's own row names, and passes `nil` when that row is not
  running or has no Registry row.

  Each fact is compared as exact text. The account is compared only when the app names one:
  with none, the agent's own account is right. A fact that is missing is not read: the agent
  then waits and is never judged current, and the queue never starts it.

      iex> alias CodingAgentFramework.Handover.Facts
      iex> want = %{release: "2.1.322", model: "m-1"}
      iex> row = %{alive: :live, version: "2.1.322", line_model: "m-1", line_at: 5, account: "w"}
      iex> Facts.read(row, want)
      {:current, %{release: "2.1.322", model: "m-1", account: "w"}}
      iex> Facts.read(row, Map.put(want, :account, "v"))
      {:old, %{release: "2.1.322", model: "m-1", account: "w"}}
      iex> Facts.read(%{row | version: "2.1.300"}, want)
      {:old, %{release: "2.1.300", model: "m-1", account: "w"}}
      iex> Facts.read(%{alive: :live, version: "2.1.322", line_model: nil, line_at: nil}, want)
      {:not_read, :model}
      iex> Facts.read(nil, want)
      :not_running
  """

  @type reading :: nil | %{required(:alive) => atom, optional(atom) => term}
  @type want :: %{
          required(:release) => String.t(),
          required(:model) => String.t(),
          optional(:account) => String.t()
        }
  @type facts :: %{release: String.t(), model: String.t(), account: String.t() | nil}
  @type t ::
          :not_running
          | {:not_read, :release | :model | :account}
          | {:current, facts}
          | {:old, facts}

  @doc """
  Judges a reading against `want`, the release, model and optional account the app declares
  for the agent.

  With `since:` (ms), a status line drawn before that moment is not read: a resumed session
  keeps its status file, so the drawing of the process before it would read as this one's.

      iex> alias CodingAgentFramework.Handover.Facts
      iex> row = %{alive: :live, version: "2.1.322", line_model: "m-1", line_at: 5}
      iex> Facts.read(row, %{release: "2.1.322", model: "m-1"}, since: 9)
      {:not_read, :model}
  """
  @spec read(reading, want, keyword) :: t
  def read(reading, want, opts \\ [])

  def read(nil, %{release: _, model: _}, _opts), do: :not_running

  def read(%{alive: alive}, %{release: _, model: _}, _opts) when alive != :live, do: :not_running

  def read(%{} = row, %{release: release, model: model} = want, opts) do
    since = Keyword.get(opts, :since)

    cond do
      not text?(row[:version]) ->
        {:not_read, :release}

      not text?(row[:line_model]) ->
        {:not_read, :model}

      since != nil and not (is_integer(row[:line_at]) and row[:line_at] >= since) ->
        {:not_read, :model}

      Map.has_key?(want, :account) and not text?(row[:account]) ->
        {:not_read, :account}

      true ->
        facts = %{release: row.version, model: row.line_model, account: row[:account]}
        right = facts.release == release and facts.model == model and account_right?(facts, want)
        if right, do: {:current, facts}, else: {:old, facts}
    end
  end

  @doc """
  What a refresh verifies its new process by: the `Mover`'s `facts:` (F-788). A status line
  drawn after `since` (ms) is `{:current, facts}`, whatever it names, since the `Mover` compares
  it to its target itself. One drawn at exactly `since` counts as the process before it, as the
  `Mover` reads an equal time, so it is not read; one drawn a moment later is.

      iex> alias CodingAgentFramework.Handover.Facts
      iex> row = %{alive: :live, version: "2.1.330", line_model: "m-2", line_at: 9, account: "w"}
      iex> Facts.reported(row, 9)
      {:not_read, :model}
      iex> Facts.reported(row, 8)
      {:current, %{release: "2.1.330", model: "m-2", account: "w"}}
      iex> Facts.reported(nil, 8)
      :not_running
  """
  @spec reported(reading, integer) :: :not_running | {:not_read, atom} | {:current, facts}
  def reported(reading, since) when is_integer(since) do
    # Judged against no target, every reading read is old: here it is only what was reported.
    case read(reading, %{release: "", model: ""}, since: since + 1) do
      {:old, facts} -> {:current, facts}
      other -> other
    end
  end

  defp account_right?(facts, %{account: account}), do: facts.account == account
  defp account_right?(_facts, _want), do: true

  defp text?(value), do: is_binary(value) and value != ""
end
