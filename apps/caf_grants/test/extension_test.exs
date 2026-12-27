defmodule CodingAgentFramework.ExtensionTest do
  use ExUnit.Case, async: true

  alias CodingAgentFramework.Extension

  defp check(keys) do
    tool = %{
      name: "kb_find",
      description: "Finds.",
      schema: %{type: "object"},
      call: fn _, _ -> {:ok, []} end
    }

    Extension.check([%{name: "kb", tools: [Map.merge(tool, keys)]}], ["message"], 1_000)
  end

  defp refused(why), do: {:refused, {:extension, "kb", {why, "kb_find"}}}

  test "a tool says where it runs, and one that says nothing is still taken" do
    for place <- [:node, :instance],
        do: assert({:ok, [%{place: ^place, moment: false}]} = check(%{place: place}))

    assert {:ok, [%{place: nil, moment: false}]} = check(%{})

    # A key that is there and empty is a mistake, not a tool that says nothing.
    for bad <- [nil, :host, "node"], do: assert(check(%{place: bad}) == refused(:place))
  end

  test "a call of the moment is one of the instance" do
    assert {:ok, [%{moment: true}]} = check(%{place: :instance, moment: true})
    assert {:ok, [%{moment: true}]} = check(%{moment: true})
    assert check(%{place: :node, moment: true}) == refused(:moment)
    for bad <- [nil, 1, "true"], do: assert(check(%{moment: bad}) == refused(:moment))
  end

  test "a tool about the caller's branch does not name the commit's argument itself" do
    for place <- [:node, :instance],
        do: assert({:ok, [%{commit: true}]} = check(%{place: place, commit: true}))

    assert {:ok, [%{commit: false}]} = check(%{})
    for bad <- [nil, "true"], do: assert(check(%{commit: bad}) == refused(:commit))

    for properties <- [:properties, "properties"], name <- [:caller_commit, "caller_commit"] do
      type = if is_atom(properties), do: :type, else: "type"
      schema = %{type => "object", properties => %{name => %{type: "string"}}}
      assert check(%{commit: true, schema: schema}) == refused(:commit)
      # Without the key the name is the tool's own.
      assert {:ok, [_]} = check(%{schema: schema})
    end

    schema = %{type: "object", properties: %{commit: %{type: "string"}}}
    assert {:ok, [_]} = check(%{commit: true, schema: schema})
  end

  test "a tool on the node has no later answer" do
    later = fn _ -> true end
    assert {:ok, [%{later: ^later}]} = check(%{place: :instance, later: later})
    assert {:ok, [%{later: ^later}]} = check(%{later: later})
    assert check(%{place: :node, later: later}) == refused(:later)
  end
end
