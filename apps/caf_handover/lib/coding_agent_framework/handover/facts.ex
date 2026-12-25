defmodule CodingAgentFramework.Handover.Facts do
  @moduledoc """
  Reads an agent's facts for the handover (F-788): the release and model its live process
  runs, and the account it runs on, judged against what the app wants for it.

  The reading is the agent's `CodingAgentFramework.Registry` row as a plain map: `alive`,
  `version` (the release its session file names) and `line_model` (the model id its newest
  status line drew), with `line_digest`, which tells one drawing from another. The caller
  adds `account`, the account the agent's own row names, and passes `nil` when that row is not
  running or has no Registry row.

  Each fact is compared as exact text. The account is compared only when the app names one:
  with none, the agent's own account is right. A fact that is missing is not read: the agent
  then waits and is never judged current, and the queue never starts it.

      iex> alias CodingAgentFramework.Handover.Facts
      iex> want = %{release: "2.1.322", model: "m-1"}
      iex> row = %{alive: :live, version: "2.1.322", line_model: "m-1", account: "w"}
      iex> Facts.read(row, want)
      {:current, %{release: "2.1.322", model: "m-1", account: "w"}}
      iex> Facts.read(row, Map.put(want, :account, "v"))
      {:old, %{release: "2.1.322", model: "m-1", account: "w"}}
      iex> Facts.read(%{row | version: "2.1.300"}, want)
      {:old, %{release: "2.1.300", model: "m-1", account: "w"}}
      iex> Facts.read(%{alive: :live, version: "2.1.322", line_model: nil}, want)
      {:not_read, :model}
      iex> Facts.read(nil, want)
      :not_running

  **The settings** (F-895) are a fourth fact, read only when the caller gives them: the agent's
  state as `CodingAgentFramework.Settings.State` answers it, and the old keys its last hand-over
  was for (`tried`), each with its `since`. An agent whose program is right is old while a key is
  old and was not tried since its present declaration. A key tried is not asked for again, since
  a restart did not change it. The facts then name every old key. Any state but `:old` asks for
  nothing: a restart helps neither `:unknown` nor `:overridden`.

      iex> alias CodingAgentFramework.Handover.Facts
      iex> want = %{release: "2.1.322", model: "m-1"}
      iex> row = %{alive: :live, version: "2.1.322", line_model: "m-1", account: "w"}
      iex> state = %{state: :old, old: [%{key: "autoCompactWindow", since: 7}]}
      iex> Facts.read(row, want, %{state: state, tried: %{}})
      {:old, %{release: "2.1.322", model: "m-1", account: "w", settings: %{"autoCompactWindow" => 7}}}
      iex> {:current, _} = Facts.read(row, want, %{state: state, tried: %{"autoCompactWindow" => 7}})
      iex> Facts.read(row, want, %{state: %{state: :judging, old: []}, tried: %{}})
      {:not_read, :settings}
  """

  @type reading :: nil | %{required(:alive) => atom, optional(atom) => term}
  @type want :: %{
          required(:release) => String.t(),
          required(:model) => String.t(),
          optional(:account) => String.t()
        }
  @type keys :: %{String.t() => integer}
  @type settings :: nil | %{state: nil | map, tried: keys}
  @type facts :: %{
          required(:release) => String.t(),
          required(:model) => String.t(),
          required(:account) => String.t() | nil,
          optional(:settings) => keys
        }
  @type t ::
          :not_running
          | {:not_read, :release | :model | :account | :settings}
          | {:current, facts}
          | {:old, facts}

  @doc """
  Judges a reading against `want`, the release, model and optional account the app declares
  for the agent, and against its `settings` when given.
  """
  @spec read(reading, want, settings) :: t
  def read(reading, want, settings \\ nil), do: reading |> program(want) |> settings(settings)

  # Only an agent whose program is right waits for its settings to be judged: any other is handed
  # over whatever they are, and its start takes the newest.
  defp settings(read, nil), do: read
  defp settings({:current, _}, %{state: nil}), do: {:not_read, :settings}
  defp settings({:current, _}, %{state: %{state: :judging}}), do: {:not_read, :settings}

  defp settings({kind, facts}, %{state: %{state: state} = found, tried: tried})
       when kind in [:current, :old] and state != :judging do
    old = if state == :old, do: Map.new(found.old, &{&1.key, &1.since}), else: %{}
    untried? = Enum.any?(old, fn {key, since} -> tried[key] != since end)
    {if(untried?, do: :old, else: kind), Map.put(facts, :settings, old)}
  end

  defp settings(read, _settings), do: read

  @doc """
  Whether `facts` read the target's release, model and account: such an agent needs no other
  program, only a restart in place.

      iex> target = %{release: "2.1.322", model: "m-1", account: nil}
      iex> facts = %{release: "2.1.322", model: "m-1", account: "w"}
      iex> CodingAgentFramework.Handover.Facts.program_right?(facts, target)
      true
  """
  @spec program_right?(facts, map) :: boolean
  def program_right?(facts, target) do
    facts.release == target.release and facts.model == target.model and
      target.account in [nil, facts.account]
  end

  defp program(nil, %{release: _, model: _}), do: :not_running

  defp program(%{alive: alive}, %{release: _, model: _}) when alive != :live, do: :not_running

  defp program(%{} = row, %{release: _, model: _} = want) do
    cond do
      not text?(row[:version]) ->
        {:not_read, :release}

      not text?(row[:line_model]) ->
        {:not_read, :model}

      Map.has_key?(want, :account) and not text?(row[:account]) ->
        {:not_read, :account}

      true ->
        facts = %{release: row.version, model: row.line_model, account: row[:account]}
        target = Map.put_new(want, :account, nil)
        if program_right?(facts, target), do: {:current, facts}, else: {:old, facts}
    end
  end

  @doc """
  What a refresh verifies its new process by: the `Mover`'s `facts:` (F-788). The release and
  model are `{:current, facts}` whatever they name, since the `Mover` compares them to its target
  itself, with `drawn`, the drawing's digest. A resumed session keeps its status file, so the
  drawing may be the process's before it: only one whose digest differs from the first one read
  is this process's own (F-899). The digest is of the input's whole bytes, and its
  `cost.total_duration_ms` moves on with each draw, so no idle session draws the same twice.

      iex> alias CodingAgentFramework.Handover.Facts
      iex> row = %{alive: :live, version: "2.1.330", line_model: "m-2", line_digest: "9f"}
      iex> Facts.reported(row)
      {:current, %{release: "2.1.330", model: "m-2", account: nil, drawn: "9f"}}
      iex> Facts.reported(nil)
      :not_running
  """
  @spec reported(reading) :: :not_running | {:not_read, atom} | {:current, map}
  def reported(reading) do
    # Judged against no target, every reading read is old: here it is only what was reported.
    case read(reading, %{release: "", model: ""}) do
      {:old, facts} -> {:current, Map.put(facts, :drawn, reading[:line_digest])}
      other -> other
    end
  end

  defp text?(value), do: is_binary(value) and value != ""
end
