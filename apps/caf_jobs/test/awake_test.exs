defmodule CodingAgentFramework.Jobs.AwakeTest do
  # F-663: on a host that is `awake`, the job's held run and each host side of its copy's sync,
  # setup and fetch run beside caffeinate, which waits on that process's pid; on any other host
  # nothing calls it. The hosts are a stand-in ssh that drops ssh's own arguments and runs the
  # command here. caffeinate is a stand-in too: it writes `<its pid> <its arguments>` to a log,
  # then waits while the pid it was given lives, and writes `end <pid>` once that pid is gone,
  # as caffeinate releases its assertion then. Both hosts' programs name it, so a host that is
  # not `awake` shows that it is never called, not only that it is missing.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Copies, Host, Jobs, Programs}

  @git_env [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_NOSYSTEM", "1"}]

  setup do
    dir = test_dir()
    on_exit(fn -> end_recorded(dir) end)
    wt = Path.join(dir, "wt")
    File.mkdir_p!(wt)
    File.write!(Path.join(wt, "a.txt"), "one\n")
    git = fn args -> {_, 0} = System.cmd(program!(:git), ["-C", wt | args], env: @git_env) end
    git.(["init", "-q"])
    git.(["add", "a.txt"])
    git.(["-c", "user.name=t", "-c", "user.email=t@example.invalid", "commit", "-q", "-m", "one"])

    ssh = Path.join(dir, "ssh")

    File.write!(ssh, """
    #!#{program!(:bash)}
    while :; do case $1 in -o|-l) shift 2 ;; --) shift; break ;; -*) shift ;; *) break ;; esac; done
    shift
    exec #{program!(:sh)} -c "$*"
    """)

    File.chmod!(ssh, 0o755)
    log = Path.join(dir, "caffeinate.log")
    caffeinate = Path.join(dir, "caffeinate")

    # A wait bounded by the stand-in's idle time, so none outlives its test for long.
    File.write!(caffeinate, """
    #!#{program!(:sh)}
    echo "$$ $*" >> "#{log}"
    p=
    while [ $# -gt 0 ]; do case $1 in -w) p=$2; shift 2 ;; *) shift ;; esac; done
    [ -n "$p" ] || exit 64
    n=0
    while #{program!(:kill)} -0 "$p" 2>/dev/null && [ $n -lt #{stand_in_idle() * 20} ]; do
      #{program!(:sleep)} 0.05; n=$((n + 1))
    done
    echo "end $p" >> "#{log}"
    """)

    File.chmod!(caffeinate, 0o755)
    paths = Map.put(programs().paths, :caffeinate, caffeinate)
    host = Host.ssh("mac", ssh, "mac", program!(:kill))
    {:ok, awake} = Programs.new(%{host | awake: true}, paths)
    {:ok, plain} = Programs.new(%{host | name: "box"}, paths)

    setups = %{
      "p" => %{timeout: scaled(10_000), own: [%{dir: ".", argv: step(), key: ["a.txt"]}]}
    }

    copies =
      start_supervised!(
        {Copies,
         dir: Path.join(dir, "copies"),
         programs: programs(),
         checkouts: %{"p" => "/src/app_alpha"},
         setups: setups}
      )

    hosts = %{
      "mac" => %{programs: awake, dir: Path.join(dir, "mac")},
      "box" => %{programs: plain, dir: Path.join(dir, "box")}
    }

    opts = [
      dir: Path.join(dir, "jobs"),
      copies: copies,
      hosts: hosts,
      on_late_end: fn _ -> :ok end
    ]

    %{dir: dir, wt: wt, log: log, jobs: start_supervised!({Jobs, opts})}
  end

  # The setup step: it marks the copy, so the test sees it ran.
  defp step, do: [program!(:sh), "-c", "echo ok > installed"]

  # The job's command runs in a subshell of the job's wrapper, so its parent is the held
  # process. It waits for caffeinate's line naming that pid, at most `tries` reads 0.05 s apart,
  # says whether that caffeinate lives while it runs, then exits 3.
  defp run(c, id, host, tries) do
    script = """
    w=$PPID c= n=0
    while [ -z "$c" ] && [ $n -lt #{tries} ]; do
      while read -r p i s f q; do [ "$f $q" = "-w $w" ] && c=$p; done 2>/dev/null < "#{c.log}"
      [ -n "$c" ] || #{program!(:sleep)} 0.05; n=$((n + 1))
    done
    if [ -n "$c" ] && #{program!(:kill)} -0 "$c"; then echo "awake $w $c"; else echo "asleep $w"; fi
    exit 3
    """

    where = %{host: host, project: "p", name: "w"}

    Jobs.run(c.jobs, id, where, c.wt, [program!(:sh), "-c", script],
      timeout: scaled(30_000),
      fetch: ["a.txt"]
    )
  end

  defp lines(c) do
    case File.read(c.log) do
      {:ok, text} -> String.split(text, "\n", trim: true)
      {:error, :enoent} -> []
    end
  end

  test "an awake host's job and each host side of its sync, setup and fetch run beside caffeinate",
       c do
    assert {:ok, %{exit: 3, log: log}} = run(c, "a1", "mac", 100)

    # The job's held process ran beside a caffeinate that lived while the job ran.
    assert ["awake", held, keeper] = log |> String.trim() |> String.split(" ")
    assert "#{keeper} -i -s -w #{held}" in lines(c)

    assert File.read!(Path.join([c.dir, "mac", "copies", "p", "w", "app_alpha", "installed"])) ==
             "ok\n"

    # Every caffeinate was given `-i -s -w <pid>`: the push's receive-pack, the reset, the git
    # config's write, the setup step, the server of the rsync that compares and of the one that
    # sends, the sync's check, the held run and the fetch.
    started = for l <- lines(c), [_, "-i", "-s", "-w", p] <- [String.split(l, " ")], do: p
    assert length(started) == 9 and length(Enum.uniq(started)) == 9

    # Each one but the held run's ends once its pid ends; the job's end kills the held run's
    # group, caffeinate included, so nothing of it is left either.
    sides = started -- [held]

    assert {:ok, _} =
             await(fn ->
               ends = for "end " <> p <- lines(c), do: p
               if sides -- ends == [], do: {:ok, ends}, else: {:not_yet, ends}
             end)

    # A killed process reads alive until its parent reaps it, so its end is awaited.
    assert {:ok, :gone} = await(fn -> if alive?(keeper), do: :alive, else: {:ok, :gone} end)
  end

  test "a host that is not awake never calls caffeinate, and its job runs as before", c do
    assert {:ok, %{exit: 3, log: log}} = run(c, "b1", "box", 1)
    assert log =~ "asleep"
    assert lines(c) == []
  end
end
