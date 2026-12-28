defmodule CodingAgentFramework.MCPJSONTest do
  # F-771: an answer becomes JSON for every term, so an act that was done is never answered
  # with an error the agent may take as "not done".
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias CodingAgentFramework.Logins.Secret
  alias CodingAgentFramework.MCP

  doctest CodingAgentFramework.MCP, only: [json: 1]

  defmodule Open do
    @moduledoc false
    defstruct [:value]
  end

  test "a time is its ISO text; any other struct its inspect, which hides what it hides" do
    assert MCP.json(~U[2026-12-22 06:00:00Z]) == "2026-12-22T06:00:00Z"
    assert MCP.json(~N[2026-12-22 06:00:00]) == "2026-12-22T06:00:00"
    assert MCP.json(~D[2026-12-22]) == "2026-12-22"
    assert MCP.json(~T[06:00:00]) == "06:00:00"
    assert MCP.json(Duration.new!(minute: 5)) == "PT5M"

    hidden = MCP.json(%Secret{value: "s3cret"})
    assert hidden =~ "Secret" and not (hidden =~ "s3cret")
    assert MCP.json(%Open{value: 1}) == inspect(%Open{value: 1})
    assert MCP.json({:ok, %{at: ~D[2026-12-22]}}) == %{"ok" => %{"at" => "2026-12-22"}}
  end

  test "bytes that are not UTF-8, an improper list and the terms of a process" do
    assert MCP.json(<<"ab", 0xFF>>) == "ab�"
    assert MCP.json(<<1::3>>) == inspect(<<1::3>>)
    assert MCP.json([1, :a | "t"]) == [1, "a", "t"]
    assert MCP.json([1 | 2]) == [1, 2]

    for term <- [self(), make_ref(), fn -> :ok end, hd(Port.list())],
        do: assert(MCP.json(term) == inspect(term))
  end

  test "keys that become one string are each kept: a string's first, then in term order" do
    assert MCP.json(%{:a => 1, "a" => 2}) == %{"a" => 2, "a (2)" => 1}
    assert MCP.json(%{:a => 1, "a" => 2, "a (2)" => 3}) == %{"a" => 2, "a (2)" => 3, "a (3)" => 1}
    assert MCP.json(%{1 => :x, {:k, 2} => :y}) == %{"1" => "x", ~s(["k",2]) => "y"}
    assert MCP.json(%{%{} => 1, [] => 2}) == %{"{}" => 1, "[]" => 2}
  end

  defp leaf do
    one_of([
      integer(),
      float(),
      boolean(),
      constant(nil),
      atom(:alphanumeric),
      string(:printable),
      binary(),
      bitstring(),
      member_of([
        ~U[2026-12-22 06:00:00Z],
        ~D[2026-12-22],
        Duration.new!(second: 1),
        %Secret{value: "s3cret"},
        %Open{value: <<0xFF>>},
        URI.parse("https://user:pass@host/"),
        self(),
        make_ref(),
        fn -> :ok end
      ])
    ])
  end

  defp any_term do
    tree(leaf(), fn child ->
      one_of([
        list_of(child, max_length: 4),
        tuple({child, child}),
        tuple({member_of([:ok, :refused, :unknown]), child}),
        map_of(one_of([child, atom(:alphanumeric), string(:alphanumeric)]), child, max_length: 4),
        map({list_of(child, min_length: 1, max_length: 3), child}, fn {l, tail} ->
          l ++ tail
        end)
      ])
    end)
  end

  # F-1009: what a refused start of a service answers when its copy's sync was cut.
  test "a sync cut at its bound keeps its step, and the steps before it in order" do
    why = {:timeout, %{ms: 59_613, step: :reset, took: [head: 41, index: 160]}}
    data = MCP.json({:refused, {:sync, why}})

    named = %{"ms" => 59_613, "step" => "reset", "took" => [["head", 41], ["index", 160]]}
    assert data == %{"refused" => ["sync", ["timeout", named]]}
    assert JSON.decode!(JSON.encode!(data)) == data
  end

  property "json/1 then encode never raises, and decodes to what json/1 gave" do
    check all(t <- any_term(), max_runs: 500) do
      data = MCP.json(t)
      assert JSON.decode!(JSON.encode!(data)) == data
    end
  end
end
