defmodule CodingAgentFramework.Tracker.Loader do
  @moduledoc """
  The one process that reads a `Tracker`'s sources in full, so neither a start nor a call waits on
  those reads (F-866, `TrackerCue.tla`). It opens a connection of its own to each source, reads
  them one at a time in the order given, sends each outcome to the `Tracker`, and ends. It is
  linked: it ends with the `Tracker`, which traps its exit and never starts another by itself.
  """

  @doc """
  Starts the loader of `sources`, each `{topic, module, opts}`. For each the calling process gets
  `{:loaded, loader, topic, outcome, us}`, `us` being the time its open and its read took.
  """
  @spec start_link([{String.t(), module, keyword}]) :: pid
  def start_link(sources) do
    tracker = self()

    spawn_link(fn ->
      for {topic, module, opts} <- sources do
        began = System.monotonic_time(:microsecond)
        outcome = read(module, opts)
        us = System.monotonic_time(:microsecond) - began
        send(tracker, {:loaded, self(), topic, outcome, us})
      end
    end)
  end

  defp read(module, opts) do
    case module.open(opts) do
      {:ok, source} -> module.read(source, :all)
      other -> {:unknown, other}
    end
  rescue
    e -> {:unknown, {:raised, Exception.message(e)}}
  end
end
