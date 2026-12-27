defmodule CodingAgentFramework.MCP.OnNode do
  @moduledoc """
  Where a tool call of a node's agent is made (F-891, unit 8): `CodingAgentFramework.MCP.Plug`'s `call:` on a
  node. The node's own `MCP` lists the tools, holds the tokens and makes the calls of this host.

  - **Here:** `reload_tools`, `deps_bump`, `test_db_reset`, `kill_own` by pid, and an app's tool with
    `place: :node`.
  - **Refused by name:** what this host can't do yet, and an app's tool with no place.
  - **Refused `:operator_only`:** the operator's tools, as on the workstation. Nothing of the call is stored.
  - **At the instance:** all others, through `CodingAgentFramework.MCP.NodeCaller`. A read of caf's own and a
    call of the moment are refused while the link is down. Any other is stored, and made later.

      iex> alias CodingAgentFramework.MCP.OnNode
      iex> app = %{"lint" => %{name: "lint", place: :node, moment: false, commit: false}}
      iex> OnNode.where(app, "app-fix", "lint", %{})
      :here
      iex> OnNode.where(app, "app-fix", "agents", %{})
      {:instance, :read}
      iex> OnNode.where(app, "app-fix", "interrupt", %{"agent" => "app-two"})
      {:instance, :moment}
      iex> OnNode.where(app, "app-fix", "message", %{"to" => "app-main", "text" => "hi"})
      {:instance, :store}
      iex> OnNode.where(app, "app-fix", "login_send", %{"text" => "a code"})
      {:refused, :operator_only}
      iex> OnNode.where(app, "app-fix", "unit_git", %{"op" => "push"})
      {:refused, {:not_on_this_host, "unit_git push"}}
  """

  alias CodingAgentFramework.MCP
  alias CodingAgentFramework.MCP.{NodeCaller, Renamed}

  @here ~w(reload_tools deps_bump test_db_reset)
  @reads ~w(agents look transcript screen waits leases cost services service_logs)
  # Each needs a part that no node has yet, or the workstation's checkout or login.
  @not_yet ~w(keep_background service_start)

  @enforce_keys [:mcp, :app, :caller, :fence, :commit, :bound]
  defstruct @enforce_keys

  @typedoc """
  `app`: the app's tools by name, as `CodingAgentFramework.MCP.extensions/3` answers them. `caller`: a function
  that answers the `NodeCaller`, or nil. `fence`: a function of an agent that answers the fence of its
  run, or nil. `commit`: one that answers the commit of its branch, as `CodingAgentFramework.UnitGit.commit/2`.
  `bound`: how long an agent waits for the instance, in ms.
  """
  @type t :: %__MODULE__{
          mcp: GenServer.server(),
          app: %{String.t() => map},
          caller: (-> pid | nil),
          fence: (String.t() -> pos_integer | nil),
          commit: (String.t() -> {:ok, String.t() | nil} | {:refused | :unknown, term}),
          bound: pos_integer
        }

  @doc "Makes the call, and answers what `write` answered, as `CodingAgentFramework.MCP.answer/6`."
  @spec call(t, String.t(), String.t(), map, (term -> written), (-> term)) :: written
        when written: term
  def call(%__MODULE__{} = on, agent, tool, args, write, client) do
    case where(on.app, agent, tool, args) do
      :here -> MCP.answer(on.mcp, agent, tool, args, write, client)
      {:refused, {:not_on_this_host, what}} -> write.(not_here(what))
      {:refused, _} = refused -> write.(refused)
      {:instance, how} -> cross(on, agent, tool, args, how, write, client)
    end
  end

  @doc "Where a call is made, and how while the link is down. `app` is as in `t:t/0`."
  @spec where(map, String.t(), String.t(), map) ::
          :here | {:instance, :read | :moment | :store} | {:refused, term}
  def where(app, agent, tool, args) do
    cond do
      t = app[tool] -> placed(t)
      # `MCP` says of a name that is no tool what it says on the workstation.
      tool in @here or not MCP.own?(tool) -> :here
      # Before anything is stored: the arguments may have a login's code.
      tool in MCP.operator_tools() -> {:refused, :operator_only}
      tool in @not_yet -> not_yet(tool)
      tool == "kill_own" -> if args["run"], do: not_yet("kill_own by run"), else: :here
      tool == "stop_background" and args["agent"] in [nil, agent] -> not_yet("your own #{tool}")
      tool == "unit_git" and args["op"] in ~w(push sync) -> not_yet("unit_git #{args["op"]}")
      tool in @reads -> {:instance, :read}
      MCP.moment?(app, tool, args) -> {:instance, :moment}
      true -> {:instance, :store}
    end
  end

  @doc """
  Makes the call `{tool, args}` under `id`, an id of the caller's own, or joins the one that has it, as
  `CodingAgentFramework.MCP.NodeCaller.take/5` says. With nil in place of the call, the id alone. It waits for the
  outcome up to `wait` ms. For a command (`CodingAgentFramework.MCP.Command`), which reads:

  - `{:over, "ok" | "refused" | "unknown", json}`: the call is over, or it was refused before it was made;
  - `{:open, text}`: it is stored and has no outcome yet. The text says so when the link is down, else it is empty;
  - `{:unmade, text}`: nothing was made, and it may be tried again;
  - `{:unsure, text}`: nobody can say whether it is stored. Ask again under the same id;
  - `{:bad, text}`: the id is out of shape.

  A tool that is made on this host is refused `not_by_command` before anything is stored. That is about where the
  call is recorded, not about rights: it has no row to take up, so a second ask would act twice.
  """
  @spec take(t, String.t(), String.t(), {String.t(), map} | nil, pos_integer, (-> term)) ::
          {:over, String.t(), map} | {:open | :unmade | :unsure | :bad, String.t()}
  def take(%__MODULE__{} = on, agent, id, nil, wait, _client),
    do: heard(join(on, agent, id, nil, wait))

  def take(%__MODULE__{} = on, agent, id, {tool, args}, wait, client) do
    case where(on.app, agent, tool, args) do
      {:instance, how} ->
        case crossing(on, agent, tool, args, how) do
          {:ok, _caller, call} ->
            # Its command is gone, and may have said that nothing was made.
            if match?({:gone, _}, client.()),
              do: heard({:refused, :caller_gone}),
              else: heard(join(on, agent, id, call, wait))

          failed ->
            # An earlier ask may have stored it.
            case join(on, agent, id, nil, wait) do
              {:refused, {:unknown_call, _}} -> heard(failed)
              said -> heard(said)
            end
        end

      :here ->
        known? = is_map_key(on.app, tool) or MCP.own?(tool)
        heard(if known?, do: not_by_command(tool), else: {:refused, Renamed.refusal(tool)})

      {:refused, {:not_on_this_host, what}} ->
        heard(not_here(what))

      refused ->
        heard(refused)
    end
  end

  defp join(on, agent, id, call, wait) do
    case on.caller.() do
      nil -> {:unknown, :no_caller}
      caller -> NodeCaller.take(caller, agent, id, call, wait)
    end
  end

  defp heard({:outcome, json}), do: {:over, json |> Map.keys() |> hd(), json}
  defp heard({:open, _id, nil}), do: {:open, ""}

  defp heard({:open, _id, since}),
    do: {:open, "#{no_link(since)} The call is stored and is made once the link is back."}

  defp heard({:refused, {:link_down, since}}),
    do: {:unmade, "#{no_link(since)} Nothing was made."}

  defp heard({:refused, why}) when why in [:no_link, :caller_gone],
    do: {:unmade, "Nothing was made: #{why}."}

  defp heard({:unknown, {:caller_commit, why}}),
    do: {:unmade, "The commit of your branch can't be read: #{inspect(why)}. Nothing was made."}

  defp heard({:refused, {:bad_id, id}}), do: {:bad, "#{id} is no id of a call."}
  defp heard({:refused, _} = refused), do: {:over, "refused", MCP.json(refused)}
  defp heard({:unknown, why}), do: {:unsure, inspect(why)}

  defp placed(%{place: :node}), do: :here
  defp placed(%{place: nil, name: name}), do: {:refused, {:no_place, name}}
  defp placed(%{moment: true}), do: {:instance, :moment}
  defp placed(_), do: {:instance, :store}

  defp not_yet(what), do: {:refused, {:not_on_this_host, what}}

  defp cross(on, agent, tool, args, how, write, client) do
    case crossing(on, agent, tool, args, how) do
      {:ok, caller, call} ->
        opts = [client: client, write: &write.(said(&1, how)), bound: on.bound]
        NodeCaller.call(caller, call, opts)

      failed ->
        write.(failed)
    end
  end

  defp crossing(on, agent, tool, args, how) do
    # Here too, since a hint on a new name is read from this refusal, and not from the instance's.
    with :ok <- Renamed.arguments(tool, args),
         {:caller, caller} when caller != nil <- {:caller, on.caller.()},
         {:fence, fence} when fence != nil <- {:fence, on.fence.(agent)},
         {:commit, {:ok, commit}} <- {:commit, commit(on, agent, tool)} do
      call = %{agent: agent, fence: fence, tool: tool, args: args, commit: commit}
      {:ok, caller, Map.put(call, :when_down, if(how == :store, do: :store, else: :refuse))}
    else
      {:caller, nil} -> {:refused, :no_link}
      {:fence, nil} -> {:refused, {:no_run, agent}}
      {:commit, {kind, why}} -> {kind, {:caller_commit, why}}
      {:refused, _} = refused -> refused
    end
  end

  # The commit as the call comes. An app's tool alone can ask for it.
  defp commit(on, agent, tool) do
    if match?(%{commit: true}, on.app[tool]) do
      with {:ok, nil} <- on.commit.(agent), do: {:refused, :none}
    else
      {:ok, nil}
    end
  end

  # As `MCP.json/1` said it at the instance. It says the same of the tuple again.
  defp said({:outcome, %{"ok" => value}}, _how), do: {:ok, value}
  defp said({:outcome, %{"refused" => why}}, _how), do: {:refused, why}
  defp said({:outcome, %{"unknown" => why}}, _how), do: {:unknown, why}

  defp said({:later, id, nil}, _how) do
    text = "The outcome of your call `#{id}` comes as a message. Do not make it again."
    {:ok, %{call: id, outcome: :message, text: text}}
  end

  defp said({:later, id, since}, _how) do
    text =
      "#{no_link(since)} Your call `#{id}` is stored and is made once the link is back. " <>
        "Its outcome comes as a message. Do not make it again."

    {:ok, %{call: id, outcome: :message, text: text}}
  end

  defp said({:refused, {:link_down, since}}, how) do
    rest =
      if how == :read,
        do: "Nothing was read. Ask again later.",
        else:
          "Nothing was done, and nothing will be. Look at how things are before you ask again."

    {:refused, %{reason: :link_down, since: time(since), text: "#{no_link(since)} #{rest}"}}
  end

  defp said(other, _how), do: other

  defp not_here(what) do
    text =
      "caf can't do `#{what}` for an agent on this host yet. Nothing was done." <> instead(what)

    {:refused, %{reason: :not_on_this_host, what: what, text: text}}
  end

  # A heavy command on a node is a process of the agent's own.
  defp instead("kill_own by run"), do: " Call `kill_own` with the `pid` of the command instead."
  defp instead(_what), do: ""

  defp not_by_command(tool) do
    text =
      "`#{tool}` is made on this host, where no row keeps its outcome for a command. " <>
        "Call it as a tool. Nothing was done."

    {:refused, %{reason: :not_by_command, tool: tool, text: text}}
  end

  defp no_link(since), do: "This host has no link to caf since #{time(since)}."

  defp time(ms),
    do: ms |> div(1000) |> DateTime.from_unix!() |> DateTime.to_iso8601()
end
