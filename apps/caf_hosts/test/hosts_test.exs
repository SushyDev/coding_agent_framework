defmodule CodingAgentFramework.HostsTest do
  # Each test is named for the Host.tla property it checks. No remote machine: the host's ssh
  # is a stand-in that drops ssh's own arguments and runs the command here with the host's own
  # PATH, a directory of links the test adds to and removes from; while the test's `down` file
  # exists, it exits 255 as ssh does for a host it cannot reach, and while `hang` exists it
  # never answers, as a host asleep does. It writes each destination to `dests`, and its caf
  # profile is the test's PATH: a host that runs the pool host module (F-380). Its `/etc/caf-host`
  # is the test's `caf-host` directory, which names each program in caf's profile (F-375).
  use ExUnit.Case, async: true

  doctest CodingAgentFramework.Hosts

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Host, Hosts, Programs}

  setup do
    dir = test_dir()
    bin = Path.join(dir, "bin")
    File.mkdir_p!(bin)

    for name <- Hosts.needs(Host.local("x", "/bin/kill")),
        do: link(bin, Atom.to_string(name), program!(name))

    # `Programs.find/3` names the kernel with `uname -s`, which coreutils has beside kill.
    link(bin, "uname", Path.join(Path.dirname(program!(:kill)), "uname"))

    File.write!(Path.join(dir, "ssh"), """
    #!#{program!(:bash)}
    [ -e "#{dir}/down" ] && exit 255
    [ -e "#{dir}/hang" ] && exec #{program!(:sleep)} 30
    while :; do case $1 in -o|-l) shift 2 ;; --) shift; break ;; -*) shift ;; *) break ;; esac; done
    echo "$1" >> "#{dir}/dests"
    shift
    line="$*" caf="#{Host.caf_path()}"
    PATH="#{bin}" exec #{program!(:sh)} -c "${line//"$caf"/#{bin}}"
    """)

    File.chmod!(Path.join(dir, "ssh"), 0o755)
    mac = Host.ssh("mac", Path.join(dir, "ssh"), "mac", program!(:kill))

    hosts =
      start_supervised!({Hosts, hosts: %{"mac" => %{host: mac, dir: "/caf"}}, retry: 60_000})

    facts = Path.join(dir, "caf-host")
    File.mkdir_p!(facts)
    names = Hosts.needs(Host.local("x", "/bin/kill"))
    lines = for n <- names, do: "#{n}\t#{Host.caf_path()}/#{n}\n"
    File.write!(Path.join(facts, "programs"), ["os\tLinux\n" | lines])
    File.write!(Path.join(facts, "locale"), "C.UTF-8\n")

    %{dir: dir, bin: bin, hosts: hosts, facts: facts}
  end

  defp link(bin, name, target), do: File.ln_s!(target, Path.join(bin, name))

  defp ssh_count(c), do: c.dir |> Path.join("dests") |> File.read!() |> String.split() |> length()

  # A part with pool hosts, its `/etc/caf-host` the test's stand-in.
  defp pool(c, decls, id) do
    opts = [hosts: decls, dir: Path.join(c.dir, "pool"), pool: %{revision: "r1"}, facts: c.facts]
    start_supervised!(Supervisor.child_spec({Hosts, opts}, id: id))
  end

  test "placed: a host with every program takes work, and a read of it costs no ssh", c do
    assert {:ok, %{programs: programs, dir: "/caf", env: [], ssh_env: []}} =
             Hosts.reach(c.hosts, "mac", :place, 5_000)

    assert programs.paths.dtach == Path.join(c.bin, "dtach")
    assert %{"mac" => %{state: :ready}} = Hosts.states(c.hosts)

    # Work already placed reads the programs kept, even while the host does not answer.
    File.write!(Path.join(c.dir, "down"), "")
    assert {:ok, %{programs: ^programs}} = Hosts.reach(c.hosts, "mac", :reach, 5_000)
  end

  test "a pool host's entry names the host module's server unless it names its own (F-387)", c do
    mac = Host.ssh("mac", Path.join(c.dir, "ssh"), "mac", program!(:kill))

    decls = %{
      "pool" => %{host: mac, dir: "/caf", pool: true},
      "own" => %{host: mac, dir: "/caf", pool: true, postgres: "/srv/pg"},
      "plain" => %{host: mac, dir: "/caf"}
    }

    hosts = pool(c, decls, :pool)

    assert {:ok, %{postgres: "/etc/caf-host/postgres"}} =
             Hosts.reach(hosts, "pool", :place, 5_000)

    assert {:ok, %{postgres: "/srv/pg"}} = Hosts.reach(hosts, "own", :place, 5_000)
    assert {:ok, plain} = Hosts.reach(hosts, "plain", :place, 5_000)
    refute Map.has_key?(plain, :postgres)
  end

  test "a pool host is reached as caf with caf's PATH, unless its entry names a user (F-380)",
       c do
    mac = Host.ssh("mac", Path.join(c.dir, "ssh"), "mac", program!(:kill))
    me = Host.ssh("me", Path.join(c.dir, "ssh"), "me@mac", program!(:kill))

    decls = %{
      "pool" => %{host: mac, dir: "/caf", pool: true},
      "me" => %{host: me, dir: "/caf", pool: true, env: [{"PATH", c.bin}]},
      "path" => %{host: mac, dir: "/caf", pool: true, env: [{"PATH", c.bin}, {"A", "1"}]},
      "plain" => %{host: mac, dir: "/caf"}
    }

    hosts = pool(c, decls, :pool)

    assert {:ok, %{env: [{"PATH", "/etc/profiles/per-user/caf/bin"}]} = pool} =
             Hosts.reach(hosts, "pool", :place, 5_000)

    assert Host.caf?(pool.programs.host)
    # Read from what the module publishes, by its path in caf's profile (F-375).
    assert pool.programs.paths.dtach == "/etc/profiles/per-user/caf/bin/dtach"

    assert {:ok, %{host: %{reach: {:ssh, _, "caf@mac"}}, path: "/etc/profiles/per-user/caf/bin"}} =
             Hosts.beat_of(hosts, "pool")

    # Reached as caf, but its env names a PATH of its own: that one is kept, and none is added.
    assert {:ok, %{env: [{"PATH", bin}, {"A", "1"}]} = path} =
             Hosts.reach(hosts, "path", :place, 5_000)

    assert bin == c.bin and Host.caf?(path.programs.host)
    assert {:ok, %{env: [{"PATH", ^bin}]} = own} = Hosts.reach(hosts, "me", :place, 5_000)
    refute Host.caf?(own.programs.host)
    assert {:ok, %{env: []} = plain} = Hosts.reach(hosts, "plain", :place, 5_000)
    refute Host.caf?(plain.programs.host)

    dests = c.dir |> Path.join("dests") |> File.read!() |> String.split()
    assert Enum.uniq(dests) -- ["caf@mac", "me@mac", "mac"] == []
    assert "caf@mac" in dests and "me@mac" in dests and "mac" in dests
  end

  test "a caf pool host's programs and locale are read from /etc/caf-host in one ssh (F-375)",
       c do
    mac = Host.ssh("mac", Path.join(c.dir, "ssh"), "mac", program!(:kill))
    me = Host.ssh("me", Path.join(c.dir, "ssh"), "me@mac", program!(:kill))
    hosts = pool(c, %{"pool" => %{host: mac, dir: "/caf", pool: true}}, :read)

    # Gone from the PATH, so a find would refuse it: the file still names it.
    File.rm!(Path.join(c.bin, "dtach"))

    assert {:ok, %{programs: programs}} = Hosts.reach(hosts, "pool", :place, 5_000)
    assert ssh_count(c) == 1
    assert Programs.os(programs) == :linux and Programs.charmap(programs) == "UTF-8"
    assert {:ok, "/etc/profiles/per-user/caf/bin/dtach"} = Programs.fetch(programs, :dtach)

    # Each placement reads the files again, as a find did: one more ssh, and no rsync version.
    assert {:ok, %{programs: ^programs}} = Hosts.reach(hosts, "pool", :place, 5_000)
    assert ssh_count(c) == 2

    # A pool host reached as another user is not caf's: its programs are found as before.
    named = pool(c, %{"me" => %{host: me, dir: "/caf", pool: true}}, :named)
    assert {:refused, {:no_program, "me", [:dtach]}} = Hosts.reach(named, "me", :place, 5_000)
  end

  test "a caf pool host without the published files is refused by name, never found", c do
    mac = Host.ssh("mac", Path.join(c.dir, "ssh"), "mac", program!(:kill))
    hosts = pool(c, %{"pool" => %{host: mac, dir: "/caf", pool: true}}, :facts)
    File.rm!(Path.join(c.facts, "locale"))

    assert {:refused, {:no_facts, "pool", [:locale]}} = Hosts.reach(hosts, "pool", :place, 5_000)
    assert %{"pool" => %{state: :lacking}} = Hosts.states(hosts)

    File.rm!(Path.join(c.facts, "programs"))

    assert {:refused, {:no_facts, "pool", [:programs, :locale]}} =
             Hosts.reach(hosts, "pool", :place, 5_000)

    # One ssh each: the read alone, no find after it.
    assert ssh_count(c) == 2

    # A file that lacks a program needed, or names another locale, is refused for it.
    File.write!(Path.join(c.facts, "programs"), "os\tLinux\nsh\t/p/sh\n")
    File.write!(Path.join(c.facts, "locale"), "en_US.UTF-8\n")

    assert {:refused, {:other_locale, "pool", "C.UTF-8", "en_US.UTF-8"}} =
             Hosts.reach(hosts, "pool", :place, 5_000)

    File.write!(Path.join(c.facts, "locale"), "C.UTF-8\n")
    assert {:refused, {:no_program, "pool", missing}} = Hosts.reach(hosts, "pool", :place, 5_000)
    assert :dtach in missing and :sh not in missing
  end

  test "a caf pool host's facts are read through CRLF and blanks, and an empty locale is none",
       c do
    mac = Host.ssh("mac", Path.join(c.dir, "ssh"), "mac", program!(:kill))
    hosts = pool(c, %{"pool" => %{host: mac, dir: "/caf", pool: true}}, :crlf)

    # A locale file that exists with no line is no locale, never the locale "".
    File.write!(Path.join(c.facts, "locale"), "")
    assert {:refused, {:no_facts, "pool", [:locale]}} = Hosts.reach(hosts, "pool", :place, 5_000)
    File.write!(Path.join(c.facts, "locale"), " \r\n")
    assert {:refused, {:no_facts, "pool", [:locale]}} = Hosts.reach(hosts, "pool", :place, 5_000)

    # Written on a system whose lines end in CRLF: the same locale and paths.
    File.write!(Path.join(c.facts, "locale"), "C.UTF-8\r\n")
    crlf = c.facts |> Path.join("programs") |> File.read!() |> String.replace("\n", "\r\n")
    File.write!(Path.join(c.facts, "programs"), crlf)

    assert {:ok, %{programs: programs}} = Hosts.reach(hosts, "pool", :place, 5_000)
    assert {:ok, "/etc/profiles/per-user/caf/bin/dtach"} = Programs.fetch(programs, :dtach)
    assert Programs.os(programs) == :linux

    # A path left empty, or not absolute, is dropped as a line with no tab is.
    lines = String.replace(crlf, "dtach\t/etc/profiles/per-user/caf/bin/dtach", "dtach\t \r")
    File.write!(Path.join(c.facts, "programs"), String.replace(lines, "flock\t/", "flock /"))

    assert {:refused, {:no_program, "pool", missing}} = Hosts.reach(hosts, "pool", :place, 5_000)
    assert Enum.sort(missing) == [:dtach, :flock]
  end

  test "NotPlacedAway: a ready host that stops answering refuses new work, then joins", c do
    assert {:ok, _} = Hosts.reach(c.hosts, "mac", :place, 5_000)
    File.write!(Path.join(c.dir, "down"), "")
    assert {:refused, {:host_away, "mac"}} = Hosts.reach(c.hosts, "mac", :place, 5_000)
    assert %{"mac" => %{state: :away}} = Hosts.states(c.hosts)

    # Within its retry interval, a read of work there answers from what is kept.
    assert {:unknown, {:host_away, "mac"}} = Hosts.reach(c.hosts, "mac", :reach, 5_000)

    File.rm!(Path.join(c.dir, "down"))
    assert {:ok, _} = Hosts.reach(c.hosts, "mac", :place, 5_000)
  end

  test "Answered: a host that never answers is refused at the placement's bound", c do
    File.write!(Path.join(c.dir, "hang"), "")
    begun = System.monotonic_time(:millisecond)
    assert {:refused, {:host_away, "mac"}} = Hosts.reach(c.hosts, "mac", :place, 300)
    assert System.monotonic_time(:millisecond) - begun < 2_000
  end

  test "MissingOnlyLacking: every program missing is named, and found once it is added", c do
    for name <- ["dtach", "flock"], do: File.rm!(Path.join(c.bin, name))

    assert {:refused, {:no_program, "mac", missing}} = Hosts.reach(c.hosts, "mac", :place, 5_000)
    assert Enum.sort(missing) == [:dtach, :flock]

    for name <- [:dtach, :flock], do: link(c.bin, Atom.to_string(name), program!(name))
    assert {:ok, _} = Hosts.reach(c.hosts, "mac", :place, 5_000)
  end

  # F-663: the find only asks for caffeinate's path, so any executable file stands in for it.
  test "MissingOnlyLacking: an awake host without caffeinate is refused by name, and joins once it has it",
       c do
    mac = Host.ssh("mac", Path.join(c.dir, "ssh"), "mac", program!(:kill))

    decls = %{
      "awake" => %{host: mac, dir: "/caf", awake: true},
      "plain" => %{host: mac, dir: "/caf"}
    }

    hosts = start_supervised!({Hosts, hosts: decls, retry: 60_000}, id: :awake)

    assert {:refused, {:no_program, "awake", [:caffeinate]}} =
             Hosts.reach(hosts, "awake", :place, 5_000)

    assert {:refused, {:no_program, "awake", [:caffeinate]}} = Hosts.held(hosts, "awake")

    # A host that does not declare it never needs it.
    assert {:ok, %{programs: plain}} = Hosts.reach(hosts, "plain", :place, 5_000)
    refute plain.host.awake or Map.has_key?(plain.paths, :caffeinate)

    link(c.bin, "caffeinate", program!(:sleep))
    assert {:ok, %{programs: programs}} = Hosts.reach(hosts, "awake", :place, 5_000)
    assert programs.host.awake and programs.paths.caffeinate == Path.join(c.bin, "caffeinate")
  end

  test "an awake caf pool host is refused when its published programs lack caffeinate (F-663)",
       c do
    mac = Host.ssh("mac", Path.join(c.dir, "ssh"), "mac", program!(:kill))
    hosts = pool(c, %{"pool" => %{host: mac, dir: "/caf", pool: true, awake: true}}, :awake_pool)

    assert {:refused, {:no_program, "pool", [:caffeinate]}} =
             Hosts.reach(hosts, "pool", :place, 5_000)

    line = "caffeinate\t#{Host.caf_path()}/caffeinate\n"
    File.write!(Path.join(c.facts, "programs"), line, [:append])
    assert {:ok, %{programs: programs}} = Hosts.reach(hosts, "pool", :place, 5_000)
    assert programs.host.awake and Host.caf?(programs.host)
  end

  test "an awake that is not a boolean stops the start, naming the host (F-663)", c do
    mac = Host.ssh("mac", Path.join(c.dir, "ssh"), "mac", program!(:kill))
    opts = [hosts: %{"mac" => %{host: mac, dir: "/caf", awake: "yes"}}]
    assert {:error, {{:refused, {:awake, "mac"}}, _}} = start_supervised({Hosts, opts}, id: :bad)
  end

  test "a host's programs are found on its entry's env PATH, not only on ssh's own", c do
    brew = Path.join(c.dir, "brew bin")
    File.mkdir_p!(brew)

    for name <- ["dtach", "flock"] do
      File.rm!(Path.join(c.bin, name))
      link(brew, name, program!(String.to_atom(name)))
    end

    mac = Host.ssh("mac", Path.join(c.dir, "ssh"), "mac", program!(:kill))
    path = "#{brew}:#{c.bin}"
    decl = %{host: mac, dir: "/caf", env: [{"PATH", path}]}
    brewed = start_supervised!({Hosts, hosts: %{"mac" => decl}, retry: 60_000}, id: :brewed)

    assert {:refused, {:no_program, "mac", missing}} = Hosts.reach(c.hosts, "mac", :place, 5_000)
    assert Enum.sort(missing) == [:dtach, :flock]
    assert {:ok, %{programs: programs}} = Hosts.reach(brewed, "mac", :place, 5_000)
    assert {:ok, dtach} = CodingAgentFramework.Programs.fetch(programs, :dtach)
    assert String.starts_with?(dtach, brew)
  end

  test "an rsync too old for the copy is refused with what it says it is", c do
    File.rm!(Path.join(c.bin, "rsync"))
    old = Path.join(c.dir, "openrsync")
    File.write!(old, "#!#{program!(:sh)}\necho 'openrsync: protocol version 29'\n")
    File.chmod!(old, 0o755)
    link(c.bin, "rsync", old)

    assert {:refused, {:old_rsync, "mac", "openrsync: protocol version 29"}} =
             Hosts.reach(c.hosts, "mac", :place, 5_000)
  end

  describe "a host for a node (F-891)" do
    setup c do
      mac = Host.ssh("mac", Path.join(c.dir, "ssh"), "mac", program!(:kill))
      # The profile is a link, as on a real host: a new one is another directory behind it.
      profile(c, "one")

      %{
        node:
          pool(c, %{"mac" => %{host: mac, dir: "/caf", pool: true, node: %{home: "/n"}}}, :node)
      }
    end

    # Publishes the programs' directory `name`, with `changed` in place of the ones there.
    defp profile(c, name, changed \\ []) do
      dir = Path.join(c.dir, "profile-#{name}")
      File.mkdir_p!(dir)
      kept = File.ls!(c.bin) -- for({program, _} <- changed, do: to_string(program))
      for file <- kept, do: File.cp_r!(Path.join(c.bin, file), Path.join(dir, file))

      for {program, body} <- changed do
        path = Path.join(dir, to_string(program))
        File.write!(path, "#!#{program!(:sh)}\n#{body}\n")
        File.chmod!(path, 0o755)
      end

      File.rm_rf!(c.bin)
      File.ln_s!(dir, c.bin)
    end

    defp place(c), do: Hosts.reach(c.node, "mac", :place, 5_000)

    test "its git and netcat are asked once for each profile it publishes", c do
      assert {:ok, _} = place(c)
      assert ssh_count(c) == 2
      for _ <- 1..3, do: assert({:ok, _} = place(c))
      assert ssh_count(c) == 5

      profile(c, "two")
      assert {:ok, _} = place(c)
      assert ssh_count(c) == 7
    end

    test "a git too old is refused by name, and the host joins with its next profile", c do
      real = File.read_link!(Path.join(c.bin, "git"))
      profile(c, "old", git: "echo 'git version 2.42.4'")
      assert place(c) == {:refused, {:old_git, "mac", "git version 2.42.4"}}
      assert ssh_count(c) == 2
      # The same profile says the same: it is not asked again.
      assert place(c) == {:refused, {:old_git, "mac", "git version 2.42.4"}}
      assert ssh_count(c) == 3
      assert Hosts.held(c.node, "mac") == {:refused, {:old_git, "mac", "git version 2.42.4"}}

      profile(c, "new", git: "exec #{real} \"$@\"")
      assert {:ok, _} = place(c)
    end

    test "another netcat than the profile's is refused by its path", c do
      profile(c, "bsd", nc: "echo 'usage: nc [-46CDdFhklNnrStUuvZz] [-I length]' >&2; exit 1")
      nc = Host.caf_path() <> "/nc"
      assert place(c) == {:refused, {:other_netcat, "mac", nc}}
    end

    test "a check with no answer is unknown, and nothing is kept from it", c do
      assert {:ok, _} = place(c)
      profile(c, "cut", git: "exit 1")
      assert place(c) == {:unknown, {:node_check, "mac"}}
      assert %{"mac" => %{state: :ready}} = Hosts.states(c.node)
      # Asked again at the next placement, of the same profile.
      before = ssh_count(c)
      assert place(c) == {:unknown, {:node_check, "mac"}}
      assert ssh_count(c) == before + 2
    end

    test "a host with no profile is refused by name", c do
      File.rm!(c.bin)
      File.write!(c.bin, "")
      assert place(c) == {:refused, {:no_facts, "mac", [:profile]}}
    end
  end

  # F-332: the locale a host declares is the one every command there runs in; a host that lacks
  # it is refused at the placement with what its `locale charmap` printed, never run in `C`.
  test "a host that lacks the locale it declares is refused with the reason", c do
    mac = Host.ssh("mac", Path.join(c.dir, "ssh"), "mac", program!(:kill), locale: "xx_XX.UTF-8")
    decl = %{host: mac, dir: "/caf"}
    lacking = start_supervised!({Hosts, hosts: %{"mac" => decl}, retry: 60_000}, id: :lacking)

    assert {:refused, {:no_locale, "mac", "xx_XX.UTF-8", charmap}} =
             Hosts.reach(lacking, "mac", :place, 5_000)

    # The `C` locale's own map: glibc's name for ASCII, or macOS's.
    assert charmap in ["ANSI_X3.4-1968", "US-ASCII"]

    assert %{"mac" => %{state: :lacking}} = Hosts.states(lacking)

    # The default, C.UTF-8, which glibc 2.35 and later has built in.
    assert {:ok, %{programs: programs}} = Hosts.reach(c.hosts, "mac", :place, 5_000)
    assert CodingAgentFramework.Programs.charmap(programs) == "UTF-8"
  end

  test "a host the app did not declare is refused by name", c do
    assert {:refused, {:no_host, "pi"}} = Hosts.reach(c.hosts, "pi", :place, 5_000)
  end
end
