defmodule CodingAgentFramework.Pool.FasterTest do
  @moduledoc """
  `Pool.Faster` (F-904): the wait for a faster host over random leases and histories, against a
  count of its places written another way.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias CodingAgentFramework.Pool.Faster

  doctest Faster

  @now 1_000

  defp request(hosts, times), do: %{needs: %{}, times: times, hosts: hosts}

  # Each host holds as many leases as it has places.
  defp takes(places), do: fn _needs, host, leases -> length(leases) < places[host] end

  defp gen_lease(durations) do
    gen all(ago <- integer(0..60), lost <- member_of([nil, nil, nil, 1])) do
      Faster.expect(%{decided_at: @now - ago, lost_at: lost}, durations, @now)
    end
  end

  property "a lease's expected end is the median of the times it has not outlasted" do
    check all(
            ago <- integer(0..60),
            durations <- list_of(integer(1..60), max_length: 7)
          ) do
      %{ends: ends, next: next} = Faster.expect(%{decided_at: @now - ago}, durations, @now)
      left = Enum.filter(durations, &(&1 > ago))

      if left == [] do
        assert {ends, next} == {nil, nil}
      else
        assert next == @now - ago + Enum.min(left)
        assert next > @now and next <= ends
        length = ends - (@now - ago)
        # At most half of them on each side of the median, give or take the rounding.
        assert Enum.count(left, &(&1 < length - 1)) * 2 <= length(left)
        assert Enum.count(left, &(&1 > length)) * 2 <= length(left)
      end
    end
  end

  property "one host: the wait is the place left once each request ahead took the first one" do
    check all(
            durations <- list_of(integer(1..60), min_length: 1, max_length: 5),
            leases <- list_of(gen_lease(durations), min_length: 1, max_length: 4),
            ahead <- integer(0..4),
            time <- integer(1..60),
            free <- integer(1..200),
            held <- integer(0..100)
          ) do
      run = request(["host_a"], %{"host_a" => time})
      takes? = takes(%{"host_a" => length(leases)})
      before = List.duplicate(run, ahead)

      wait =
        Faster.wait(run, free, before, %{"host_a" => leases}, takes?, @now, @now - held)

      # The times the places free, each request ahead moving the first one on by its own time.
      places = for %{ends: ends} when ends != nil <- leases, do: ends

      at =
        before
        |> Enum.reduce(Enum.sort(places), fn
          _run, [] -> []
          _run, [first | rest] -> Enum.sort([first + time | rest])
        end)
        |> List.first()

      bound = @now - held + free - time

      if at != nil and at + time < @now + free and @now < bound do
        assert %{host: "host_a", until: until, again: again} = wait
        assert until == min(bound, Enum.min(places))
        assert again > @now and again <= until
      else
        assert wait == nil
      end
    end
  end

  property "a wait names a faster host the request may go to, and ends by its bound" do
    check all(
            a <- list_of(gen_lease([10, 20, 40]), length: 2),
            b <- list_of(gen_lease([5, 30]), length: 1),
            times <- fixed_map(%{"host_a" => integer(1..60), "host_b" => integer(1..60)}),
            hosts <- member_of([[], ["host_a"], ["host_b"], ["host_a", "host_b"]]),
            ahead <-
              list_of(member_of([["host_a"], ["host_b"], ["host_a", "host_b"]]), max_length: 3),
            free <- integer(1..150),
            held <- integer(0..100)
          ) do
      leases = %{"host_a" => a, "host_b" => b}
      ahead = Enum.map(ahead, &request(&1, Map.take(times, ["host_a"])))
      takes? = takes(%{"host_a" => 2, "host_b" => 1})

      case Faster.wait(request(hosts, times), free, ahead, leases, takes?, @now, @now - held) do
        nil ->
          :ok

        %{host: host, until: until} ->
          assert host in hosts and times[host] < free
          assert until > @now and until <= @now - held + free - times[host]
      end
    end
  end

  test "a whole run waits for the last lease, and one that needs two places for the second" do
    leases = %{"host_a" => for(ends <- [1_010, 1_020, 1_030], do: %{ends: ends, next: ends})}
    run = request(["host_a"], %{"host_a" => 5})
    room = fn left -> fn _needs, _host, leases -> length(leases) <= left end end

    # Two places are free at 1 020, so it ends at 1 025 there.
    assert %{until: 1_010} = Faster.wait(run, 26, [], leases, room.(1), @now, @now)
    assert Faster.wait(run, 25, [], leases, room.(1), @now, @now) == nil
    assert %{until: 1_010} = Faster.wait(run, 36, [], leases, room.(0), @now, @now)
    assert Faster.wait(run, 35, [], leases, room.(0), @now, @now) == nil
  end
end
