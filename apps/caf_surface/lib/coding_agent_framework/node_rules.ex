defmodule CodingAgentFramework.NodeRules do
  @moduledoc """
  What decides a tool call on another host's node (F-891, unit 5): the app's `pre_tool_use`, and
  around it what the framework adds there. A pure module; `Intake` calls it for each call.

  On an instance a heavy command is rewritten to take its lease, and a move's drain may hold a
  call. A node has no `Scheduler` and no `Mover`, so neither is there. Instead:

  - a call the app says it decides from the instance's state (`ToolHooks`' `reads_instance/2`) is
    denied before its rule runs, as a node cannot ask the instance in a hook yet;
  - a heavy command is denied, as it would run without a lease. The one the app corrects the call
    to is judged too;
  - a background command without its stdin closed is denied, as on an instance
    (`Intake.Background`).

  A rule that raises raises through here. `Intake` takes that as a refusal on a node (`closed:`),
  where the instance's own wrappers take it as `:pass`.
  """

  alias CodingAgentFramework.{Intake, Runs, ToolHooks}

  @heavy "A heavy command does not run on this host yet, as it takes no lease here. Do not repeat it. " <>
           "Tell your main agent what you need to run."
  @instance "This rule reads state that this host does not have, so the call is denied here. " <>
              "Do not repeat it. Tell your main agent what you need."

  @doc """
  The `pre_tool_use` callback of a node's `Intake`: `hooks` is the config's `tool_hooks`, `part`
  its lookup of the live parts, and `runs` the app's heavy commands.

      iex> {:ok, runs} = CodingAgentFramework.Runs.new("/srv/caf",
      ...>   CodingAgentFramework.TestHost.programs(), [%{match: "^make", class: :heavy}])
      iex> pre = CodingAgentFramework.NodeRules.pre_tool_use(nil, fn _ -> nil end, runs)
      iex> pre.(%{tool_name: "Bash", tool_input: %{"command" => "ls"}})
      :pass
      iex> {:deny, "A heavy command" <> _} =
      ...>   pre.(%{tool_name: "Bash", tool_input: %{"command" => "make it"}})
      iex> :ok
      :ok
  """
  @spec pre_tool_use({module, term} | nil, ToolHooks.part(), Runs.t()) :: (map -> term)
  def pre_tool_use(hooks, part, %Runs{} = runs) do
    rule = ToolHooks.callbacks(hooks, part)[:pre_tool_use]

    fn event ->
      answer =
        cond do
          ToolHooks.reads_instance?(hooks, event) -> {:deny, @instance}
          rule -> rule.(event)
          true -> :pass
        end

      Intake.Background.check(event, heavy(runs, event, answer))
    end
  end

  # Any answer but a deny may let the call run, `:ask` too.
  defp heavy(_runs, _event, {:deny, _} = deny), do: deny

  defp heavy(runs, %{tool_name: "Bash"} = event, answer) do
    with %{"command" => command} when is_binary(command) <- input(event, answer),
         {:ok, _class, _host} <- Runs.place(runs, command) do
      {:deny, @heavy}
    else
      _ -> answer
    end
  end

  defp heavy(_runs, _event, answer), do: answer

  # The input the call would run with.
  defp input(event, {:allow, opts}) when is_list(opts),
    do: (Keyword.keyword?(opts) && opts[:updated_input]) || event.tool_input

  defp input(event, _answer), do: event.tool_input
end
