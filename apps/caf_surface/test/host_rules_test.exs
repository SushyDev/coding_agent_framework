defmodule CodingAgentFramework.HostRulesTest do
  # What crosses for a rule that runs at the instance, as JSON does it, and what each end denies.
  use ExUnit.Case, async: true

  doctest CodingAgentFramework.HostRules

  alias CodingAgentFramework.HostRules

  @of %{"agent" => "d1", "tool_name" => "Bash", "tool_input" => %{"command" => "x"}, "fence" => 1}

  # The answer of `rule`, as the node has it.
  defp crossed(answer) do
    %{"rule" => fun} = HostRules.answers(fn _event -> answer end, fn "d1" -> 1 end)

    case fun.(@of) do
      {:ok, map} -> {:ok, map |> JSON.encode!() |> JSON.decode!()}
      {:refused, map} -> {:refused, {:said, map |> JSON.encode!() |> JSON.decode!()}}
    end
  end

  test "each decision a rule may answer comes over as it was" do
    input = %{"command" => "y"}

    for answer <- [
          :allow,
          :ask,
          :pass,
          {:deny, "no"},
          {:deny, "no", additional_context: "a fact"},
          {:allow, updated_input: input, additional_context: "a fact"},
          {:ask, updated_input: input},
          {:pass, updated_input: input}
        ] do
      assert answer |> crossed() |> HostRules.decision() == answer
    end
  end

  test "an answer that is no decision is a deny" do
    for answer <- [nil, :other, {:deny, 1}, {:allow, [1]}, {:allow, unknown: 1}] do
      assert {:deny, "The rule for this call failed" <> _} =
               answer |> crossed() |> HostRules.decision()
    end

    assert {:deny, _} = HostRules.decision({:ok, %{"word" => "of a later release"}})
  end

  test "RunsOnWord: a call with no answer is denied, and its text says what to do" do
    for {answer, says} <- [
          {{:unknown, :cut}, "send it again"},
          {{:unknown, {:timeout, 4_500}}, "send it again"},
          {{:refused, :no_link}, "send it again"},
          {{:refused, :busy}, "send it again"},
          {{:refused, :no_reads}, "send it again"},
          {{:refused, :unknown_read}, "Do not repeat it"},
          {{:refused, {:too_large, 300_000, 262_144}}, "in parts"},
          {{:refused, {:said, %{"read" => "too_large"}}}, "in parts"},
          {{:refused, {:said, %{"read" => "failed"}}}, "Do not repeat it"}
        ] do
      assert {:deny, text} = HostRules.decision(answer)
      assert text =~ says
    end
  end

  test "an agent whose run the instance did not order is asked for nothing" do
    event = %{agent: "d1", tool_name: "Bash", tool_input: %{}}
    assert {:deny, "This rule reads state" <> _} = HostRules.ask(self(), event, nil, 1)
    refute_received _
  end
end
