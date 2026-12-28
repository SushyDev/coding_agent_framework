defmodule CodingAgentFramework.LinkConnectionTest do
  # The name of a connection, and what a side says that it knows (`model/tla/HostIdle.tla`, rules 4 and 7).
  use ExUnit.Case, async: true

  import CodingAgentFramework.LinkPair

  alias CodingAgentFramework.Link

  defp both(pair) do
    {:ok, here} = Link.connection(pair.link)
    {:ok, there} = Link.Node.connection(pair.node)
    {here, there}
  end

  # The hello that comes next, as a side of a release before the names says it, or with other fields.
  defp hello(pair, from, to, change) do
    # It has said its line once it answers.
    state(pair, from)
    {from, to} = {pair[from], pair[to]}
    assert_received {:link_out, ^from, line}
    %{"hello" => hello} = JSON.decode!(line)
    send(to, {:link_in, self(), JSON.encode!(%{hello: change.(hello)})})
  end

  defp older(hello), do: Map.drop(hello, ["name", "knows"])

  test "both sides have the instance's name for the connection, and another one for the next" do
    pair = start()
    assert both(pair) == {nil, nil}

    pair |> connect() |> carry_all()
    assert {%{name: name}, %{name: name}} = both(pair)
    assert is_binary(name)

    connect(pair)
    # The name of the connection before is no name of this one.
    assert both(pair) == {nil, nil}
    carry_all(pair)
    assert {%{name: next}, %{name: next}} = both(pair)
    assert is_binary(next) and next != name
  end

  test "after a restart of a side the connection has another name" do
    pair = start()
    pair |> connect() |> carry_all()
    {%{name: name}, _} = both(pair)

    pair = restart(pair, :link)
    pair |> connect() |> carry_all()
    assert {%{name: next}, %{name: next}} = both(pair)
    assert next != name
  end

  test "each side reads what the other one knows" do
    pair = start(knows: ["here"])
    stop_supervised!(:node)
    pair = pair |> put_in([:opts, :node, :knows], ["own_end"]) |> run(:node)
    pair |> connect() |> carry_all()
    assert {%{knows: ["own_end"]}, %{knows: ["here"]}} = both(pair)
  end

  test "a node of a release before the names knows nothing, and its link is up" do
    pair = connect(start())
    hello(pair, :node, :link, &older/1)
    assert state(pair, :link) == :up
    assert {:ok, %{name: name, knows: []}} = Link.connection(pair.link)
    assert is_binary(name)
  end

  test "an instance of a release before the names gives no name, and the node's link is up" do
    pair = connect(start())
    carry(pair)
    hello(pair, :link, :node, &older/1)
    assert state(pair, :node) == :up
    assert Link.Node.connection(pair.node) == {:ok, %{name: nil, knows: []}}
  end

  test "a name that is no text is none" do
    pair = connect(start())
    carry(pair)
    hello(pair, :link, :node, &Map.merge(&1, %{"name" => 7, "knows" => "own_end"}))
    assert Link.Node.connection(pair.node) == {:ok, %{name: nil, knows: []}}
  end
end
