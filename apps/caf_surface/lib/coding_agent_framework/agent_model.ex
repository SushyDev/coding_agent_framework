defmodule CodingAgentFramework.AgentModel do
  @moduledoc """
  The framework's `PreToolUse` check of a subagent's model (F-915): an `Agent` call that names a
  model of the config's `refused_models` is denied, and the text names the model and says what to
  send. An older Claude Code calls the tool `Task`.

  It is judged as every other model is, by `CodingAgentFramework.ClaudeCLI.allowed/2`, and on an
  instance and a node alike. A pure function; the next callback is its caller's.

  The hook sees only the call. So these are not judged: a call with no `model`, which runs on the
  main agent's model, on one that the agent's definition file names, or on one of the environment;
  and what a workflow's script starts. On an instance, a hook that gives no answer in time lets the
  call through. On a node it is refused.
  """

  alias CodingAgentFramework.ClaudeCLI

  @doc """
  The `pre_tool_use` callback that denies a refused model and else asks `then`. The call is judged
  before `then` is asked, and the input that `then` changes it to is judged after.

      iex> pre = CodingAgentFramework.AgentModel.pre_tool_use(["fable"], fn _event -> :allow end)
      iex> pre.(%{tool_name: "Agent", tool_input: %{"model" => "opus"}})
      :allow
      iex> pre.(%{tool_name: "Agent", tool_input: %{"model" => "fable"}})
      {:deny, "The model fable is not allowed here, so no agent was started. " <>
        "Leave `model` out, or name another."}
  """
  @spec pre_tool_use([String.t()], (map -> term)) :: (map -> term)
  def pre_tool_use(refused, then) do
    fn event ->
      with :ok <- check(refused, event, event.tool_input) do
        answer = then.(event)
        with :ok <- check(refused, event, changed(answer)), do: answer
      end
    end
  end

  defp check(refused, %{tool_name: tool}, %{"model" => model}) when tool in ["Agent", "Task"] do
    case ClaudeCLI.allowed(model, refused) do
      :ok ->
        :ok

      {:refused, {:model_refused, name}} ->
        {:deny,
         "The model #{name} is not allowed here, so no agent was started. " <>
           "Leave `model` out, or name another."}
    end
  end

  defp check(_refused, _event, _input), do: :ok

  defp changed({:allow, opts}) when is_list(opts),
    do: if(Keyword.keyword?(opts), do: opts[:updated_input])

  defp changed(_answer), do: nil
end
