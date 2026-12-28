defmodule CodingAgentFramework.NamedRequestTest do
  @moduledoc """
  What a request that one host alone can take gets while that host is held or in its quiet window
  (F-1003), against a real `Scheduler` whose clock and beats the test sets. "mac" is a host a
  resource names, "box" a pool host, and "ws" this host.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Scheduler

  @gb 1_000_000_000
  @hour 3_600_000

  # 22:00 to 06:00 UTC, so no zone database is needed.
  @night %{from: "22:00", to: "06:00", tz: "Etc/UTC"}

  setup do
    {:ok, clock} = Agent.start_link(fn -> at("12:00") end)
    now = fn -> Agent.get(clock, & &1) end

    beat = fn ->
      %{
        host: "box",
        os: :linux,
        cores: 4,
        memory: 16 * @gb,
        free_cores: 4,
        free_memory: 16 * @gb,
        veto: [],
        beat_at: now.(),
        late_at: now.() + 1_000,
        expires_at: now.() + 2_000
      }
    end

    opts = [
      db: Path.join(test_dir(), "leases.db"),
      host: "ws",
      resources: %{"slot" => 4, {"slot", "mac"} => 4},
      holders: %{"work" => each_key(fn _ -> :live end)},
      clock: now,
      pool: [
        hosts: ["box"],
        beats: fn -> [beat.()] end,
        lost: 10_000,
        quiet: %{"box" => [@night]}
      ],
      interval: @hour,
      max_wait: @hour
    ]

    %{s: start_supervised!({Scheduler, opts}), clock: clock}
  end

  defp at(time) do
    {:ok, t, 0} = DateTime.from_iso8601("2026-12-14T#{time}:00Z")
    DateTime.to_unix(t, :millisecond)
  end

  defp now(ctx, ms), do: Agent.update(ctx.clock, fn _ -> ms end)

  defp named(id, class, where) do
    %{id: id, class: class, module: "m", units: %{"slot" => 1}, holder: {"work", id}}
    |> Map.merge(if(where, do: %{where: %{host: where}}, else: %{}))
  end

  defp pool(id, class) do
    %{named(id, class, nil) | units: %{}}
    |> Map.merge(%{where: :pool, needs: %{host: "box"}, key: nil})
  end

  test "a request that names a held host a resource names is refused, of any class", ctx do
    assert {:ok, :held} = Scheduler.hold_host(ctx.s, "mac", "hot")

    for class <- [:heavy, :landing, :delegate, :main] do
      assert {:refused, {:held, "hot"}} =
               Scheduler.request(ctx.s, named("n-#{class}", class, "mac"))
    end

    assert {:ok, :released} = Scheduler.release_host(ctx.s, "mac")

    assert {:ok, %{units: %{"slot@mac" => 1}}} =
             Scheduler.request(ctx.s, named("n5", :heavy, "mac"))
  end

  test "a hold that comes while such a request waits refuses it, and leaves this host's", ctx do
    for {host, n} <- [{"mac", 4}, {nil, 4}], i <- 1..n do
      assert {:ok, _} = Scheduler.request(ctx.s, named("#{host}-#{i}", :heavy, host))
    end

    assert {:queued, _} = Scheduler.request(ctx.s, named("n1", :heavy, "mac"))
    assert {:queued, _} = Scheduler.request(ctx.s, named("l1", :heavy, nil))
    assert {:ok, :held} = Scheduler.hold_host(ctx.s, "mac", "hot")
    assert {:ok, :held} = Scheduler.hold_host(ctx.s, "ws", "hot")

    assert_receive {:lease, "n1", {:refused, {:held, "hot"}}}, scaled(5_000)
    assert {:ok, %{waiting: [%{id: "l1"}]}} = Scheduler.view(ctx.s)
  end

  test "a request that names a pool host is refused, open, held or quiet", ctx do
    refused = {:refused, {:pool_host, "box"}}
    assert refused == Scheduler.request(ctx.s, named("n1", :heavy, "box"))
    now(ctx, at("23:00"))
    assert refused == Scheduler.request(ctx.s, named("n2", :heavy, "box"))
    assert {:ok, :held} = Scheduler.hold_host(ctx.s, "box", "hot")
    assert refused == Scheduler.request(ctx.s, named("n3", :heavy, "box"))
  end

  test "a pool request that a held member alone can take", ctx do
    assert {:ok, :held} = Scheduler.hold_host(ctx.s, "box", "hot")

    for class <- [:heavy, :landing] do
      assert {:refused, {:no_member, [{"box", {:held, "hot"}}]}} =
               Scheduler.request(ctx.s, Map.put(pool("p-#{class}", class), :wait, 60_000))
    end
  end

  test "a pool request that a quiet member alone can take", ctx do
    until = at("06:00") + 24 * @hour
    now(ctx, at("23:00"))

    for class <- [:heavy, :landing] do
      assert {:refused, {:no_member, [{"box", {:quiet, ^until}}]}} =
               Scheduler.request(ctx.s, pool("p-#{class}", class))
    end

    now(ctx, until - 60_000)
    assert {:queued, _} = Scheduler.request(ctx.s, pool("p-waits", :landing))
  end

  test "this host's own lease, held", ctx do
    assert {:ok, :held} = Scheduler.hold_host(ctx.s, "ws", "hot")

    for class <- [:heavy, :landing, :delegate, :main] do
      assert {:ok, %{host: nil}} = Scheduler.request(ctx.s, named("l-#{class}", class, nil))
    end
  end
end
