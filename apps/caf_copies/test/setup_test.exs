defmodule CodingAgentFramework.Copies.SetupTest do
  # A copy's setup steps (F-617), each test named for the CopySetup.tla property it checks. Each
  # run syncs for real into the host folder of a stand-in ssh host, which drops ssh's own
  # arguments and runs the command here. The step is a stand-in: it appends a line to a count
  # file outside the copy and writes `installed` in its folder.
  use ExUnit.Case, async: true

  doctest CodingAgentFramework.Copies.Setup

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Copies, Host, Programs}
  alias CodingAgentFramework.Copies.Held

  @git_env [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_NOSYSTEM", "1"}]

  setup do
    dir = test_dir()
    wt = checkout(dir, "wt", %{"a.txt" => "one\n", "web/package-lock.json" => "v1\n"})
    sibling = checkout(dir, "lib_beta", %{"package-lock.json" => "b1\n"})
    ssh = Path.join(dir, "ssh")

    File.write!(ssh <> ".new", """
    #!#{program!(:bash)}
    while :; do case $1 in -o|-l) shift 2 ;; --) shift; break ;; -*) shift ;; *) break ;; esac; done
    shift
    exec #{program!(:sh)} -c "$*"
    """)

    File.chmod!(ssh <> ".new", 0o755)
    File.rename!(ssh <> ".new", ssh)
    {:ok, remote} = Programs.new(Host.ssh("box", ssh, "box", program!(:kill)), programs().paths)
    count = Path.join(dir, "count")

    setups = %{
      "p" => %{
        timeout: scaled(10_000),
        own: [%{dir: "web", argv: step(count, "own"), key: ["web/package-lock.json"]}],
        beside: %{
          "lib_beta" => [%{dir: ".", argv: step(count, "beta"), key: ["package-lock.json"]}]
        }
      },
      "q" => %{
        timeout: scaled(10_000),
        own: [%{dir: ".", argv: [program!(:sh), "-c", "echo broken; exit 7"], key: ["a.txt"]}]
      }
    }

    checkouts = %{"p" => "/src/app_alpha", "q" => "/src/app_alpha"}

    opts = [
      dir: Path.join(dir, "local"),
      programs: programs(),
      checkouts: checkouts,
      setups: setups
    ]

    copies = start_supervised!({Copies, opts})
    hosts = %{"box" => %{programs: remote, dir: Path.join(dir, "box")}}

    %{
      dir: dir,
      wt: wt,
      sibling: sibling,
      count: count,
      copies: copies,
      config: %{hosts: hosts, copies: copies}
    }
  end

  # A git checkout with `files`, each listed by git (untracked, not ignored), so each is synced.
  defp checkout(dir, name, files) do
    path = Path.join([dir, "checkouts", name])
    File.mkdir_p!(path)
    {_, 0} = System.cmd(program!(:git), ["-C", path, "init", "-q"], env: @git_env)

    for {file, text} <- files do
      File.mkdir_p!(Path.dirname(Path.join(path, file)))
      File.write!(Path.join(path, file), text)
    end

    path
  end

  # The stand-in step: one line per run in the count file, and `installed` where it runs.
  defp step(count, name),
    do: [program!(:sh), "-c", "echo #{name} >> \"$0\" && echo ok > installed", count]

  defp ready(c, project, name, beside \\ []) do
    where = %{host: "box", project: project, copy: "+copy-1", kind: "held", name: name, run: name}
    {:ok, ctx} = Held.context(c.config, where, 2_000)
    {:ok, beside} = Copies.beside(beside, ctx.copy.tree)
    test = self()
    opts = [sync_timeout: scaled(10_000), lock_wait: scaled(5_000), beside: beside]
    {ctx, Held.ready(ctx, c.wt, opts, &send(test, {:refused, &1}))}
  end

  defp runs(c) do
    case File.read(c.count) do
      {:ok, text} -> String.split(text, "\n", trim: true)
      {:error, :enoent} -> []
    end
  end

  defp group(c), do: Path.join([c.dir, "box", "copies", "p", "+copy-1"])
  defp marker(c, tree), do: Path.join([group(c), ".caf-setup", tree, "0"])
  defp turn(c), do: Enum.find(Copies.turns(c.copies), &(&1.name == "+copy-1"))

  test "StartsSetUp: each step runs once in its tree, then is skipped while its key is unchanged",
       c do
    {ctx, answer} = ready(c, "p", "r1", [c.sibling])
    assert {:ok, %{files: 2}} = answer
    assert runs(c) == ["beta", "own"]
    assert File.read!(Path.join([ctx.path, "web", "installed"])) == "ok\n"
    assert File.read!(Path.join([ctx.path, "..", "lib_beta", "installed"])) == "ok\n"
    assert File.exists?(marker(c, "app_alpha")) and File.exists?(marker(c, "lib_beta"))
    assert %{state: "synced", holder: "r1"} = turn(c)
    assert {:ok, :given} = Copies.give_back(c.copies, ctx.copy, "r1")

    # An edit that is not a key file syncs, and no step runs again.
    File.write!(Path.join(c.wt, "a.txt"), "two\n")
    {ctx, answer} = ready(c, "p", "r2", [c.sibling])
    assert {:ok, _} = answer
    assert runs(c) == ["beta", "own"]
    assert File.read!(Path.join(ctx.path, "a.txt")) == "two\n"
    assert {:ok, :given} = Copies.give_back(c.copies, ctx.copy, "r2")

    # A run that does not name the sibling runs only the own tree's step: skipped here.
    assert {_ctx, {:ok, _}} = ready(c, "p", "r3")
    assert runs(c) == ["beta", "own"]
    refute_received {:refused, _}
  end

  test "MarkerTrue: a step runs again once its key file changes, and only that step", c do
    {ctx, {:ok, _}} = ready(c, "p", "r1", [c.sibling])
    assert {:ok, :given} = Copies.give_back(c.copies, ctx.copy, "r1")
    before = File.read!(marker(c, "app_alpha"))

    File.write!(Path.join([c.wt, "web", "package-lock.json"]), "v2\n")
    {ctx, answer} = ready(c, "p", "r2", [c.sibling])
    assert {:ok, _} = answer
    assert runs(c) == ["beta", "own", "own"]
    assert File.read!(Path.join([ctx.path, "web", "package-lock.json"])) == "v2\n"
    refute File.read!(marker(c, "app_alpha")) == before
    assert {:ok, :given} = Copies.give_back(c.copies, ctx.copy, "r2")

    # Back to the first content: its digest is no longer the marker's, so the step runs again.
    File.write!(Path.join([c.wt, "web", "package-lock.json"]), "v1\n")
    assert {_ctx, {:ok, _}} = ready(c, "p", "r3", [c.sibling])
    assert runs(c) == ["beta", "own", "own", "own"]
    assert File.read!(marker(c, "app_alpha")) == before
  end

  test "MarkerTrue: a step runs again once a link removed its output (F-923)", c do
    link = Path.join(c.wt, "link")
    File.ln_s!("a.txt", link)
    {ctx, {:ok, _}} = ready(c, "p", "r1", [c.sibling])
    assert {:ok, :given} = Copies.give_back(c.copies, ctx.copy, "r1")
    assert runs(c) == ["beta", "own"]

    # Only the tree with the link builds from nothing: the sibling keeps its output.
    File.rm!(link)
    File.ln_s!("web/package-lock.json", link)
    assert {:ok, :taken} = Copies.take(c.copies, ctx.copy, "s")
    opts = [timeout: scaled(10_000), lock_wait: scaled(5_000), clean_on_link: true]
    assert {:ok, _} = Copies.sync(c.copies, ctx.copy, "s", c.wt, opts)
    assert {:ok, :given} = Copies.give_back(c.copies, ctx.copy, "s")
    assert {ctx, {:ok, _}} = ready(c, "p", "r2", [c.sibling])
    assert runs(c) == ["beta", "own", "own"]
    assert File.read!(Path.join([ctx.path, "web", "installed"])) == "ok\n"
  end

  test "MarkerTrue: a failing step refuses the run, leaves no marker, and runs again next time",
       c do
    {_ctx, answer} = ready(c, "q", "f1")
    assert {:refused, {:setup, "app_alpha", {:exit, 7, out}}} = answer
    assert out =~ "broken"
    assert_received {:refused, ^answer}
    q = Path.join([c.dir, "box", "copies", "q", "+copy-1"])
    refute File.exists?(Path.join([q, ".caf-setup", "app_alpha", "0"]))
    # The step's side has exited, so the group's turn went back at once.
    assert %{state: "free", holder: nil} = Enum.find(Copies.turns(c.copies), &(&1.project == "q"))

    assert {_ctx, {:refused, {:setup, "app_alpha", {:exit, 7, _}}}} = ready(c, "q", "f2")
  end

  test "a missing key file refuses the run by its path, and the group's turn goes back", c do
    File.rm!(Path.join([c.sibling, "package-lock.json"]))
    File.write!(Path.join(c.sibling, "other.txt"), "x\n")
    {_ctx, answer} = ready(c, "p", "k1", [c.sibling])
    assert {:refused, {:setup, "lib_beta", {:no_key, "package-lock.json"}}} = answer
    assert runs(c) == []
    assert %{state: "free", holder: nil} = turn(c)
  end
end
