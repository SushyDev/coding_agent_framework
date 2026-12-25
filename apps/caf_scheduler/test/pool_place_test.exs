defmodule CodingAgentFramework.Pool.PlaceTest do
  @moduledoc """
  `Pool.Place.rank/3` (F-369): the filters `Pool.tla`'s grant reads (needs, veto, a whole run
  alone, room by leases and by measure) and the order by estimated time from history.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias CodingAgentFramework.Pool.Place

  doctest Place

  @gib 1024 * 1024 * 1024

  defp host(name, os, cores, fields \\ %{}) do
    Map.merge(
      %{
        name: name,
        os: os,
        cores: cores,
        mem: cores * 4 * @gib,
        free_cores: cores,
        free_mem: cores * 4 * @gib,
        veto: nil
      },
      fields
    )
  end

  defp needs(given) do
    {:ok, needs} = Place.needs(given)
    needs
  end

  defp names(ranked), do: Enum.map(ranked, &elem(&1, 0))

  # F-613, Pool.tla's Covers: a host takes a run only when it declares every label the run needs.
  test "a run that needs labels goes only to a host that declares each one" do
    hosts = [
      host("plain", "linux", 16),
      host("web", "linux", 8, %{has: ["browser"]}),
      host("both", "linux", 4, %{has: ["postgres", "browser"]}),
      host("nil", "linux", 2, %{has: nil})
    ]

    assert names(Place.rank(needs(%{has: ["browser"]}), hosts, [])) == ["web", "both"]
    assert names(Place.rank(needs(%{has: ["browser", "postgres"]}), hosts, [])) == ["both"]
    assert names(Place.rank(needs(%{has: ["gpu"]}), hosts, [])) == []
    assert names(Place.rank(needs(%{}), hosts, [])) == ["plain", "web", "both", "nil"]

    # The labels stand beside every other need: a darwin need still skips the Linux host.
    refute Place.takes?(needs(%{os: "darwin", has: ["browser"]}), hd(tl(hosts)))
    assert Place.takes?(needs(%{has: ["browser"]}), hd(tl(hosts)))
  end

  test "a need's labels are a list of non-empty strings" do
    assert {:ok, %{has: []}} = Place.needs(%{})
    assert {:ok, %{has: ["a", "b"]}} = Place.needs(%{has: ["a", "b"]})

    for bad <- [nil, "browser", [""], [:browser], ["a", 1], %{}],
        do: assert(Place.needs(%{has: bad}) == :bad)
  end

  test "a darwin need skips the Linux hosts" do
    hosts = [host("l1", "linux", 16), host("m1", "darwin", 8), host("l2", "linux", 4)]
    assert names(Place.rank(needs(%{os: "darwin"}), hosts, [])) == ["m1"]
  end

  test "a named host is the only one" do
    hosts = [host("l1", "linux", 16), host("l2", "linux", 4)]
    assert names(Place.rank(needs(%{host: "l2"}), hosts, [])) == ["l2"]
  end

  test "a whole run skips a host with a run, and nothing goes beside a whole one" do
    busy = host("busy", "linux", 16, %{granted: %{cores: 1, mem: 0, runs: 1, whole: false}})
    taken = host("taken", "linux", 16, %{granted: %{cores: 1, mem: 0, runs: 1, whole: true}})
    idle = host("idle", "linux", 4)

    assert names(Place.rank(needs(%{whole: true}), [busy, taken, idle], [])) == ["idle"]
    assert names(Place.rank(needs(%{}), [busy, taken, idle], [])) == ["busy", "idle"]
  end

  test "a vetoed host is out" do
    hosts = [host("a", "linux", 16, %{veto: :memory}), host("b", "linux", 2)]
    assert names(Place.rank(needs(%{}), hosts, [])) == ["b"]
  end

  test "room is the leases against what it has, and the measure less what was granted since" do
    leased = host("leased", "linux", 4, %{granted: %{cores: 3, mem: 0, runs: 3, whole: false}})
    loaded = host("loaded", "linux", 4, %{free_cores: 1})
    since = host("since", "linux", 4, %{since: %{cores: 3, mem: 0}})
    small = host("small", "linux", 1)
    mem = host("mem", "linux", 4, %{free_mem: @gib})

    hosts = [leased, loaded, since, small, mem]
    assert names(Place.rank(needs(%{cores: 2}), hosts, [])) == ["mem"]
    assert names(Place.rank(needs(%{cores: 2, mem_per_core: @gib}), hosts, [])) == []

    assert names(Place.rank(needs(%{cores: 1, mem_per_core: @gib}), hosts, [])) ==
             ["leased", "mem", "loaded", "since", "small"]
  end

  # F-902, Pool.tla's MeasureOnlyOrders.
  test "a host that names its runs takes one with no core measured free, and comes last" do
    loaded = host("loaded", "linux", 18, %{free_cores: 0, runs: 6})
    one = %{granted: %{cores: 1, mem: 0, runs: 1, whole: false}, since: %{cores: 1, mem: 0}}
    idle = host("idle", "linux", 2, %{runs: 1})

    assert names(Place.rank(needs(%{}), [Map.merge(loaded, one), idle], [])) == ["idle", "loaded"]

    # Its limit, its declared cores, its memory's measure and a veto bar it as before.
    at_limit = put_in(Map.merge(loaded, one), [:granted, :runs], 6)
    leased = put_in(Map.merge(loaded, one), [:granted, :cores], 18)
    no_mem = %{loaded | free_mem: 0}
    assert Place.why_not(needs(%{}), at_limit) == :full
    assert Place.why_not(needs(%{}), leased) == :full
    assert Place.why_not(needs(%{mem_per_core: 1}), no_mem) == :full
    veto = [{:cpu, 95.0, 90.0}]
    assert Place.why_not(needs(%{}), %{loaded | veto: veto}) == {:pressure, veto}
  end

  test "with history, the faster host comes first, by the median of its own runs" do
    hosts = [host("slow", "linux", 16), host("fast", "linux", 4)]

    history =
      for {h, d} <- [{"slow", 900}, {"slow", 100_000}, {"slow", 1_000}, {"fast", 500}],
          do: %{key: "suite", host: h, duration: d}

    assert Place.rank(needs(%{}), hosts, history) == [{"fast", 500}, {"slow", 1_000}]
  end

  test "with none on a host, the median over every host's runs, scaled by cores" do
    # The 8-core host's runs take 1 000 ms: 8 000 core-ms each; on a 2-core host, 4 000 ms.
    hosts = [host("known", "linux", 8), host("new", "linux", 2), host("big", "linux", 16)]
    history = for d <- [1_000, 1_000, 1_000], do: %{host: "known", duration: d}

    assert Place.rank(needs(%{}), hosts, history) ==
             [{"big", 500}, {"known", 1_000}, {"new", 4_000}]
  end

  test "rows of a host not given are left out of the scaled median" do
    hosts = [host("new", "linux", 2)]
    history = [%{host: "gone", duration: 1_000}]
    assert Place.rank(needs(%{}), hosts, history) == [{"new", nil}]
  end

  test "with no history at all, by free cores" do
    hosts = [
      host("a", "linux", 4),
      host("b", "linux", 8, %{free_cores: 2}),
      host("c", "linux", 6)
    ]

    assert names(Place.rank(needs(%{}), hosts, [])) == ["c", "a", "b"]
  end

  test "needs out of shape are bad" do
    for bad <- [
          %{os: "macos"},
          %{host: ""},
          %{host: :a},
          %{whole: "yes"},
          %{cores: 0},
          %{cores: 1.5},
          %{mem_per_core: -1},
          %{memory: 1},
          [cores: 1]
        ],
        do: assert(Place.needs(bad) == :bad, inspect(bad))
  end

  defp gen_host do
    gen all(
          os <- member_of(["linux", "darwin"]),
          cores <- integer(1..16),
          mem <- integer(0..64),
          free_cores <- integer(0..cores),
          free_mem <- integer(0..mem),
          veto <- member_of([nil, false, :cpu]),
          g_cores <- integer(0..cores),
          g_mem <- integer(0..mem),
          runs <- integer(0..3),
          whole <- boolean(),
          s_cores <- integer(0..cores),
          s_mem <- integer(0..mem),
          has <- gen_labels(),
          limit <- member_of([nil, 1, 3])
        ) do
      %{
        name: nil,
        has: has,
        runs: limit,
        os: os,
        cores: cores,
        mem: mem,
        free_cores: free_cores,
        free_mem: free_mem,
        veto: veto,
        granted: %{cores: g_cores, mem: g_mem, runs: runs, whole: whole and runs > 0},
        since: %{cores: s_cores, mem: s_mem}
      }
    end
  end

  # Every label list over two labels, in both orders. `uniq_list_of/2` over two values gives up
  # after ten repeated draws, so some seeds failed before the property was checked (F-637).
  defp gen_labels do
    member_of([[], ["browser"], ["postgres"], ["browser", "postgres"], ["postgres", "browser"]])
  end

  defp gen_needs do
    gen all(
          os <- member_of([nil, "linux", "darwin"]),
          host <- member_of([nil, "a", "b"]),
          whole <- boolean(),
          cores <- integer(1..8),
          per <- integer(0..4),
          has <- gen_labels()
        ) do
      %{os: os, host: host, whole: whole, cores: cores, mem_per_core: per, has: has}
    end
  end

  property "every host returned fits the needs and has room" do
    check all(
            needs <- gen_needs(),
            hosts <- list_of(gen_host(), max_length: 5),
            history <-
              list_of(
                fixed_map(%{host: member_of(~w(a b c d e z)), duration: integer(1..100_000)}),
                max_length: 6
              )
          ) do
      hosts = hosts |> Enum.zip(~w(a b c d e)) |> Enum.map(fn {h, n} -> %{h | name: n} end)
      ranked = Place.rank(needs, hosts, history)
      by_name = Map.new(hosts, &{&1.name, &1})

      for {name, _est} <- ranked do
        h = by_name[name]
        mem = needs.cores * needs.mem_per_core

        assert needs.os in [nil, h.os]
        assert needs.host in [nil, h.name]
        assert Enum.all?(needs.has, &(&1 in h.has))
        assert h.veto in [nil, false]
        assert h.granted.cores + needs.cores <= h.cores
        assert h.granted.mem + mem <= h.mem
        # The measure bars only a host with no limit of its own (F-902).
        if h.runs == nil, do: assert(needs.cores <= h.free_cores - h.since.cores)
        assert h.runs == nil or h.granted.runs < h.runs
        assert mem <= h.free_mem - h.since.mem
        refute h.granted.whole
        if needs.whole, do: assert(h.granted.runs == 0)
      end

      # Every host left out fails one rule: rank drops none that takes the run.
      kept = MapSet.new(names(ranked))
      for h <- hosts, not MapSet.member?(kept, h.name), do: refute(Place.takes?(needs, h))
    end
  end

  # F-635: a waiting request's reasons and the ranking come from one filter, so they agree.
  property "rank/3 keeps exactly the hosts why_not/2 gives no reason for" do
    check all(
            needs <- gen_needs(),
            hosts <- list_of(gen_host(), max_length: 5),
            outs <-
              list_of(member_of([nil, :no_beat, :busy, {:held, "x"}, {:quiet, 1}]), length: 5),
            vetoes <-
              list_of(member_of([nil, [{:revision, nil, "r"}], [{:cpu, 1.0, 0.5}]]), length: 5)
          ) do
      hosts =
        for {{h, name}, {out, veto}} <-
              Enum.zip(Enum.zip(hosts, ~w(a b c d e)), Enum.zip(outs, vetoes)) do
          h = %{h | name: name, veto: veto || h.veto}
          if out, do: Map.put(h, :out, out), else: h
        end

      kept = needs |> Place.rank(hosts, []) |> names() |> MapSet.new()

      for h <- hosts do
        why = Place.why_not(needs, h)
        assert MapSet.member?(kept, h.name) == (why == nil), inspect({h, why})

        cond do
          why == nil -> :ok
          match?({:lacks, [_ | _]}, why) -> :ok
          h[:out] -> assert why == h.out
          is_list(h.veto) -> assert elem(why, 1) == h.veto
          true -> assert why in [:full, {:pressure, :cpu}]
        end
      end
    end
  end
end
