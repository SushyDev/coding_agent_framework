defmodule CodingAgentFramework.Handover.Facts do
  @moduledoc """
  Reads an agent's facts for the handover (F-788): the release and model its live process
  runs, judged against what the app wants for it.

  The reading is the agent's `CodingAgentFramework.Registry` row as a plain map: `alive`,
  `version` (the release its session file names) and `line_model` (the model id its newest
  status line drew), with `line_at` (when a read first found that drawing, in ms). The caller
  passes `nil` when the agent's row is not running or has no Registry row.

  Both are compared as exact text. A fact that is missing is not read: the agent then waits
  and is never judged current, and the queue never starts it.

      iex> alias CodingAgentFramework.Handover.Facts
      iex> want = %{release: "2.1.322", model: "m-1"}
      iex> Facts.read(%{alive: :live, version: "2.1.322", line_model: "m-1", line_at: 5}, want)
      {:current, %{release: "2.1.322", model: "m-1"}}
      iex> Facts.read(%{alive: :live, version: "2.1.300", line_model: "m-1", line_at: 5}, want)
      {:old, %{release: "2.1.300", model: "m-1"}}
      iex> Facts.read(%{alive: :live, version: "2.1.322", line_model: nil, line_at: nil}, want)
      {:not_read, :model}
      iex> Facts.read(nil, want)
      :not_running
  """

  @type reading :: nil | %{required(:alive) => atom, optional(atom) => term}
  @type want :: %{release: String.t(), model: String.t()}
  @type facts :: %{release: String.t(), model: String.t()}
  @type t :: :not_running | {:not_read, :release | :model} | {:current, facts} | {:old, facts}

  @doc """
  Judges a reading against `want`, the release and model the app declares for the agent.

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

  def read(%{} = row, %{release: release, model: model}, opts) do
    since = Keyword.get(opts, :since)

    cond do
      not text?(row[:version]) ->
        {:not_read, :release}

      not text?(row[:line_model]) ->
        {:not_read, :model}

      since != nil and not (is_integer(row[:line_at]) and row[:line_at] >= since) ->
        {:not_read, :model}

      true ->
        facts = %{release: row.version, model: row.line_model}
        if facts == %{release: release, model: model}, do: {:current, facts}, else: {:old, facts}
    end
  end

  defp text?(value), do: is_binary(value) and value != ""
end
