defmodule CodingAgentFramework.Jobs.PoolRevisionsTest do
  @moduledoc """
  A pool that takes hosts of more than one flake revision (F-956): a `Hosts` judges each host's
  measured beat, and a `Scheduler` grants from its rows. No host is reached.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Host, Hosts, Scheduler}

  @told %{"a" => "r1", "b" => "r2", "c" => "r3", "d" => nil}

  # The pool's four hosts, each one's beat written, and the `Scheduler` on them.
  defp pool(revision) do
    dir = test_dir()
    decls = Map.new(@told, fn {name, _} -> {name, decl(name)} end)
    pool = %{revision: revision, expiry: 600_000}
    hosts = start_supervised!({Hosts, hosts: decls, dir: Path.join(dir, "hosts"), pool: pool})

    for {name, read} <- @told, do: {:ok, _} = Hosts.beat(hosts, name, measured(read))
    beats = fn -> for {_, %{pool: %{beat: %{} = beat}}} <- Hosts.states(hosts), do: beat end

    scheduler =
      start_supervised!(
        {Scheduler,
         db: Path.join(dir, "leases.db"),
         host: "ws",
         resources: %{"slot" => 1},
         holders: %{"work" => each_key(fn _key -> :live end)},
         pool: [hosts: Map.keys(@told), beats: beats, lost: 600_000]}
      )

    %{hosts: hosts, scheduler: scheduler}
  end

  defp decl(name) do
    host = Host.ssh(name, "/none/ssh", name, "/bin/kill")
    %{host: host, dir: "/caf", env: [{"PATH", "/none"}], pool: true}
  end

  defp measured(revision) do
    has = %{os: :linux, cores: 4, memory: 16_000_000_000, load: 0.0, free_cores: 4}
    more = %{free_memory: 16_000_000_000, pressure: %{cpu: 0.0, memory: 0.0}, revision: revision}
    Map.merge(has, more)
  end

  # A run that takes a whole host.
  defp ask(scheduler, id) do
    ask = %{
      id: id,
      class: :heavy,
      module: "m",
      units: %{},
      holder: {"work", id},
      where: :pool,
      needs: %{cores: 4},
      key: nil,
      local: {"run", id}
    }

    Scheduler.request(scheduler, ask, timeout: scaled(5_000))
  end

  defp revisions(hosts), do: Map.new(Hosts.states(hosts), fn {n, s} -> {n, s.pool.revision} end)

  test "hosts of each accepted revision get work; a third revision and none are vetoed" do
    %{hosts: hosts, scheduler: scheduler} = pool(["r1", "r2"])

    assert {:ok, %{host: one}} = ask(scheduler, "1")
    assert {:ok, %{host: two}} = ask(scheduler, "2")
    assert Enum.sort([one, two]) == ["a", "b"]

    assert {:queued, %{members: members}} = ask(scheduler, "3")
    members = Map.new(members)
    assert members["c"] == {:vetoed, [{:revision, "r3", ["r1", "r2"]}]}
    assert members["d"] == {:vetoed, [{:revision, nil, ["r1", "r2"]}]}

    # What a person reads names what is accepted.
    assert Scheduler.Pool.line([{"c", members["c"]}]) ==
             ~s(c vetoed [{:revision, "r3", ["r1", "r2"]}])

    assert revisions(hosts) ==
             %{"a" => :expected, "b" => :expected, "c" => :behind, "d" => :behind}
  end

  test "one revision takes its hosts alone, and the veto names it as a string" do
    %{hosts: hosts, scheduler: scheduler} = pool("r1")

    assert {:ok, %{host: "a"}} = ask(scheduler, "1")
    assert {:queued, %{members: members}} = ask(scheduler, "2")
    assert Map.new(members)["b"] == {:vetoed, [{:revision, "r2", "r1"}]}
    assert revisions(hosts) == %{"a" => :expected, "b" => :behind, "c" => :behind, "d" => :behind}
  end
end
