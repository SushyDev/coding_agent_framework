defmodule CodingAgentFramework.Jobs.RunWriteMeasureTest do
  # What `jobs_run` costs a write and saves a read (F-905), on a table of 10,000 rows, a live
  # host's size: each job's row is written about four times. The two forms run in turn on one
  # file each, so the host's load weighs on both.
  use ExUnit.Case, async: false

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Jobs.Table
  alias CodingAgentFramework.{Reader, Store}

  @moduletag :measure
  @moduletag timeout: 600_000

  test "a write and a run's read, with and without jobs_run" do
    dbs =
      for form <- [:without, :with] do
        {:ok, db} = Table.open(Path.join(test_dir(), "#{form}.db"))
        Store.transaction(db, fn -> for n <- 1..10_000, do: Table.put(db, row(n)) end)
        if form == :without, do: Store.query(db, "DROP INDEX jobs_run", [])
        {form, db}
      end

    times =
      for round <- 1..400, {form, db} <- dbs, reduce: %{} do
        times ->
          n = rem(round * 7919, 10_000) + 1
          put = us(fn -> Table.put(db, row(n)) end)
          read = us(fn -> [_ | _] = Table.of_run(db, "run-#{div(n, 3)}") end)

          times
          |> Map.update({:write, form}, [put], &[put | &1])
          |> Map.update({:read, form}, [read], &[read | &1])
      end

    for {what, us} <- Enum.sort(times) do
      us = Enum.sort(us)
      IO.puts("#{inspect(what)}: median #{Enum.at(us, 200)} µs, p95 #{Enum.at(us, 380)} µs")
    end

    # What the `Tracker` reads for a job's cue: every row before F-905, the one it names since.
    for ids <- [:all, ["job-7"]] do
      read = fn -> {:ok, _} = Reader.source_read(Table.meta(), dbs[:with], [host: "h"], ids) end
      us = Enum.sort(for _ <- 1..21, do: us(read))
      IO.puts("tracker #{inspect(ids)}: median #{Enum.at(us, 10)} µs")
    end
  end

  defp row(n) do
    %{id: "job-#{n}", run: "run-#{div(n, 3)}", host: "h", project: "p", name: "w"}
    |> Map.merge(%{state: "exited", late: "told", argv: String.duplicate("a", 300)})
  end

  defp us(fun), do: fun |> :timer.tc() |> elem(0)
end
