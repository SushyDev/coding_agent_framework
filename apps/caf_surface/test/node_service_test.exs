defmodule CodingAgentFramework.NodeServiceTest do
  @moduledoc """
  The node's service on the host's own user systemd (F-891, unit 6a): the real keeper as its program, with
  the stop settings of `nix/host/module/node.nix`, and a stand-in node that holds an agent as `Holder`
  does. The service and each scope have names of this test's own, and are stopped at its end.

  Tagged `:systemd_user`: it runs on a Linux host whose user systemd starts a scope.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Holder, Host, SystemdUser}

  @moduletag :systemd_user

  @node Path.expand("../../../nix/host", __DIR__)
  @commit String.duplicate("a", 40)

  setup do
    {:ok, systemd} = SystemdUser.find()
    dir = test_dir()
    on_exit(fn -> end_recorded(dir) end)
    File.mkdir_p!(Path.join(dir, "pids"))
    {:ok, dir: dir, systemd: systemd}
  end

  test "a stop of the service ends the node and leaves its agent", c do
    %{unit: unit, node: node, agent: agent, holder: holder} = run(c, :systemd_user)
    systemctl(c, ["stop", unit])
    refute alive?(node)
    assert alive?(agent)
    assert {:ok, :live} = Holder.state(holder, "alpha")
  end

  test "a keeper that is killed alone takes the node with it and leaves the agent", c do
    %{unit: unit, node: node, agent: agent, holder: holder} = run(c, :systemd_user)
    keeper = systemctl(c, ["show", "-p", "MainPID", "--value", unit])
    kill(String.to_integer(keeper), "-KILL")
    assert {:ok, :ended} = await(fn -> if alive?(node), do: :alive, else: {:ok, :ended} end)
    assert alive?(agent)
    assert {:ok, :live} = Holder.state(holder, "alpha")
  end

  # Why `Deploy.Service` refuses such a node in the service.
  test "an agent with no scope of its own ends with the service", c do
    %{unit: unit, agent: agent} = run(c, :none)
    systemctl(c, ["stop", unit])
    assert {:ok, :ended} = await(fn -> if alive?(agent), do: :alive, else: {:ok, :ended} end)
  end

  # Starts the service, and answers once the node runs and holds its agent.
  defp run(%{dir: dir, systemd: systemd} = c, scope) do
    host = Host.local("test", program!(:kill), scope: scope)
    own = if scope == :none, do: %{}, else: %{systemd_run: systemd.run, systemctl: systemd.ctl}
    {:ok, holder} = Holder.new(programs(host, own), dir, timeout: scaled(5_000))
    [node, agent] = for name <- ["node.pid", "agent.pid"], do: Path.join(dir, name)
    script = ~s(echo "$$" > "$0.tmp" && #{program!(:mv)} "$0.tmp" "$0"; #{echo_tail!(dir)})
    {:ok, argv} = Holder.hold_argv(holder, "alpha", [program!(:sh), "-c", script, agent], [])

    {_, 0} = System.cmd(program!(:mkfifo), [Path.join(dir, "quiet")])
    release = Path.join(dir, "node/releases/#{@commit}")
    File.mkdir_p!(Path.join(release, "bin"))
    File.ln_s!("releases/#{@commit}", Path.join(dir, "node/current"))

    File.write!(Path.join(release, "bin/app"), """
    #!#{program!(:bash)}
    : 2>/dev/null > "#{dir}/pids/$$" || exit 0
    #{Enum.map_join(argv, " ", &quoted/1)}
    : > "#{dir}/node/open"
    echo $$ > "#{node}.tmp" && "#{program!(:mv)}" "#{node}.tmp" "#{node}"
    read -r -t #{stand_in_idle()} _ <> "#{dir}/quiet"
    """)

    File.chmod!(Path.join(release, "bin/app"), 0o755)

    unit = "caf-test-node-#{System.pid()}-#{System.unique_integer([:positive])}.service"
    stops = [unit | if(scope == :none, do: [], else: [Holder.unit(holder, "alpha") <> ".scope"])]

    on_exit(fn ->
      for name <- stops, do: SystemdUser.run(systemd, systemd.ctl, ["--user", "stop", name])
    end)

    service =
      ["--user", "--quiet", "--collect", "--expand-environment=no", "--unit=" <> unit] ++
        ["--setenv=PATH=" <> System.get_env("PATH")] ++
        Enum.flat_map(settings(), &["-p", &1]) ++
        ["--", program!(:bash), Path.join(@node, "node/caf-node-keeper.sh"), dir, "bin/app"]

    assert {:ok, %{status: 0}} = SystemdUser.run(systemd, systemd.run, service)
    c = Map.merge(c, %{unit: unit, holder: holder})
    Map.merge(c, %{node: pid(node), agent: pid(agent)})
  end

  # What the module says of a stop, so that the test holds for the unit a host gets.
  defp settings do
    text = File.read!(Path.join(@node, "module/node.nix"))
    names = ~w(KillMode TimeoutStopSec)
    for name <- names, do: hd(Regex.run(~r/^ *(#{name}=\S+)$/m, text, capture: :all_but_first))
  end

  defp pid(file) do
    assert {:ok, text} = await(fn -> File.read(file) end, scaled(20_000))
    text |> String.trim() |> String.to_integer()
  end

  # A stop answers once the service has ended.
  defp systemctl(%{systemd: systemd}, args) do
    assert {:ok, %{status: 0, output: out}} =
             SystemdUser.run(systemd, systemd.ctl, ["--user" | args])

    String.trim(out)
  end

  defp quoted(word), do: "'" <> String.replace(word, "'", ~S('\'')) <> "'"
end
