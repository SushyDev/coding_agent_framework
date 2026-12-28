defmodule CodingAgentFramework.HostSeats.EndedNamesMeasureTest do
  @moduledoc """
  What `HostSeats.ended_names/3` costs with 3,000 ended agents here, 300 on one host and 3 on another (F-891).
  Run it with `mix test --only measure`.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{HostSeats, Store}
  alias CodingAgentFramework.Sessions.Table

  @moduletag :measure

  test "ended_names at 3,000 ended agents" do
    path = Path.join(test_dir(), "store.db")
    {:ok, _} = Table.open(path)
    {:ok, db} = HostSeats.open(path)

    Store.transaction(db, fn ->
      for n <- 1..3_000 do
        row = [name: "here-#{n}", host: "ws", kind: "delegate", parent: "main", status: "ended"]
        row = row ++ [project: "app", socket: "s#{n}", started_at: 1, updated_at: 1]
        Store.insert(db, "agents", row)
      end

      for {host, many} <- [{"mac", 300}, {"box", 3}], n <- 1..many do
        row = [project: "app", agent: "#{host}-#{n}", branch: "fix/#{n}", host: host, fence: 1]
        row = row ++ [parent: "main", base: "b", state: "over", body: "{}", at: 1, since: 1]
        Store.insert(db, "host_seats", row)
      end
    end)

    for {of, count} <- [
          {:all, 3_303},
          {{:host, "mac"}, 300},
          {{:host, "box"}, 3},
          {{:names, ["here-7"]}, 1}
        ] do
      read = fn -> HostSeats.ended_names(db, "ws", of) end
      assert length(read.()) == count
      us = for(_ <- 1..50, do: elem(:timer.tc(read), 0)) |> Enum.sort() |> Enum.at(25)
      IO.puts("ended_names #{inspect(of)}: #{count} names, median #{us} us")
    end
  end
end
