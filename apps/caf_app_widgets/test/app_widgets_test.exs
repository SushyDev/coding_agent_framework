defmodule CodingAgentFramework.AppWidgetsTest do
  # The app widgets table (F-479): a post and its read back, one widget per ref, and each
  # field out of shape refused by name.
  use ExUnit.Case, async: true

  alias CodingAgentFramework.AppWidgets

  doctest AppWidgets

  setup do
    %{path: Path.join(CodingAgentFramework.TestHost.test_dir(), "caf.db")}
  end

  defp widget(at, kind, fields \\ %{}), do: Map.merge(%{at: at, kind: kind, data: %{}}, fields)

  test "posts read back by id, and by time newest first", %{path: path} do
    assert {:ok, :posted} = AppWidgets.post(path, "a", widget(30, "show.landed"))
    assert {:ok, :posted} = AppWidgets.post(path, "a", widget(10, "show.proof"))
    assert {:ok, :posted} = AppWidgets.post(path, "b", widget(20, "show.run"))

    assert {:ok, %{widgets: by_id, top: 3}} = AppWidgets.read(path, "a", {:after, 0, 10})
    assert [{1, "show.landed", 30}, {2, "show.proof", 10}] = shape(by_id)

    assert {:ok, %{widgets: by_time}} = AppWidgets.read(path, "a", {:before, nil, nil, nil, 10})
    assert [{1, "show.landed", 30}, {2, "show.proof", 10}] = shape(by_time)

    # Below `{30, 1}` by time, of an id up to 2, at 0 or later.
    assert {:ok, %{widgets: below}} = AppWidgets.read(path, "a", {:before, 2, {30, 1}, 0, 10})
    assert [{2, "show.proof", 10}] = shape(below)

    assert {:ok, %{widgets: [_], top: 3}} = AppWidgets.read(path, "a", {:after, 1, 10})
    assert {:ok, %{widgets: [], top: 3}} = AppWidgets.read(path, "c", {:after, 0, 10})
  end

  test "the same ref posted twice is one widget; with no ref each post is its own", %{path: path} do
    w = widget(5, "show.proof", %{ref: "proof-9", data: %{"claim" => "first"}})
    assert {:ok, :posted} = AppWidgets.post(path, "a", w)
    assert {:ok, :already} = AppWidgets.post(path, "a", %{w | data: %{"claim" => "second"}})
    # A ref is the agent's own: another agent's widget of that ref is another widget.
    assert {:ok, :posted} = AppWidgets.post(path, "b", w)

    assert {:ok, :posted} = AppWidgets.post(path, "a", widget(6, "show.run"))
    assert {:ok, :posted} = AppWidgets.post(path, "a", widget(6, "show.run"))

    assert {:ok, %{widgets: [first | rest]}} = AppWidgets.read(path, "a", {:after, 0, 10})
    assert %{ref: "proof-9", data: %{"claim" => "first"}, source: "app"} = first.widget
    assert [nil, nil] = Enum.map(rest, & &1.widget.ref)
  end

  test "each field out of shape is refused by name, and nothing is written", %{path: path} do
    ok = widget(1, "show.run")

    for {agent, w, field} <- [
          {"", ok, :agent},
          {nil, ok, :agent},
          {"a", %{ok | kind: "delivery.msg"}, :kind},
          {"a", %{ok | kind: "show."}, :kind},
          {"a", %{ok | kind: :show}, :kind},
          {"a", %{ok | kind: "show." <> String.duplicate("k", 60)}, :kind},
          {"a", %{ok | kind: "show.Run Ended"}, :kind},
          {"a", %{ok | at: -1}, :at},
          {"a", %{ok | at: 9_223_372_036_854_775_808}, :at},
          {"a", %{ok | at: "now"}, :at},
          {"a", Map.put(ok, :ref, ""), :ref},
          {"a", Map.put(ok, :ref, String.duplicate("r", 129)), :ref},
          {"a", Map.put(ok, :ref, 7), :ref},
          {"a", %{ok | data: [1]}, :data},
          {"a", %{ok | data: %{when: ~D[2026-12-07]}}, :data},
          {"a", %{ok | data: %{pid: self()}}, :data},
          {"a", %{ok | data: %{"t" => <<255>>}}, :data},
          {"a", %{ok | data: %{"t" => String.duplicate("x", 4_096)}}, :data},
          {"a", %{at: 1, kind: "show.run"}, :widget},
          {"a", "show.run", :widget}
        ] do
      assert {:refused, {:bad, ^field}} = AppWidgets.post(path, agent, w), inspect(w)
    end

    refute File.exists?(path)
  end

  defp shape(widgets), do: for(%{id: id, widget: w} <- widgets, do: {id, w.kind, w.at})
end
