defmodule CodingAgentFramework.Settings.State do
  @moduledoc """
  Whether each running session runs the declared settings, for an app to show (F-895). It joins
  the agent's row (what its launch had), the declarations and the session's stored answers
  (`Settings.Table`). It writes nothing, and `agent/4` is pure.

  **It shows no private value.** `runs`, `declared` and `value` come only from the launch
  record and the declarations, which never hold `permissions`, `hooks`, `env`, `autoMode` or the
  value of an agent's own launch option. No value here is read from a settings file: such a file
  is a person's, and may hold a secret. An added field must keep to this.

  An agent's state is a map:

    * `state`, one word, the first of these that holds: `:judging` (no answer to the newest
      declaration yet; the lists are then empty), `:unknown` when its start has no whole record
      (an older build started it), `:old` (a restart changes a value), `:unknown` for any other
      reason, `:overridden` (a restart does not help) or `:current`. So a new build never reads
      the sessions an older one started as old, and none is restarted for that;
    * `old`: `%{key, runs, declared, since, why}` per key that waits for a start. `runs` and
      `declared` are `{:value, value}` or `:unset`. A `runs` of `:unset` says that its launch did
      not set the key, and not what the session runs in its place. `since` (ms) is when the key's
      present declaration was first made, with none that differs after it. `why` is `Judge`'s;
    * `overridden`: `%{key, path, by}`, and `unknown`: the reasons, as `Judge` says them;
    * `applied`: `%{key, value, at, by}`, `by` being `:launch`, `:start` or the post's id;
    * `account`, `started_at`, and `judged_at` (nil while judging).
  """

  alias CodingAgentFramework.Accounts.Declared
  alias CodingAgentFramework.Sessions.Agents
  alias CodingAgentFramework.Settings.Table

  @type held :: {:value, term} | :unset
  @type t :: %{
          state: :judging | :old | :unknown | :overridden | :current,
          old: [%{key: String.t(), runs: held, declared: held, since: integer, why: term}],
          overridden: [%{key: String.t(), path: String.t(), by: atom}],
          unknown: [term],
          applied: [%{key: String.t(), value: term, at: integer, by: :launch | :start | integer}],
          account: String.t(),
          started_at: integer,
          judged_at: integer | nil
        }

  @doc """
  The declaration in force on the host and the state of each running agent there, by name.
  `declared` is nil, with no agents, before the host's first tree start.

      iex> at = %{db: Path.join(CodingAgentFramework.TestHost.test_dir(), "no-state.db"), host: "ws"}
      iex> {:ok, _} = CodingAgentFramework.Accounts.Declared.start(at, %{}, %{}, 5)
      iex> CodingAgentFramework.Settings.State.read(at)
      {:ok, %{declared: %{rev: 1, at: 5, by: "config"}, agents: %{}}}
  """
  @spec read(Declared.at()) ::
          {:ok, %{declared: %{rev: pos_integer, at: integer, by: String.t()} | nil, agents: map}}
          | {:refused, {:sqlite, term}}
  def read(at) do
    # Three reads: an answer to another declaration or start than these reads as judging.
    with {:ok, [newest | _] = history} <- Declared.history(at),
         {:ok, agents} <- Agents.read_only_with_status(at.db, at.host, ["running"]),
         {:ok, answers} <- Table.answers(at) do
      states =
        for agent <- agents, into: %{} do
          {agent.name, agent(agent, Agents.launch_settings(agent), answers[agent.name], history)}
        end

      declared = %{rev: newest.rev, at: newest.declared_at, by: newest.by}
      {:ok, %{declared: declared, agents: states}}
    else
      {:ok, []} -> {:ok, %{declared: nil, agents: %{}}}
      failed -> failed
    end
  end

  @doc """
  The state of the running `agent`, by what it was `launched` with (`Agents.launch_settings/1`),
  its row of answers or nil, and the host's declarations, newest first.
  """
  @spec agent(map, {:ok, map} | {:unknown, term}, Table.row() | nil, [Declared.t(), ...]) :: t
  def agent(agent, launched, row, [newest | _] = history) do
    base = %{account: agent.account, started_at: agent.started_at, judged_at: nil}
    base = Map.merge(base, %{old: [], overridden: [], unknown: [], applied: []})

    if row != nil and is_list(row.answers) and row.rev == newest.rev and
         row.started_at == agent.started_at do
      runs = with {:ok, %{values: values}} <- launched, do: values
      kinds = Enum.map(history, &{&1.declared_at, Declared.of_kind(&1, agent.kind)})
      state = Enum.reduce(row.answers, base, &add(&1, &2, runs, kinds))
      Map.merge(state, %{state: word(state), judged_at: row.judged_at})
    else
      Map.put(base, :state, :judging)
    end
  end

  defp add({:waits_for_start, keys}, state, runs, kinds) do
    old =
      for {key, why} <- keys do
        {declared, since} = since(key, kinds)
        %{key: key, runs: held(runs, key), declared: declared, since: since, why: why}
      end

    %{state | old: old}
  end

  defp add({:overridden, keys}, state, _runs, _kinds),
    do: %{state | overridden: for({key, path, by} <- keys, do: %{key: key, path: path, by: by})}

  defp add({:unknown, why}, state, _runs, _kinds), do: update_in(state.unknown, &(&1 ++ [why]))

  defp add({:applied, keys, how}, state, _runs, [{_, declared} | _]) do
    {by, at} =
      case how do
        {:post, id, at} -> {id, at}
        {by, at} -> {by, at}
      end

    applied = for key <- keys, do: %{key: key, value: declared[key], at: at, by: by}
    update_in(state.applied, &(&1 ++ applied))
  end

  # The key's present declaration, and when the oldest of the unbroken run of it was made.
  defp since(key, [{at, newest} | older]) do
    declared = held(newest, key)
    same = Enum.take_while(older, fn {_, settings} -> held(settings, key) == declared end)
    {declared, List.last([at | Enum.map(same, &elem(&1, 0))])}
  end

  defp held(settings, key) do
    case settings do
      %{^key => value} -> {:value, value}
      _ -> :unset
    end
  end

  defp word(%{old: old, unknown: unknown}) when old != [] or unknown != [],
    do: if(old != [] and :not_recorded_at_start not in unknown, do: :old, else: :unknown)

  defp word(%{overridden: [_ | _]}), do: :overridden
  defp word(_state), do: :current
end
