defmodule CodingAgentFramework.Copies.EvictTest do
  # Each test is named for the Evict.tla property it checks (F-667). No remote machine: the ssh
  # host's ssh is a stand-in that drops ssh's own arguments and runs the command here, or, for
  # a command naming the text in `cut-at`, exits 255 as a dropped link does.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Copies, Host, Programs}
  alias CodingAgentFramework.Copies.Held

  setup do
    dir = test_dir()
    on_exit(fn -> end_recorded(dir) end)
    wt = Path.join(dir, "wt")
    env = [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_NOSYSTEM", "1"}]
    git = fn args -> {_, 0} = System.cmd(program!(:git), ["-C", wt | args], env: env) end
    File.mkdir_p!(wt)
    git.(["init", "-q"])
    File.write!(Path.join(wt, "a.txt"), "one\n")
    git.(["add", "."])
    git.(["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "first"])

    ssh = Path.join(dir, "ssh")

    File.write!(ssh <> ".new", """
    #!#{program!(:bash)}
    while :; do case $1 in -o|-l) shift 2 ;; --) shift; break ;; -*) shift ;; *) break ;; esac; done
    shift
    if [ -e "#{dir}/cut-at" ]; then
      case "$*" in *"$(#{program!(:cat)} "#{dir}/cut-at")"*) exit 255 ;; esac
    fi
    exec #{program!(:sh)} -c "$*"
    """)

    File.chmod!(ssh <> ".new", 0o755)
    File.rename!(ssh <> ".new", ssh)
    remote = remote(ssh, %{})
    in_use = Path.join(dir, "in-use")
    File.write!(in_use, "")

    # The jobs and services that run in a copy, as the surface reads them from their tables.
    read_in_use = fn "box" ->
      {:ok, for(l <- File.read!(in_use) |> String.split("\n", trim: true), do: split(l))}
    end

    opts = [checkouts: %{"p" => "/src/p"}, numbers: %{"p" => 2}, in_use: read_in_use]

    copies =
      start_supervised!({Copies, [dir: Path.join(dir, "local"), programs: programs()] ++ opts})

    %{dir: dir, wt: wt, ssh: ssh, remote: remote, copies: copies, in_use: in_use}
  end

  defp remote(ssh, overrides) do
    paths = Map.merge(programs().paths, overrides)
    {:ok, remote} = Programs.new(Host.ssh("box", ssh, "box", program!(:kill)), paths)
    remote
  end

  defp split(line), do: line |> String.split("/", parts: 2) |> List.to_tuple()

  defp copy(c, project, name, programs \\ nil) do
    programs = programs || c.remote

    %{
      programs: programs,
      dir: Path.join(c.dir, "box"),
      project: project,
      name: name,
      tree: project
    }
  end

  defp sync(c, copy, run, opts \\ []),
    do:
      Copies.sync(
        c.copies,
        copy,
        run,
        c.wt,
        Keyword.merge([timeout: scaled(10_000), lock_wait: scaled(5_000)], opts)
      )

  # A copy synced once and given back: its last use is now.
  defp made(c, project, name) do
    copy = copy(c, project, name)
    {:ok, :taken} = Copies.take(c.copies, copy, "made")
    {:ok, _} = sync(c, copy, "made")
    {:ok, :given} = Copies.give_back(c.copies, copy, "made")
    copy
  end

  # A new copy's run: it holds its copy's turn, and evicts before its sync.
  defp evict(c, copy, limits) do
    {:ok, :taken} = Copies.take(c.copies, copy, "run-" <> copy.name)
    Copies.evict(c.copies, copy, limits, timeout: scaled(10_000))
  end

  defp on_host?(copy) do
    {:ok, {path, _lock}} = Copies.place(copy)
    File.exists?(path)
  end

  # A file that stays at each sync of the same worktree, as a build does.
  defp built(copy) do
    {:ok, {path, _lock}} = Copies.tree(copy)
    Path.join(path, "built")
  end

  defp row(c, copy),
    do: Enum.find(Copies.turns(c.copies), &(&1.project == copy.project and &1.name == copy.name))

  # A stand-in that holds the copy's lock on its host, as the host side of a sync would.
  defp hold_lock(c, copy) do
    {:ok, {_path, lock}} = Copies.place(copy)
    holder = Path.join(c.dir, "holder-" <> copy.name)
    File.mkdir_p!(holder)
    script = ~s(echo held > "$0"; ) <> echo_tail!(holder)
    args = [lock, program!(:sh), "-c", script, Path.join(holder, "held")]

    Task.start(fn ->
      CodingAgentFramework.Shell.run(host(), program!(:flock), args, timeout: scaled(30_000))
    end)

    {:ok, _} = read_when(Path.join(holder, "held"), "held")
    holder
  end

  test "last use: a sync that completes and a start each record it; a used copy evicts nothing",
       c do
    a = made(c, "p", "a")
    used = row(c, a).used
    assert is_integer(used)
    {:ok, :taken} = Copies.take(c.copies, a, "r1")
    assert row(c, a).used == used
    {:ok, _} = sync(c, a, "r1")
    :ok = Copies.starting(c.copies, a, "r1")
    assert row(c, a).used >= used
    {:ok, :given} = Copies.give_back(c.copies, a, "r1")
    {:ok, :taken} = Copies.take(c.copies, a, "r2")

    assert {:ok, :not_new} =
             Copies.evict(c.copies, a, %{max: 1, floor: 0}, timeout: scaled(10_000))
  end

  test "by count: the oldest copy goes, until the host keeps no more than its max", c do
    [a, b, d] = for name <- ~w(a b d), do: made(c, "p", name)

    assert {:ok, %{evicted: [{"p", "a"}], kept: [], count: 3, stop: :within} = st} =
             evict(c, copy(c, "p", "n"), %{max: 3, floor: 0})

    assert st.free == {:unknown, {:no_program, :df}}
    refute on_host?(a)
    assert on_host?(b) and on_host?(d)
    refute File.exists?(Path.join(c.dir, "box/copies/p/a.lock"))
    assert Path.wildcard(Path.join(c.dir, "box/copies/p/.gone-*"), match_dot: true) == []
    assert row(c, a) == nil
  end

  test "by floor: copies go, oldest first, until df reads the floor free", c do
    # df reads 10 000 KiB less 1000 for each copy of p on the host.
    df = Path.join(c.dir, "df")

    File.write!(df, """
    #!#{program!(:sh)}
    n=0; for d in "#{c.dir}/box/copies/p"/*/; do [ -d "$d" ] && n=$((n + 1)); done
    echo "Filesystem 1024-blocks Used Available Capacity Mounted on"
    echo "stub 100000 0 $((10000 - n * 1000)) 50% /"
    """)

    File.chmod!(df, 0o755)
    for name <- ~w(a b d), do: made(c, "p", name)
    n = copy(c, "p", "n", remote(c.ssh, %{df: df}))

    assert {:ok, %{evicted: [{"p", "a"}], free: 8_192_000, count: 3, stop: :within}} =
             evict(c, n, %{max: 100, floor: 8_000 * 1024})
  end

  test "kept: a copy whose turn is held, whose lock is held, or that a job runs in", c do
    r = made(c, "r", "a")
    b = made(c, "q", "b")
    d = made(c, "q", "c")
    e = made(c, "p", "e")
    {:ok, :taken} = Copies.take(c.copies, r, "r9")
    hold_lock(c, b)
    File.write!(c.in_use, "q/c\n")

    assert {:ok, %{evicted: [{"p", "e"}], kept: kept, count: 4, stop: :none_left}} =
             evict(c, copy(c, "p", "n"), %{max: 1, floor: 0})

    assert [
             %{project: "r", name: "a", why: {:turn_held, "r9", _}},
             %{project: "q", name: "b", why: :locked},
             %{project: "q", name: "c", why: :in_use}
           ] = kept

    assert on_host?(r) and on_host?(b) and on_host?(d)
    refute on_host?(e)
    assert %{state: "free"} = row(c, b)
    assert %{state: "free"} = row(c, d)
  end

  test "EvictGuard: no copy of a project goes while a run holds one of its copies", c do
    a = made(c, "p", "a")
    b = made(c, "p", "b")
    {:ok, :taken} = Copies.take(c.copies, a, "r9")

    assert {:ok, %{evicted: [], kept: kept, stop: :none_left}} =
             evict(c, copy(c, "q", "n"), %{max: 1, floor: 0})

    assert [%{name: "a", why: {:turn_held, "r9", _}}, %{name: "b", why: {:project_busy, "a"}}] =
             kept

    assert on_host?(a) and on_host?(b)
  end

  test "a removal waits for a sync under way: the copy is kept, and the sync completes", c do
    a = made(c, "p", "a")
    holder = hold_lock(c, a)

    sync =
      Task.async(fn ->
        {Copies.take(c.copies, a, "r1"), sync(c, a, "r1", lock_wait: scaled(20_000))}
      end)

    {:ok, _} =
      await(fn -> if row(c, a).state == "syncing", do: {:ok, :syncing}, else: :not_yet end)

    assert {:ok, %{evicted: [], kept: [%{name: "a", why: {:turn_held, "r1", _}}]}} =
             evict(c, copy(c, "q", "n"), %{max: 1, floor: 0})

    end_recorded(holder)
    assert {{:ok, :taken}, {:ok, _}} = Task.await(sync, scaled(30_000))
    assert on_host?(a)
  end

  test "a refused removal leaves a killed job's mark, so the next sync builds from nothing", c do
    a = made(c, "p", "+copy-1")
    {:ok, {path, _lock}} = Copies.tree(a)
    File.mkdir_p!(Path.join(path, "_build"))
    File.write!(Path.join(path, "_build/half"), "x")
    assert {:ok, :marked} = Copies.mark_cut(c.copies, a)
    holder = hold_lock(c, a)

    assert {:ok, %{evicted: [], kept: [%{name: "+copy-1", why: :locked}]}} =
             evict(c, copy(c, "q", "n"), %{max: 1, floor: 0})

    assert {:ok, [%{name: "+copy-1", free: true, worktree: nil}]} =
             Copies.numbered(c.copies, "box", "p")

    end_recorded(holder)
    assert {:ok, :taken} = Copies.take(c.copies, a, "next")
    assert {:ok, _} = sync(c, a, "next")
    refute File.exists?(Path.join(path, "_build/half"))
  end

  test "fresh removes the copy used last, or the named one, and its number builds from nothing",
       c do
    one = made(c, "p", "+copy-1")
    two = made(c, "p", "+copy-2")
    made(c, "p", "caf.node")
    made(c, "q", "+copy-3")
    for copy <- [one, two], do: File.write!(built(copy), "x")

    assert {:ok, "+copy-2"} = Copies.fresh(c.copies, %{two | name: nil}, timeout: scaled(10_000))
    refute on_host?(two)
    assert File.exists?(built(one))
    made(c, "p", "+copy-2")
    refute File.exists?(built(two))

    assert {:ok, "+copy-1"} = Copies.fresh(c.copies, one, timeout: scaled(10_000))
    refute on_host?(one)
    assert {:refused, :no_copy} = Copies.fresh(c.copies, one, timeout: scaled(10_000))

    assert {:refused, :no_copy} =
             Copies.fresh(c.copies, copy(c, "r", nil), timeout: scaled(10_000))

    node = copy(c, "p", "caf.node")
    fresh = Copies.fresh(c.copies, node, timeout: scaled(10_000))
    assert fresh == {:refused, {:not_numbered, "caf.node"}}
    assert on_host?(node)
  end

  test "fresh is refused by name while something may run in the copy, and changes nothing", c do
    a = made(c, "p", "+copy-1")
    File.write!(built(a), "x")
    fresh = fn -> Copies.fresh(c.copies, a, timeout: scaled(10_000)) end

    File.write!(c.in_use, "p/+copy-1\n")
    assert fresh.() == {:refused, :in_use}
    File.write!(c.in_use, "")

    {:ok, :taken} = Copies.take(c.copies, a, "r9")
    assert {:refused, {:turn_held, "r9", _}} = fresh.()
    {:ok, :given} = Copies.give_back(c.copies, a, "r9")

    holder = hold_lock(c, a)
    assert fresh.() == {:refused, :locked}
    end_recorded(holder)
    assert File.exists?(built(a))
    assert %{state: "free"} = row(c, a)
  end

  test "TakeGuard: while a removal runs, no copy of its project is taken; once it ends, one is",
       c do
    a = made(c, "p", "a")
    b = made(c, "p", "b")
    go = Path.join(c.dir, "mv-go")
    {_, 0} = System.cmd(program!(:mkfifo), [go])
    File.mkdir_p!(Path.join(c.dir, "pids"))
    mv = Path.join(c.dir, "mv")

    # The removal's rename announces itself, then waits for the test's word.
    File.write!(mv, """
    #!#{program!(:bash)}
    : 2>/dev/null > "#{c.dir}/pids/$$" || exit 0
    echo started > "#{c.dir}/mv-started"
    IFS= read -r -t #{stand_in_idle()} l < "#{go}"
    exec #{program!(:mv)} "$@"
    """)

    File.chmod!(mv, 0o755)
    n = copy(c, "q", "n", remote(c.ssh, %{mv: mv}))
    eviction = Task.async(fn -> evict(c, n, %{max: 2, floor: 0}) end)
    {:ok, _} = read_when(Path.join(c.dir, "mv-started"), "started")

    assert {:refused, {:turn_held, "copies:remove", until}} = Copies.take(c.copies, b, "r2")
    assert is_integer(until)
    assert {:refused, {:turn_held, "copies:remove", _}} = Copies.take(c.copies, a, "r2")

    File.write!(go, "go\n")
    assert {:ok, %{evicted: [{"p", "a"}], stop: :within}} = Task.await(eviction, scaled(30_000))
    refute on_host?(a)
    assert {:ok, :taken} = Copies.take(c.copies, b, "r2")
  end

  test "a removal cut by a drop keeps its turn: the run's own project waits until it lapses",
       c do
    a = made(c, "p", "a")
    b = made(c, "p", "b")
    File.write!(Path.join(c.dir, "cut-at"), "/.gone-a-")

    assert {:refused, {:turn_held, "copies:remove", until}} =
             evict(c, copy(c, "p", "n"), %{max: 1, floor: 0})

    assert %{state: "cut", holder: "copies:remove", until: ^until} = row(c, a)
    assert {:refused, {:turn_held, "copies:remove", ^until}} = Copies.take(c.copies, b, "r2")
    assert on_host?(a)
  end

  # F-923: "p" declares two copies, "q" none. A copy of a deploy build has a name, as "caf.node".
  test "a copy above its project's number goes first, then the oldest last use, named or not",
       c do
    old = made(c, "p", "+copy-1")
    build = made(c, "p", "caf.node")
    other = made(c, "q", "+copy-9")
    extra = made(c, "p", "+copy-3")
    new = copy(c, "p", "+copy-2")

    assert {:ok, %{evicted: gone, stop: :within}} = evict(c, new, %{max: 2, floor: 0})
    assert gone == [{"p", "+copy-3"}, {"p", "+copy-1"}, {"p", "caf.node"}]
    assert Enum.map([old, build, other, extra], &on_host?/1) == [false, false, true, false]
  end

  test "Held.ready: a new copy's run evicts before its sync, and answers what it evicted", c do
    made(c, "p", "a")
    made(c, "p", "b")
    on = %{programs: c.remote, dir: Path.join(c.dir, "box"), copies: %{max: 2, floor: 0}}
    config = %{hosts: %{"box" => on}, copies: c.copies}
    where = %{host: "box", project: "p", copy: "n", kind: "held", name: "n", run: "run:n"}
    {:ok, ctx} = Held.context(config, where, 2_000)
    test = self()
    opts = [sync_timeout: scaled(10_000), lock_wait: scaled(5_000)]

    assert {:ok, %{evict: %{evicted: [{"p", "a"}], stop: :within}}} =
             Held.ready(ctx, c.wt, opts, &send(test, {:refused, &1}))

    {:ok, :given} = Copies.give_back(c.copies, ctx.copy, "run:n")

    # The copy now has a last use: its next run evicts nothing.
    {:ok, ctx} = Held.context(config, %{where | run: "run:n2"}, 2_000)
    assert {:ok, %{evict: :not_new}} = Held.ready(ctx, c.wt, opts, &send(test, {:refused, &1}))
  end
end
