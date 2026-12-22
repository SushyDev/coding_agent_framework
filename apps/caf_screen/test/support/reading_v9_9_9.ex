defmodule CodingAgentFramework.Screen.Reading.V9_9_9 do
  @moduledoc """
  A release for tests alone: 2.1.322's reading with no redraw key, as a release whose captures
  never showed one (F-548). `Screen` finds a reading by its name, so it is here, compiled into
  every test VM that loads `caf_screen`: a test of any app reads `9.9.9` the same whether its app
  runs alone or the whole umbrella runs in one VM (F-770).
  """
  def reading, do: %{CodingAgentFramework.Screen.Reading.V2_1_322.reading() | redraw: nil}
end
