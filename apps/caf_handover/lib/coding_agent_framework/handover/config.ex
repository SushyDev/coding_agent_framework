defmodule CodingAgentFramework.Handover.Config do
  @moduledoc """
  What an app declares for the handover (F-788), checked once at the start, and the order it
  sets.

  The app names the Claude Code release it wants and, per agent, the model and, optionally, the
  account. `model` is a full id, compared as exact text with the id the status line reports. An
  agent with no `account` stays on its own account, which is right by definition; one with an
  `account` is moved there. A named account is taken as named. An agent not in `agents`
  takes no part. `first` and `last` are optional and default to `[]`.

  With `settings: true` an agent whose only fault is that it was started before the newest
  declared settings is restarted in place for them (F-895). The default is `false`: an app says
  by its own word that its main sessions may restart for a setting.

      iex> alias CodingAgentFramework.Handover.Config
      iex> {:ok, config} =
      ...>   Config.new(%{
      ...>     release: "2.1.322",
      ...>     agents: %{"a-main" => %{model: "m-1"}, "b-main" => %{model: "m-1"}},
      ...>     first: ["a-main"]
      ...>   })
      iex> Config.order(config)
      ["a-main", "b-main"]
      iex> Config.new(%{release: "2.1.322", agents: %{}, first: ["x-main"]})
      {:refused, {:not_in_agents, :first, "x-main"}}

  The order, as `model/tla/Handover.tla` states it in `Before(a)`:

  - an agent in `first` goes after the agents before it in `first`;
  - an agent in neither list goes after every agent in `first`, in any order among its peers;
  - an agent in `last` goes after every agent not in `last`, and after the agents before it in
    `last`.
  """

  @enforce_keys [:release, :agents, :first, :last]
  defstruct [:release, :agents, :first, :last, settings: false]

  @type agent :: String.t()
  @type t :: %__MODULE__{
          release: String.t(),
          agents: %{agent => %{required(:model) => String.t(), optional(:account) => String.t()}},
          first: [agent],
          last: [agent],
          settings: boolean
        }

  @typedoc "Why a declaration is refused: the first problem found, in the order the keys are read."
  @type reason ::
          {:not_a_map, term}
          | {:unknown_keys, [term]}
          | {:missing, :release | :agents}
          | {:release, term}
          | {:agents, term}
          | {:agent, term, term}
          | {:list, :first | :last, term}
          | {:twice, :first | :last, agent}
          | {:not_in_agents, :first | :last, agent}
          | {:in_both, agent}
          | {:settings, term}

  @keys [:release, :agents, :first, :last, :settings]

  @doc """
  Checks a declaration. Every problem is a refusal; nothing is dropped or fixed.

      iex> alias CodingAgentFramework.Handover.Config
      iex> Config.new(%{release: "2.1.322", agents: %{"a-main" => %{model: ""}}})
      {:refused, {:agent, "a-main", %{model: ""}}}
      iex> Config.new(%{release: "2.1.322", agents: %{"a-main" => %{model: "m"}},
      ...>   first: ["a-main"], last: ["a-main"]})
      {:refused, {:in_both, "a-main"}}
  """
  @spec new(term) :: {:ok, t} | {:refused, reason}
  def new(%{} = spec) do
    with :ok <- known_keys(spec),
         {:ok, release} <- release(spec),
         {:ok, agents} <- agents(spec),
         {:ok, first} <- list(spec, :first, agents),
         {:ok, last} <- list(spec, :last, agents),
         :ok <- apart(first, last),
         {:ok, settings} <- settings(spec) do
      {:ok,
       %__MODULE__{
         release: release,
         agents: agents,
         first: first,
         last: last,
         settings: settings
       }}
    end
  end

  def new(other), do: {:refused, {:not_a_map, other}}

  @doc """
  Every agent in its order: `first` in turn, then the agents in neither list sorted by name,
  then `last` in turn. The agents in neither list may go in any order; the sort only makes the
  answer the same each time.
  """
  @spec order(t) :: [agent]
  def order(%__MODULE__{} = config), do: config.first ++ middle(config) ++ config.last

  @doc """
  The agents that must be settled before `agent` begins, in the order of `order/1`.

      iex> alias CodingAgentFramework.Handover.Config
      iex> {:ok, config} = Config.new(%{release: "r", agents: %{"a" => %{model: "m"},
      ...>   "b" => %{model: "m"}, "c" => %{model: "m"}}, first: ["a"], last: ["c"]})
      iex> {Config.before(config, "a"), Config.before(config, "b"), Config.before(config, "c")}
      {{:ok, []}, {:ok, ["a"]}, {:ok, ["a", "b"]}}
      iex> Config.before(config, "z")
      {:refused, :no_agent}
  """
  @spec before(t, agent) :: {:ok, [agent]} | {:refused, :no_agent}
  def before(%__MODULE__{} = config, agent) do
    cond do
      not Map.has_key?(config.agents, agent) -> {:refused, :no_agent}
      agent in config.first -> {:ok, earlier(config.first, agent)}
      agent in config.last -> {:ok, config.first ++ middle(config) ++ earlier(config.last, agent)}
      true -> {:ok, config.first}
    end
  end

  @doc """
  The first agent before `agent` that is not settled, which it waits behind, or `:free`.
  `settled` holds the agents that read current, are done, or were passed.

      iex> alias CodingAgentFramework.Handover.Config
      iex> {:ok, config} = Config.new(%{release: "r", agents: %{"a" => %{model: "m"},
      ...>   "b" => %{model: "m"}}, first: ["a"]})
      iex> {Config.behind(config, "b", MapSet.new()), Config.behind(config, "b", MapSet.new(["a"]))}
      {{:behind, "a"}, :free}
  """
  @spec behind(t, agent, MapSet.t(agent)) :: {:behind, agent} | :free | {:refused, :no_agent}
  def behind(%__MODULE__{} = config, agent, %MapSet{} = settled) do
    with {:ok, before} <- before(config, agent) do
      case Enum.find(before, &(&1 not in settled)) do
        nil -> :free
        b -> {:behind, b}
      end
    end
  end

  defp middle(config) do
    config.agents
    |> Map.keys()
    |> Enum.reject(&(&1 in config.first or &1 in config.last))
    |> Enum.sort()
  end

  defp earlier(list, agent), do: Enum.take_while(list, &(&1 != agent))

  defp known_keys(spec) do
    case Map.keys(spec) -- @keys do
      [] -> :ok
      unknown -> {:refused, {:unknown_keys, Enum.sort(unknown)}}
    end
  end

  defp release(spec) do
    case Map.fetch(spec, :release) do
      {:ok, release} when is_binary(release) and release != "" -> {:ok, release}
      {:ok, other} -> {:refused, {:release, other}}
      :error -> {:refused, {:missing, :release}}
    end
  end

  defp agents(spec) do
    case Map.fetch(spec, :agents) do
      {:ok, %{} = agents} -> each_agent(agents)
      {:ok, other} -> {:refused, {:agents, other}}
      :error -> {:refused, {:missing, :agents}}
    end
  end

  defp each_agent(agents) do
    Enum.reduce_while(Enum.sort(agents), {:ok, agents}, fn
      {name, %{model: model} = want}, acc
      when is_binary(name) and name != "" and is_binary(model) and model != "" ->
        if want_ok?(want), do: {:cont, acc}, else: {:halt, {:refused, {:agent, name, want}}}

      {name, want}, _ ->
        {:halt, {:refused, {:agent, name, want}}}
    end)
  end

  # Only `model` and an optional `account`, each a text that is not empty.
  defp want_ok?(want) do
    case Map.delete(want, :model) do
      empty when empty == %{} -> true
      %{account: account} = rest -> map_size(rest) == 1 and is_binary(account) and account != ""
      _ -> false
    end
  end

  defp list(spec, key, agents) do
    case Map.get(spec, key, []) do
      names when is_list(names) ->
        cond do
          not Enum.all?(names, &is_binary/1) ->
            {:refused, {:list, key, names}}

          (twice = names -- Enum.uniq(names)) != [] ->
            {:refused, {:twice, key, hd(twice)}}

          (out = Enum.find(names, &(not Map.has_key?(agents, &1)))) != nil ->
            {:refused, {:not_in_agents, key, out}}

          true ->
            {:ok, names}
        end

      other ->
        {:refused, {:list, key, other}}
    end
  end

  defp settings(spec) do
    case Map.get(spec, :settings, false) do
      on? when is_boolean(on?) -> {:ok, on?}
      other -> {:refused, {:settings, other}}
    end
  end

  defp apart(first, last) do
    case Enum.find(first, &(&1 in last)) do
      nil -> :ok
      name -> {:refused, {:in_both, name}}
    end
  end
end
