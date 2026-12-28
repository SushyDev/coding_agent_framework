defmodule CodingAgentFramework.NodeRules do
  @moduledoc """
  What decides a tool call on another host's node (F-891, unit 5): the app's `pre_tool_use`, and
  around it what the framework adds there. A pure module; `Intake` calls it for each call.

  On an instance a move's drain may hold a call. A node has no `Mover`, so that is not there. Instead:

  - a call the app says it decides from the instance's state (`ToolHooks`' `reads_instance/2`) is
    decided there: the node asks the instance (`CodingAgentFramework.HostRules`);
  - a heavy command is rewritten to its wrapper, as on an instance. The wrapper asks this node, and gets
    its lease from the instance for this host, whatever host the app's list names. One of another
    class is denied, as it has no lease here yet. So is one that the app would ask a person about. The
    command that the app corrects the call to is judged too, wherever its rule ran. One that already begins with
    the wrapper goes through as it is: the wrapper asks for its lease;
  - a background command without its stdin closed is denied, as on an instance
    (`Intake.Background`).

  A rule that raises raises through here. `Intake` takes that as a refusal on a node (`closed:`),
  where the instance's own wrappers take it as `:pass`.
  """

  alias CodingAgentFramework.{Intake, Runs, ToolHooks}

  @no_lease "This command takes no lease on this host yet, so it does not run here. Do not repeat it. " <>
              "Tell your main agent what you need to run."

  @doc """
  The `pre_tool_use` callback of a node's `Intake`: `hooks` is the config's `tool_hooks`, `part`
  its lookup of the live parts, `runs` the app's heavy commands, and `ask` gives the instance's
  decision on an event.

      iex> {:ok, runs} = CodingAgentFramework.Runs.new("/srv/caf",
      ...>   CodingAgentFramework.TestHost.programs(),
      ...>   [%{match: "^make", class: :heavy}, %{match: "^land", class: :landing}])
      iex> ask = fn _event -> :pass end
      iex> pre = CodingAgentFramework.NodeRules.pre_tool_use(nil, fn _ -> nil end, runs, ask)
      iex> pre.(%{tool_name: "Bash", tool_input: %{"command" => "ls"}})
      :pass
      iex> call = %{tool_name: "Bash", tool_use_id: "toolu_1", agent: "app-fix"}
      iex> {:allow, updated_input: %{"command" => c}} =
      ...>   pre.(Map.put(call, :tool_input, %{"command" => "make it"}))
      iex> c
      "'/srv/caf/bin/caf-run' heavy 'toolu_1' 'app-fix' -- 'make it'"
      iex> {:ok, any} = CodingAgentFramework.Runs.new("/srv/caf",
      ...>   CodingAgentFramework.TestHost.programs(), [%{match: "^.*make", class: :heavy}])
      iex> again = Map.put(call, :tool_input, %{"command" => c})
      iex> CodingAgentFramework.NodeRules.pre_tool_use(nil, fn _ -> nil end, any, ask).(again)
      :pass
      iex> {:deny, "This command takes no lease" <> _} =
      ...>   pre.(Map.put(call, :tool_input, %{"command" => "land it"}))
      iex> :ok
      :ok
  """
  @spec pre_tool_use({module, term} | nil, ToolHooks.part(), Runs.t(), (map -> term)) ::
          (map -> term)
  def pre_tool_use(hooks, part, %Runs{} = runs, ask) do
    rule = ToolHooks.callbacks(hooks, part)[:pre_tool_use]

    fn event ->
      answer =
        cond do
          ToolHooks.reads_instance?(hooks, event) -> ask.(event)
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
         false <- Runs.under_wrapper?(runs, command),
         {:ok, class, _host} <- Runs.place(runs, command) do
      (class == :heavy && Runs.here(runs, event, answer)) || {:deny, @no_lease}
    else
      _ -> answer
    end
  end

  defp heavy(_runs, _event, answer), do: answer

  # The input the call would run with.
  defp input(event, {word, opts}) when word in [:allow, :ask, :pass] and is_list(opts),
    do: (Keyword.keyword?(opts) && opts[:updated_input]) || event.tool_input

  defp input(event, _answer), do: event.tool_input
end
