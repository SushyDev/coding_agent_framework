defmodule CodingAgentFramework.AgentModelTest do
  @moduledoc "The check of a subagent's model (F-915), a pure function."
  use ExUnit.Case, async: true

  alias CodingAgentFramework.AgentModel

  doctest AgentModel

  defp agent(input, tool \\ "Agent"), do: %{tool_name: tool, tool_input: input}

  test "a refused model is denied by name, before the next callback is asked" do
    me = self()
    pre = AgentModel.pre_tool_use(["fable"], %{}, &send(me, {:asked, &1}))

    for tool <- ["Agent", "Task"], model <- ["fable", "claude-fable-5-2", "Fable[1m]"] do
      assert {:deny, text} = pre.(agent(%{"model" => model}, tool))
      assert text =~ "The model #{model} is not allowed here"
      assert text =~ "Leave `model` out, or name another."
    end

    refute_received {:asked, _}
  end

  # F-1054
  test "an old id is denied, and the text names the one to use" do
    replaced = %{"claude-opus-5-5" => "claude-opus-5-6"}
    pre = AgentModel.pre_tool_use([], replaced, fn _ -> :allow end)
    assert {:deny, text} = pre.(agent(%{"model" => "claude-opus-5-5[1m]"}))
    assert text =~ "claude-opus-5-5[1m] is replaced here by claude-opus-5-6[1m]"

    for model <- ["claude-opus-5-6", "opus"],
        do: assert(pre.(agent(%{"model" => model})) == :allow)
  end

  test "any other call has the next callback's answer" do
    pre = AgentModel.pre_tool_use(["fable"], %{}, fn _ -> {:deny, "The app's."} end)

    for event <- [
          agent(%{"model" => "claude-opus-5-6"}),
          agent(%{"prompt" => "Ask fable."}),
          agent(%{"model" => nil}),
          agent(nil),
          agent(%{"model" => "fable"}, "Bash")
        ],
        do: assert(pre.(event) == {:deny, "The app's."})
  end

  test "an input the next callback changed is judged too" do
    change = &AgentModel.pre_tool_use(["fable"], %{}, fn _ -> {:allow, updated_input: &1} end)
    call = agent(%{"model" => "opus"})
    assert {:deny, "The model fable " <> _} = change.(%{"model" => "fable"}).(call)
    assert {:allow, updated_input: %{}} = change.(%{}).(call)
  end
end
