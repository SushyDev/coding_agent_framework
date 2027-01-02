defmodule CodingAgentFramework.Deploy.BuilderTest do
  # F-891, unit 6a: a build on one pool host, a test sshd whose "host" is this machine. The project is a
  # repository of the test's own, and its build a script that compiles as make does: a source newer than
  # what was made of it is read again.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Copies, Host, Hosts, Jobs, Programs, Scheduler, TestSshd}
  alias CodingAgentFramework.Deploy.Builder

  @gb 1_000_000_000

  setup do
    dir = test_dir()
    on_exit(fn -> end_recorded(dir) end)
    repo = Path.join(dir, "src/web")
    File.mkdir_p!(Path.join(repo, "src"))
    git(repo, ["init", "-q"])
    File.write!(Path.join(repo, ".gitignore"), "made/\nout/\n")

    # `src/wait` waits (bounded) for the test's `go`, and `src/fail` fails.
    File.write!(Path.join(repo, "build"), """
    echo "$CAF_BUILD_COMMIT" >> "#{dir}/ran"
    if [ -e src/wait ]; then
      #{shell_until_file("#{dir}/go")}
    fi
    [ ! -e src/fail ] || { mkdir -p out; echo half > out/half; exit 3; }
    mkdir -p made out
    for f in src/*; do
      m=made/${f#src/}
      if [ ! -e "$m" ] || [ "$f" -nt "$m" ]; then cat "$f" > "$m"; fi
      cp "$m" out/
    done
    [ ! -e src/link ] || { ln -s "$(cat src/link)" out/into; rm out/link; }
    echo "$CAF_BUILD_COMMIT" > out/commit
    """)

    bin = Path.join(dir, "bin")
    File.mkdir_p!(bin)

    for name <- Hosts.needs(Host.local("x", "/bin/kill")),
        do: File.ln_s!(program!(name), Path.join(bin, Atom.to_string(name)))

    # A stand-in, since nix's own would write on this machine. It notes what it is asked, and whether
    # the release is in its place already.
    script(Path.join(bin, "nix-store"), """
    #!#{program!(:sh)}
    commit=${4#*/roots/}
    [ -e "${4%/roots/*}/releases/${commit%%/*}" ] && in=there || in=absent
    echo "$2 $4 $in" >> "#{dir}/nix"
    """)

    # Every worktree's files are of 2001, as those of an instance whose clock is behind the host's.
    script(Path.join(dir, "old-git"), """
    #!#{program!(:sh)}
    "#{program!(:git)}" "$@" || exit
    case "$*" in *"worktree add"*)
      while [ $# -gt 2 ]; do shift; done
      echo x >> "#{dir}/adds"
      n=$(grep -c x "#{dir}/adds")
      find "$1" -type f -exec touch -t "20010101010$n" {} + ;;
    esac
    """)

    sshd = TestSshd.start(Path.join(dir, "sshd"), name: "box")
    path = bin <> ":" <> System.get_env("PATH")
    decl = %{host: sshd.host, dir: Path.join(dir, "box"), env: [{"PATH", path}], pool: true}

    hosts =
      start_supervised!(
        {Hosts, hosts: %{"box" => decl}, dir: Path.join(dir, "hosts"), pool: %{revision: "r1"}}
      )

    {:ok, world} = Agent.start_link(fn -> %{now: System.os_time(:millisecond), builder: nil} end)
    {:ok, work} = Jobs.Work.open(Path.join(dir, "jobs"))
    now = fn -> Agent.get(world, & &1.now) end

    scheduler =
      start_supervised!(
        {Scheduler,
         db: Path.join(dir, "leases.db"),
         host: "test",
         resources: %{"slot" => 1},
         holders: %{"job" => &Jobs.Work.states(work, &1)},
         clock: now,
         interval: 100,
         pool: [hosts: ["box"], beats: fn -> [beat(now.())] end, lost: scaled(600_000)]}
      )

    copies =
      start_supervised!(
        {Copies, dir: Path.join(dir, "copies"), programs: programs(), checkouts: %{"web" => repo}}
      )

    on = %{"box" => %{hosts: hosts, dir: Path.join(dir, "box")}}

    jobs =
      start_supervised!(
        {Jobs,
         dir: Path.join(dir, "jobs"),
         copies: copies,
         hosts: on,
         on_late_end: fn _ -> :ok end,
         scheduler: scheduler,
         notify: fn cue ->
           Scheduler.cue(scheduler, cue)
           if builder = Agent.get(world, & &1.builder), do: Builder.cue(builder, cue)
         end,
         pool_lost: scaled(600_000)}
      )

    config = %{
      project: "web",
      command: ["sh", "build"],
      out: "out",
      timeout: scaled(30_000),
      sync: 20_000,
      lease_wait: scaled(20_000),
      cores: 2
    }

    opts = [dir: Path.join(dir, "builds"), config: config, repo: repo, programs: programs()]
    opts = opts ++ [jobs: jobs, hosts: on, homes: %{"box" => Path.join(dir, "home")}]
    opts = opts ++ [scheduler: scheduler]
    c = %{dir: dir, repo: repo, world: world, jobs: jobs, scheduler: scheduler, opts: opts}
    Map.put(c, :builder, start(c))
  end

  defp start(c, more \\ []) do
    builder = start_supervised!({Builder, Keyword.merge(c.opts, more)})
    Agent.update(c.world, &%{&1 | builder: builder})
    builder
  end

  defp again(c, more \\ []) do
    :ok = stop_supervised(Builder)
    %{c | builder: start(c, more)}
  end

  defp beat(now) do
    %{
      host: "box",
      os: :linux,
      cores: 4,
      memory: 16 * @gb,
      free_cores: 4,
      free_memory: 16 * @gb,
      veto: [],
      beat_at: now,
      late_at: now + 60_000,
      expires_at: now + 120_000
    }
  end

  defp script(path, text) do
    File.write!(path, text)
    File.chmod!(path, 0o755)
  end

  defp git(repo, args) do
    env = [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_NOSYSTEM", "1"}]
    who = ["-c", "user.name=t", "-c", "user.email=t@example.com"]
    {text, 0} = System.cmd(program!(:git), ["-C", repo | who] ++ args, env: env)
    String.trim(text)
  end

  # A commit whose `src` has these files and no other.
  defp commit(c, files) do
    File.rm_rf!(Path.join(c.repo, "src"))
    File.mkdir_p!(Path.join(c.repo, "src"))
    for {name, text} <- files, do: File.write!(Path.join([c.repo, "src", "#{name}"]), text)
    git(c.repo, ["add", "-A"])
    git(c.repo, ["commit", "-q", "-m", "a commit"])
    git(c.repo, ["rev-parse", "HEAD"])
  end

  defp build(c, host \\ "box", commit), do: Builder.build(c.builder, host, commit)
  defp on_node(c, path), do: Path.join([c.dir, "home/node", path])
  defp release(c, commit), do: on_node(c, "releases/" <> commit)
  defp ran(c), do: c.dir |> Path.join("ran") |> File.read!() |> String.split()
  defp ran?(c), do: File.exists?(Path.join(c.dir, "ran"))
  defp go(c), do: File.write!(Path.join(c.dir, "go"), "")

  defp callers(c, n) do
    count = fn ->
      waits = Map.values(state_of(c.builder).waits)
      waits |> Enum.map(&length(&1.callers)) |> Enum.sum()
    end

    await(fn -> if count.() == n, do: {:ok, n} end, scaled(15_000))
  end

  defp began(c), do: await(fn -> if ran?(c), do: {:ok, :began} end, scaled(15_000))

  test "a release of exactly the commit is built once, as a heavy run on that host", c do
    commit = commit(c, a: "one")
    # What is not in the commit never comes: an edit, and a file git does not know.
    File.write!(Path.join(c.repo, "src/a"), "edited")
    File.write!(Path.join(c.repo, "src/new"), "new")

    assert {:ok, :built} = build(c, commit)
    assert Enum.sort(File.ls!(release(c, commit))) == ["a", "commit"]
    assert File.read!(Path.join(release(c, commit), "a")) == "one"
    assert File.read!(Path.join(release(c, commit), "commit")) == commit <> "\n"

    assert [lease] = Scheduler.leases(c.scheduler)
    assert {lease.host, to_string(lease.class)} == {"box", "heavy"}
    assert File.ls!(Path.join(c.dir, "builds")) == []
    refute git(c.repo, ["worktree", "list"]) =~ "builds"

    assert {:ok, :built} = build(c, commit)
    assert ran(c) == [commit]
  end

  test "nothing of the build before gets into a release, also when its files are newer", c do
    paths = %{programs().paths | git: Path.join(c.dir, "old-git")}
    {:ok, old} = Programs.new(programs().host, paths)
    c = again(c, programs: old)
    first = commit(c, a: "one", gone: "g", same: "s")
    second = commit(c, a: "two", same: "s")

    assert {:ok, :built} = build(c, first)
    assert File.read!(Path.join(release(c, first), "a")) == "one"
    assert {:ok, :built} = build(c, second)

    assert Enum.sort(File.ls!(release(c, second))) == ["a", "commit", "same"]
    assert File.read!(Path.join(release(c, second), "a")) == "two"
  end

  test "a build removes every release but its own and those that are named or run", c do
    names = for name <- ~w(current previous began old), do: {name, String.duplicate(name, 2)}

    for {name, release} <- names do
      for path <- ["releases/#{release}", "roots/#{release}"], do: File.mkdir_p!(on_node(c, path))
      link = on_node(c, name)
      if name in ~w(current previous), do: File.ln_s!("releases/#{release}", link)
      if name == "began", do: File.write!(link, "#{release} boot-1 0 s0\n")
    end

    # What a removal cut before its end left.
    File.mkdir_p!(on_node(c, "releases/.old-x/bin"))
    commit = commit(c, a: "one")
    assert {:ok, :built} = build(c, commit)
    kept = Enum.sort([commit, "currentcurrent", "previousprevious", "beganbegan"])
    assert Enum.sort(File.ls!(on_node(c, "releases"))) == kept
    assert Enum.sort(File.ls!(on_node(c, "roots"))) == kept

    # A lock that cannot be opened keeps the old ones, and the build is done all the same.
    File.rm!(on_node(c, "lock"))
    File.mkdir!(on_node(c, "lock"))
    commit = commit(c, a: "two")
    assert {:ok, :built} = build(c, commit)
    assert Enum.sort(File.ls!(on_node(c, "releases"))) == Enum.sort([commit | kept])
  end

  test "a build that fails leaves no release, and the next one removes what a cut one left", c do
    bad = commit(c, fail: "f")
    assert {:refused, {:build_failed, log}} = build(c, bad)
    assert File.exists?(log)
    refute File.exists?(release(c, bad))

    File.mkdir_p!(on_node(c, "releases/.new-" <> bad))
    left = Path.join(c.dir, "builds/box-" <> bad)
    git(c.repo, ["worktree", "add", "-q", "--detach", left, bad])

    good = commit(c, a: "one")
    assert {:ok, :built} = build(c, good)
    assert File.ls!(on_node(c, "releases")) == [good]
    refute File.exists?(left)
    refute git(c.repo, ["worktree", "list"]) =~ "builds"
  end

  test "the same call twice, and again after a restart, is one job", c do
    commit = commit(c, wait: "w")
    asked = for _ <- 1..2, do: Task.async(fn -> build(c, commit) end)
    began(c)
    callers(c, 2)

    c = again(c)

    assert [{:unknown, {:exit, _}}, {:unknown, {:exit, _}}] =
             Task.await_many(asked, scaled(5_000))

    third = Task.async(fn -> build(c, commit) end)
    callers(c, 1)
    go(c)
    assert {:ok, :built} = Task.await(third, scaled(30_000))
    assert ran(c) == [commit]
    assert length(Jobs.rows(c.jobs)) == 1
  end

  test "another commit waits for the build under way, since both use one copy", c do
    first = commit(c, wait: "w")
    second = commit(c, a: "one")
    one = Task.async(fn -> build(c, first) end)
    began(c)
    two = Task.async(fn -> build(c, second) end)
    callers(c, 2)
    assert ran(c) == [first]

    go(c)
    assert [{:ok, :built}, {:ok, :built}] = Task.await_many([one, two], scaled(30_000))
    assert ran(c) == [first, second]
    assert Enum.sort(File.ls!(release(c, second))) == ["a", "commit"]
  end

  # A `Scheduler` with a quiet window of the host, which the builder alone asks.
  defp quiet(c, from, to) do
    now = Agent.get(c.world, & &1.now)
    at = &(&1 |> DateTime.from_unix!(:millisecond) |> Calendar.strftime("%H:%M"))
    window = %{from: at.(now + from), to: at.(now + to), tz: "Etc/UTC"}

    opts = [
      db: Path.join(c.dir, "quiet.db"),
      host: "test",
      resources: %{"slot" => 1},
      holders: %{},
      clock: fn -> now end,
      interval: 60_000,
      pool: [hosts: ["box"], beats: fn -> [] end, quiet: %{"box" => [window]}]
    ]

    {start_supervised!({Scheduler, opts}, id: :quiet), now}
  end

  test "a build that could run into a quiet window is refused, and on a held host too", c do
    commit = commit(c, a: "one")
    {scheduler, now} = quiet(c, 60_000, 7_200_000)
    c = again(c, scheduler: scheduler)

    assert {:refused, {:quiet, until}} = build(c, commit)
    assert until > now + 3_600_000

    {:ok, :held} = Scheduler.hold_host(scheduler, "box", "hot")
    assert {:refused, {:held, "hot"}} = build(c, commit)
    refute ran?(c)
  end

  test "a build runs in a quiet window that the operator lifted", c do
    commit = commit(c, a: "one")
    {scheduler, _now} = quiet(c, -3_600_000, 7_200_000)
    c = again(c, scheduler: scheduler)

    assert {:refused, {:quiet, until}} = build(c, commit)
    assert {:ok, {:lifted, ^until}} = Scheduler.release_host(scheduler, "box")
    assert {:ok, :built} = build(c, commit)
  end

  test "a build of a commit not here, or for a host with no node, is refused", c do
    none = String.duplicate("0", 40)
    assert {:refused, {:no_commit, ^none}} = build(c, none)
    assert {:refused, {:bad, :commit}} = build(c, "HEAD")
    assert {:refused, {:not_a_node, "other"}} = build(c, "other", none)
    refute ran?(c)
  end

  test "what a release uses in the nix store is kept for it before it is in its place", c do
    # Paths that are there: devenv's programs come from nix on each machine the tests run on.
    [used, linked] =
      for program <- [:sh, :git] do
        ["/", "nix", "store", name | _] = program |> program!() |> physical!() |> Path.split()
        Path.join("/nix/store", name)
      end

    gone = "/nix/store/#{String.duplicate("0", 32)}-not-there"
    commit = commit(c, a: "#!#{used}/bin/sh\n", b: gone <> "\n")
    assert {:ok, :built} = build(c, commit)
    assert rooted(c) == ["#{used} #{root(c, commit, used)} absent"]

    # No text of this release names the path, so only the link leads there.
    File.rm!(Path.join(c.dir, "nix"))
    commit = commit(c, link: linked <> "/bin/git")
    assert {:ok, :built} = build(c, commit)
    assert File.read_link!(Path.join(release(c, commit), "into")) == linked <> "/bin/git"
    assert rooted(c) == ["#{linked} #{root(c, commit, linked)} absent"]
  end

  defp root(c, commit, path), do: on_node(c, "roots/#{commit}/#{Path.basename(path)}")
  defp rooted(c), do: c.dir |> Path.join("nix") |> File.read!() |> String.split("\n", trim: true)

  # `Jobs` as the builder sees it, whose first five reads of an ended job get no answer. From the first of
  # them on no cue comes either.
  defmodule Busy do
    use GenServer

    def start_link({jobs, quiet}), do: GenServer.start_link(__MODULE__, {jobs, quiet, 5})

    @impl true
    def init(s), do: {:ok, s}

    @impl true
    def handle_call(request, _from, {jobs, quiet, left}) do
      answer = GenServer.call(jobs, request, 60_000)

      with {:get, _id} <- request,
           %{} = row <- answer,
           true <- left > 0 and CodingAgentFramework.Deploy.Build.answer(row) != nil do
        quiet.()
        {:reply, {:unknown, :store_busy}, {jobs, quiet, left - 1}}
      else
        _ -> {:reply, answer, {jobs, quiet, left}}
      end
    end
  end

  test "an end that `Jobs` did not answer is read again, though no cue comes", c do
    quiet = fn -> Agent.update(c.world, &%{&1 | builder: nil}) end
    busy = start_supervised!({Busy, {c.jobs, quiet}})
    c = again(c, jobs: busy, again: 50)
    commit = commit(c, wait: "w")
    asked = Task.async(fn -> build(c, commit) end)
    callers(c, 1)
    go(c)
    assert {:ok, :built} = Task.await(asked, scaled(30_000))
    assert {_, _, 0} = state_of(busy)
    assert %{waits: waits, timer: nil} = state_of(c.builder)
    assert waits == %{}
  end
end
