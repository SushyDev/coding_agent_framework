defmodule CodingAgentFramework.TrackerSetup do
  @moduledoc """
  Starts a `Tracker` for a test and waits until it announced every kind of its sources as loaded
  (`tracker:loaded`, F-866), so the test's first call reads rows.
  """

  import CodingAgentFramework.TestHost, only: [scaled: 1]

  @doc """
  Starts a `Tracker` by `start`, a function of its options, and answers it once it is loaded. The
  options' own `notify:` gets every cue but the `tracker:loaded` ones, as the wait takes those.

      tracker = TrackerSetup.loaded([sources: sources], &start_supervised!({Tracker, &1}))
  """
  def loaded(opts, start) do
    {me, ref} = {self(), make_ref()}
    notify = Keyword.get(opts, :notify, fn _ -> :ok end)

    tracker =
      opts
      |> Keyword.put(:notify, fn
        %{topic: "tracker:loaded", part: part} -> send(me, {ref, part})
        cue -> notify.(cue)
      end)
      |> start.()

    for kind <-
          Enum.uniq(for {module, source} <- opts[:sources], do: module.describe(source).kind) do
      receive do
        {^ref, ^kind} -> :ok
      after
        scaled(10_000) -> raise "the Tracker never announced #{inspect(kind)} as loaded"
      end
    end

    tracker
  end
end
