defmodule CodingAgentFramework.StopShellsMeasureTest do
  # What one look at the tree costs for a session of 2,000 `Stop` rows, each listing one shell
  # beside a message of 2 KB (F-935). It prints its numbers and asserts no time.
  use ExUnit.Case, async: false

  alias CodingAgentFramework.{TestHost, Tracker, TrackerSetup}
  alias CodingAgentFramework.Tracker.Fold

  @moduletag :measure
  @rows 2_000

  defmodule Memory do
    @moduledoc false
    @behaviour CodingAgentFramework.Tracker.Source

    @impl true
    def open(opts), do: {:ok, opts[:rows]}

    @impl true
    def describe(opts), do: Map.new(Keyword.take(opts, [:topic, :scope, :kind]))

    @impl true
    def read(rows, :all), do: {:ok, %{read_at: 1, rows: rows.()}}
    def read(_rows, _ids), do: {:ok, %{read_at: 1, rows: []}}
  end

  defp agent do
    base = %{id: 1, host: "h", name: "main", kind: "main", parent: nil, project: "app"}
    Map.merge(base, %{account: "a", status: "running", session_id: "s1"})
  end

  defp stop(i) do
    said = String.duplicate("word ", 410)
    task = %{id: "b#{div(i, 10)}", type: "shell", status: "running", command: "sleep 30"}
    data = JSON.encode!(%{last_assistant_message: said, background_tasks: [task]})
    %{id: i, account: "a", session_id: "s1", event: "Stop", written_at: i, data: data}
  end

  defp stops, do: Enum.map(1..@rows, &stop/1)
  defp reductions(pid), do: pid |> Process.info(:reductions) |> elem(1)

  test "one look at a session of many Stop rows" do
    sources = [
      {Memory,
       topic: "sessions:h", scope: {"h", "agents"}, kind: :agents, rows: &__MODULE__.main/0},
      {Memory, topic: "intake:h:a", scope: {"h", "a"}, kind: :events, rows: &__MODULE__.rows/0}
    ]

    t = TrackerSetup.loaded([sources: sources, timer: false], &start_supervised!({Tracker, &1}))
    say = &IO.puts("measure #{@rows} Stop rows: #{&1}: #{&2}")
    say.("load", inspect(TestHost.read_load!()))

    assert {:ok, %{agents: [%{background: %{count: 1, since: 2_000}}]}} = Tracker.agents(t)
    before = reductions(t)
    times = for _ <- 1..9, do: elem(:timer.tc(fn -> {:ok, _} = Tracker.agents(t) end), 0)
    say.("one look", "#{div(reductions(t) - before, 9)} reductions")
    say.("one look, median", "#{Enum.at(Enum.sort(times), 4)} us")

    :erlang.garbage_collect(t)
    {:binary, held} = Process.info(t, :binary)
    say.("binaries the view holds", "#{held |> Enum.uniq() |> Enum.sum_by(&elem(&1, 1))} bytes")

    # What the first read of these rows costs in the fold, paid once.
    rows = stops()
    fold = Fold.source(Fold.new(), "intake:h:a", {"h", "a"}, :events)
    before = reductions(self())
    read = fn -> Fold.read(fold, "intake:h:a", :all, {:ok, %{read_at: 1, rows: rows}}) end
    {us, _} = :timer.tc(read)
    say.("the first read's fold", "#{reductions(self()) - before} reductions, #{us} us")
  end

  # The rows are made in the reader, so no other process holds their bodies for the view.
  def main, do: [agent()]
  def rows, do: stops()
end
