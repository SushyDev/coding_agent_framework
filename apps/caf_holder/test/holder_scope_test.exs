defmodule CodingAgentFramework.HolderScopeTest do
  @moduledoc """
  `Holder` on a host whose `scope` is `:systemd_user`, with a stand-in for `systemd-run`: one
  that records its words and runs the command after its options, as `systemd-run --scope`
  does, and one that fails as `systemd-run` does without a user bus.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Holder, Host}

  @subject_stop_timeout 500

  setup do
    {:ok, dir: test_dir()}
  end

  test "a scoped host's command starts with systemd-run, in a unit named per directory" do
    {:ok, plain} = Holder.new(programs(), "/tmp/agents")
    {:ok, scoped} = Holder.new(scoped_programs("/usr/bin/systemd-run"), "/tmp/agents")
    {:ok, other} = Holder.new(scoped_programs("/usr/bin/systemd-run"), "/tmp/other")

    {:ok, unscoped} = Holder.hold_argv(plain, "alpha", ["/run/claude"], [{"HOME", "/h"}])
    {:ok, argv} = Holder.hold_argv(scoped, "alpha", ["/run/claude"], [{"HOME", "/h"}])

    unit = Holder.unit(scoped, "alpha")
    assert unit =~ ~r/\Acaf-[0-9a-f]{12}-alpha\z/
    assert unit != Holder.unit(other, "alpha")

    scope = ["--user", "--scope", "--collect", "--quiet", "--expand-environment=no"]
    assert argv == ["/usr/bin/systemd-run" | scope] ++ ["--unit=" <> unit | unscoped]

    assert [_env, "-i", "HOME=/h" | _] = unscoped
  end

  test "a scoped host's holder needs its systemd_run and systemctl" do
    {:ok, bare} = Holder.new(programs(), "/x")
    assert bare.systemd_run == nil

    without = programs(Host.local("test", program!(:kill), scope: :systemd_user))
    assert {:refused, {:no_program, [:systemd_run, :systemctl]}} = Holder.new(without, "/x")
  end

  test "a systemd-run that fails refuses the start, and nothing is held", %{dir: dir} do
    failing =
      stand_in(dir, "failing", """
      echo "Failed to connect to user scope bus via local transport: no bus" >&2
      exit 1
      """)

    {:ok, h} = Holder.new(scoped_programs(failing), dir, timeout: scaled(5_000))

    assert {:refused, {:scope, "Failed to connect" <> _}} =
             Holder.hold(h, "alpha", [program!(:cat)])

    assert {:ok, :absent} = Holder.state(h, "alpha")
  end

  # F-573: systemd's own words for a unit of that name still loaded.
  test "a unit of the name still loaded refuses the start by its name", %{dir: dir} do
    loaded =
      stand_in(dir, "loaded", """
      echo "Failed to start transient scope unit: Unit ${6#--unit=}.scope was already loaded or has a fragment file." >&2
      exit 1
      """)

    {:ok, h} = Holder.new(scoped_programs(loaded), dir, timeout: scaled(5_000))
    unit = Holder.unit(h, "alpha")
    assert {:refused, {:scope_loaded, ^unit}} = Holder.hold(h, "alpha", [program!(:cat)])
    assert {:ok, :absent} = Holder.state(h, "alpha")
  end

  test "under a systemd-run that starts it, the holder holds the process", %{dir: dir} do
    words = Path.join(dir, "words")

    passing =
      stand_in(dir, "passing", """
      printf '%s\\n' "$@" > "#{words}"
      while [ "${1#--}" != "$1" ]; do shift; done
      exec "$@"
      """)

    {:ok, h} = Holder.new(scoped_programs(passing), dir, timeout: scaled(5_000))
    pids = Path.join(dir, "alpha.pids")
    script = ~s(echo "$$" > "$0.tmp" && #{program!(:mv)} "$0.tmp" "$0"; #{echo_tail!(dir)})
    on_exit(fn -> end_recorded(dir) end)

    assert {:ok, _socket} = Holder.hold(h, "alpha", [program!(:sh), "-c", script, pids])
    assert {:ok, _} = await(fn -> File.read(pids) end)
    assert {:ok, :live} = Holder.state(h, "alpha")

    unit = "--unit=" <> Holder.unit(h, "alpha")

    assert ["--user", "--scope", "--collect", "--quiet", "--expand-environment=no", ^unit | _] =
             File.read!(words) |> lines()
  end

  # F-695: a stand-in `systemctl` that reads the unit as not loaded settles nothing; one that
  # fails is an unknown, and nothing is stopped.
  test "a scope not loaded settles to nothing, and a failed read to an unknown", %{dir: dir} do
    calls = Path.join(dir, "calls")
    record = ~s(printf '%s\\n' "$*" >> "#{calls}"\n)
    free = stand_in(dir, "free", record <> "echo not-found\n")
    broken = stand_in(dir, "broken", record <> "echo 'Failed to connect to bus' >&2\nexit 1\n")

    {:ok, h} =
      Holder.new(scoped_programs("/usr/bin/systemd-run", free), dir, timeout: scaled(5_000))

    {:ok, p} = Holder.Process.new(scoped_programs("/usr/bin/systemd-run", free), h)
    assert {:ok, :not_loaded} = Holder.Process.settle_scope(p, "alpha")

    {:ok, h} =
      Holder.new(scoped_programs("/usr/bin/systemd-run", broken), dir, timeout: scaled(5_000))

    {:ok, p} = Holder.Process.new(scoped_programs("/usr/bin/systemd-run", broken), h)

    assert {:unknown, {:scope_read, "load Failed to connect to bus"}} =
             Holder.Process.settle_scope(p, "alpha")

    assert ["--user show -p LoadState --value -- " <> unit, _] = File.read!(calls) |> lines()
    assert unit == Holder.unit(h, "alpha") <> ".scope"
    refute File.read!(calls) =~ "stop"

    {:ok, plain} = Holder.new(programs(), dir, timeout: scaled(5_000))
    {:ok, p} = Holder.Process.new(programs(), plain)
    assert {:ok, :unscoped} = Holder.Process.settle_scope(p, "alpha")
  end

  defp scoped_programs(systemd_run, systemctl \\ "/usr/bin/systemctl"),
    do:
      programs(Host.local("test", program!(:kill), scope: :systemd_user), %{
        systemd_run: systemd_run,
        systemctl: systemctl
      })

  defp stand_in(dir, name, body) do
    path = Path.join(dir, name)
    File.write!(path, "#!#{program!(:sh)}\n" <> body)
    File.chmod!(path, 0o755)
    path
  end

  defp lines(text), do: String.split(text, "\n", trim: true)
end

defmodule CodingAgentFramework.HolderSystemdTest do
  @moduledoc """
  A holder started from inside a transient systemd user unit, as the embedding app's own unit
  starts it, on the host's real user systemd. Stopping that unit ends every process in its
  cgroup: an unscoped holder ends with it, and a scoped one lives on.

  Tagged `:systemd_user`. `test_helper.exs` excludes the tag unless this host's user systemd
  starts a scope, so the gates run it on a Linux host with a user systemd and skip it elsewhere.
  """
  use ExUnit.Case, async: true

  @subject_stop_timeout 500

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Holder, Host, SystemdUser}

  @moduletag :systemd_user

  setup do
    {:ok, systemd} = SystemdUser.find()
    {:ok, dir: test_dir(), systemd: systemd}
  end

  test "stopping the app's unit ends an unscoped holder", %{dir: dir, systemd: systemd} do
    {:ok, h} = Holder.new(programs(), dir, timeout: scaled(5_000))
    {child, unit} = hold_in_unit!(h, dir, systemd)

    stop!(systemd, unit)
    assert {:ok, :ended} = await(fn -> if alive?(child), do: :alive, else: {:ok, :ended} end)
  end

  test "stopping the app's unit leaves a scoped holder and its session", ctx do
    %{dir: dir, systemd: systemd} = ctx
    host = Host.local("test", program!(:kill), scope: :systemd_user)

    {:ok, h} =
      Holder.new(programs(host, %{systemd_run: systemd.run, systemctl: systemd.ctl}), dir,
        timeout: scaled(5_000)
      )

    {child, unit} = hold_in_unit!(h, dir, systemd)

    stop!(systemd, unit)
    assert alive?(child)
    assert {:ok, :live} = Holder.state(h, "alpha")
  end

  # F-573: the name's last scope still loaded, a process of it left running after its first
  # process ended, refuses the start by the unit's name; once that process ends, the start goes.
  test "a scope left loaded by a process of the name's last start refuses the next", ctx do
    %{dir: dir, systemd: systemd} = ctx
    host = Host.local("test", program!(:kill), scope: :systemd_user)
    real = Path.join(dir, "systemd-run")

    File.write!(
      real,
      "#!#{program!(:sh)}\nexec #{program!(:env)} XDG_RUNTIME_DIR=#{systemd.runtime} #{systemd.run} \"$@\"\n"
    )

    File.chmod!(real, 0o755)

    {:ok, h} =
      Holder.new(programs(host, %{systemd_run: real, systemctl: systemd.ctl}), dir,
        timeout: scaled(5_000)
      )

    unit = Holder.unit(h, "alpha")
    on_exit(fn -> SystemdUser.run(systemd, systemd.ctl, ["--user", "stop", unit <> ".scope"]) end)
    on_exit(fn -> end_recorded(dir) end)

    left = "#{program!(:sleep)} 600 >/dev/null 2>&1 </dev/null &"
    scope = ["--user", "--scope", "--collect", "--quiet", "--unit=" <> unit]

    assert {:ok, %{status: 0}} =
             SystemdUser.run(systemd, systemd.run, scope ++ [program!(:sh), "-c", left])

    assert {:refused, {:scope_loaded, ^unit}} = Holder.hold(h, "alpha", [program!(:cat)])
    assert {:ok, :absent} = Holder.state(h, "alpha")

    stop!(systemd, unit <> ".scope")

    assert {:ok, _socket} =
             await(fn ->
               case Holder.hold(h, "alpha", [program!(:sh), "-c", echo_tail!(dir)]) do
                 {:ok, socket} -> {:ok, socket}
                 {:refused, {:scope_loaded, _}} = refused -> refused
               end
             end)
  end

  # F-695: the agent ended and left a child in its scope. The settle stops the unit, names the
  # child, and the next hold goes on.
  test "a scope an ended agent's child kept loaded is stopped, and the start goes on", ctx do
    %{dir: dir, systemd: systemd} = ctx
    {h, p, unit} = real_holder!(dir, systemd)

    # The child ignores the hangup its terminal sends when the agent ends, as a server does. It
    # writes its pid once the trap is set, and the agent ends only then.
    child_file = Path.join(dir, "child")

    File.write!(Path.join(dir, "child.sh"), """
    trap '' HUP
    echo $$ > "$1.tmp" && #{program!(:mv)} "$1.tmp" "$1"
    exec #{program!(:sleep)} 600
    """)

    left =
      ~s(#{program!(:sh)} "$0" "$1" >/dev/null 2>&1 </dev/null &) <>
        " " <> shell_until_file(child_file)

    argv = [program!(:sh), "-c", left, Path.join(dir, "child.sh"), child_file]
    assert {:ok, _} = Holder.Process.hold(p, "alpha", argv)
    assert {:ok, reading} = Holder.Process.await_dead(p, "alpha", scaled(5_000))
    assert Holder.Process.dead?(reading)
    child = String.to_integer(String.trim(File.read!(child_file)))
    assert alive?(child)

    assert {:ok, {:stopped, %{unit: ^unit, procs: [%{pid: ^child, args: args}]}}} =
             Holder.Process.settle_scope(p, "alpha")

    assert args =~ "sleep 600"
    assert {:ok, :ended} = await(fn -> if alive?(child), do: :alive, else: {:ok, :ended} end)
    assert {:ok, :not_loaded} = Holder.Process.settle_scope(p, "alpha")
    assert {:ok, _} = Holder.Process.hold(p, "alpha", [program!(:sh), "-c", echo_tail!(dir)])
    assert {:ok, :live} = Holder.state(h, "alpha")
  end

  # F-1016: what a stop does with a child that ignores TERM. The unit's own bound ends it. A
  # settle that gives up first says what is left, and one after it finds the unit gone.
  test "an ended agent's child that ignores TERM is told as left, then ended by its unit", ctx do
    %{dir: dir, systemd: systemd} = ctx
    {_h, p, unit} = real_holder!(dir, systemd)
    child_file = Path.join(dir, "child")

    File.write!(Path.join(dir, "child.sh"), """
    trap '' HUP TERM
    echo $$ > "$1.tmp" && #{program!(:mv)} "$1.tmp" "$1"
    exec #{program!(:sleep)} 600
    """)

    left =
      ~s(#{program!(:sh)} "$0" "$1" >/dev/null 2>&1 </dev/null &) <>
        " " <> shell_until_file(child_file)

    argv = [program!(:sh), "-c", left, Path.join(dir, "child.sh"), child_file]
    assert {:ok, _} = Holder.Process.hold(p, "alpha", argv, stop_within: scaled(3_000))
    assert {:ok, _} = Holder.Process.await_dead(p, "alpha", scaled(5_000))
    child = String.to_integer(String.trim(File.read!(child_file)))

    assert {:unknown, {:left, %{unit: ^unit, count: 1, pids: [^child], says: says}}} =
             Holder.Process.empty_scope(p, "alpha", stop_timeout: @subject_stop_timeout)

    assert says =~ "(pid #{child})"
    empty = fn -> Holder.Process.empty_scope(p, "alpha") end
    assert {:ok, []} = await(empty, scaled(10_000))
    refute alive?(child)
  end

  # F-695: while the agent runs, its scope is never stopped: by its live socket, or, with the
  # socket's file gone, by the agent's pid in the unit.
  test "a scope whose agent still runs is refused, and nothing is stopped", ctx do
    %{dir: dir, systemd: systemd} = ctx
    {_h, p, unit} = real_holder!(dir, systemd)

    assert {:ok, socket} = Holder.Process.hold(p, "alpha", [program!(:sleep), "600"])

    assert {:ok, %{"alpha" => %{process: :live}}} =
             Holder.Process.read(p, ["alpha"], wait: scaled(5_000))

    assert {:refused, {:live, "alpha"}} = Holder.Process.settle_scope(p, "alpha")

    File.rm!(socket)
    assert {:refused, {:scope_loaded, ^unit}} = Holder.Process.settle_scope(p, "alpha")
    assert {:ok, %{"alpha" => %{process: :live}}} = Holder.Process.read(p, ["alpha"])
  end

  # A holder on the host's real user systemd: `systemd-run` and `systemctl` behind a shell that
  # names the user bus's runtime directory. Its unit is stopped when the test ends.
  defp real_holder!(dir, systemd) do
    host = Host.local("test", program!(:kill), scope: :systemd_user)
    run = bus(dir, "systemd-run", systemd.run, systemd)
    ctl = bus(dir, "systemctl", systemd.ctl, systemd)
    programs = programs(host, %{systemd_run: run, systemctl: ctl})
    {:ok, h} = Holder.new(programs, dir, timeout: scaled(5_000))
    {:ok, p} = Holder.Process.new(programs, h)
    unit = Holder.unit(h, "alpha")
    on_exit(fn -> SystemdUser.run(systemd, systemd.ctl, ["--user", "stop", unit <> ".scope"]) end)
    {h, p, unit}
  end

  defp bus(dir, name, program, systemd) do
    path = Path.join(dir, name)
    env = "#{program!(:env)} XDG_RUNTIME_DIR=#{systemd.runtime}"
    File.write!(path, "#!#{program!(:sh)}\nexec #{env} #{program} \"$@\"\n")
    File.chmod!(path, 0o755)
    path
  end

  # Starts a transient service, standing in for the app's unit, that runs the holder's command
  # and then stays up. Answers the held process's pid and the service's unit.
  defp hold_in_unit!(h, dir, systemd) do
    unit = "caf-test-app-#{System.pid()}-#{System.unique_integer([:positive])}"
    pids = Path.join(dir, "alpha.pids")
    script = ~s(echo "$$" > "$0.tmp" && #{program!(:mv)} "$0.tmp" "$0"; #{echo_tail!(dir)})
    {:ok, argv} = Holder.hold_argv(h, "alpha", [program!(:sh), "-c", script, pids], [])
    on_exit(fn -> end_recorded(dir) end)
    on_exit(fn -> SystemdUser.run(systemd, systemd.ctl, ["--user", "stop", unit]) end)

    app =
      [
        "--user",
        "--quiet",
        "--collect",
        "--expand-environment=no",
        "--unit=" <> unit,
        "-p",
        "KillMode=control-group"
      ] ++
        ["--", program!(:sh), "-c", ~s("$@"; exec #{program!(:sleep)} 600), "sh" | argv]

    assert {:ok, %{status: 0}} = SystemdUser.run(systemd, systemd.run, app)
    assert {:ok, text} = await(fn -> File.read(pids) end)
    {String.to_integer(String.trim(text)), unit}
  end

  defp stop!(systemd, unit) do
    assert {:ok, %{status: 0}} = SystemdUser.run(systemd, systemd.ctl, ["--user", "stop", unit])
  end
end
