defmodule CodingAgentFramework.FeedsMeasureTest do
  # What the feed of agents costs (F-755d): a snapshot and a read above a position at 1,000
  # rows, the time from a write to its batch, and how many upserts one agent's change makes
  # when its name has 20 older delegate rows. It prints its numbers and asserts no time.
  # Not a gate: `mix test --only measure test/feeds_measure_test.exs`.
  use ExUnit.Case, async: true

  alias CodingAgentFramework.{Delegates, Feeds, Sessions, TestHost}
  alias CodingAgentFramework.Feeds.Agents

  @moduletag :measure

  setup do
    path = Path.join(TestHost.test_dir(), "#{System.unique_integer([:positive])}.db")
    {:ok, agents} = Sessions.Table.open(path)
    {:ok, delegates} = Delegates.Table.open(path)
    names = :"feeds_measure_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :unique, name: names})
    %{path: path, agents: agents, delegates: delegates, names: names}
  end

  defp agent(ctx, name, project),
    do:
      Sessions.Table.starting(ctx.agents, %{
        host: "h",
        name: name,
        socket: name,
        role: "delegate",
        project: project
      })

  defp delegate(ctx, name) do
    start = %{
      host: "h",
      name: name,
      branch: "unit/x",
      model: "opus",
      brief_uuid: "b",
      deadline: 1
    }

    Delegates.Table.starting(ctx.delegates, start)
  end

  # 500 agents with one delegate each: 1,000 rows, over 10 projects.
  defp fill(ctx) do
    for i <- 1..500 do
      agent(ctx, "agent-#{i}", "project-#{rem(i, 10)}")
      delegate(ctx, "agent-#{i}")
    end
  end

  defp feed(ctx) do
    opts = [path: ctx.path, host: "h", registry: {ctx.names, Feeds.key(:agents)}]
    start_supervised!({Feeds, opts})
  end

  defp ms(fun) do
    {us, result} = :timer.tc(fun)
    {Float.round(us / 1000, 1), result}
  end

  defp times(fun) do
    all = for(_ <- 1..5, {took, _} = ms(fun), do: took) |> Enum.sort()
    "min #{hd(all)} ms, median #{Enum.at(all, 2)} ms"
  end

  test "a snapshot of 1,000 rows, and a read above a position at 1,000 rows", ctx do
    fill(ctx)
    feed(ctx)
    {:ok, %{version: top}} = Agents.snapshot(ctx.path, "h")

    snapshot = fn ->
      {:ok, %{rows: [_ | _]}} = Feeds.subscribe(ctx.names, :agents, :all, self())
    end

    IO.puts("subscribe :all, 1,000 rows: #{times(snapshot)}")
    IO.puts("Agents.snapshot, 1,000 rows: #{times(fn -> Agents.snapshot(ctx.path, "h") end)}")

    IO.puts(
      "Agents.read above the top, 1,000 rows: #{times(fn -> Agents.read(ctx.path, "h", top) end)}"
    )
  end

  test "the time from a write to its batch, at 1,000 rows", ctx do
    fill(ctx)
    feed = feed(ctx)
    {:ok, %{ref: ref}} = Feeds.subscribe(ctx.names, :agents, {:project, "project-1"}, self())

    took =
      for i <- 1..5 do
        {us, _} =
          :timer.tc(fn ->
            agent(ctx, "new-#{i}", "project-1")
            Feeds.wake(feed, %{topic: "sessions:h"})
            assert_receive {:caf_feed, ^ref, {:changes, _}}
          end)

        Float.round(us / 1000, 1)
      end

    IO.puts("a write to its batch, 1,000 rows: #{inspect(Enum.sort(took))} ms")
  end

  test "the upserts of one agent change whose name has 20 older delegate rows", ctx do
    row = agent(ctx, "app-one", "app")
    for _ <- 1..21, do: delegate(ctx, "app-one")
    feed = feed(ctx)

    for scope <- [:all, {:project, "app"}, {:agent, "app-one"}] do
      {:ok, %{ref: ref}} = Feeds.subscribe(ctx.names, :agents, scope, self())
      :ok = Sessions.Table.update(ctx.agents, row, status: "running")
      Feeds.wake(feed, %{topic: "sessions:h"})
      assert_receive {:caf_feed, ^ref, {:changes, %{upserts: ups, deletes: dels}}}

      IO.puts(
        "one status change, #{inspect(scope)}: #{length(ups)} upserts, #{length(dels)} deletes"
      )

      :ok = Sessions.Table.update(ctx.agents, row, status: "stopping")
      Feeds.wake(feed, %{topic: "sessions:h"})
      assert_receive {:caf_feed, ^ref, {:changes, _}}
    end
  end
end
