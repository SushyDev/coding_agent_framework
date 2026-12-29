defmodule CodingAgentFramework.Copies.StepsTest do
  # F-1009: a sync that is cut at its bound names the step that ran then, and how long each step
  # before it took. No remote machine: the ssh host's ssh is a stand-in that runs the command here.
  # It and a stand-in for this machine's git hang at the step a copy or worktree is named for.
  use ExUnit.Case, async: true

  doctest CodingAgentFramework.Copies.Steps

  import CodingAgentFramework.TestHost
  import CodingAgentFramework.TestLog

  alias CodingAgentFramework.{Copies, Host, Programs}

  # Every step of a sync, in order. `begin` is a call to `Copies`, so nothing here hangs it.
  @steps ~w(config head index list begin push reset git_config clean compare send expect check
            differ)a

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
    # A name of the worktree for each step this machine's git hangs at.
    for step <- ~w(head index list expect differ), do: File.ln_s!(wt, "#{wt}-#{step}")

    hang = "exec #{program!(:sleep)} #{stand_in_idle()}"

    # Each pattern is the copy's folder, or the host's, then a text only that step's script has.
    ssh =
      script(dir, "ssh", """
      while :; do case $1 in -o|-l) shift 2 ;; --) shift; break ;; -*) shift ;; *) break ;; esac; done
      shift
      case "$*" in
        */at-push/*receive-pack*|*/at-reset/*"read-tree --empty"*) #{hang} ;;
        *config.*"/box-git_config/git"*) #{hang} ;;
        */+copy-1/*"clean -ffdxq"*|*/+copy-2/*"shift 2; r="*) #{hang} ;;
        */at-compare/*--server*|*/at-send/*0.05*|*/at-check/*caf-check:*) #{hang} ;;
        */at-differ/*caf-check:*) echo two > "#{dir}/box/copies/p/at-differ/p/a.txt" ;;
      esac
      exec #{program!(:sh)} -c "$*"
      """)

    slow_git =
      script(dir, "git", """
      case "$*" in
        *"/slow-config config --global"*) #{hang} ;;
        *"wt-head rev-parse --verify -q HEAD"*|*"wt-index write-tree"*) #{hang} ;;
        *"wt-list ls-files"*|*"wt-expect add -u"*|*"wt-differ diff-index"*) #{hang} ;;
      esac
      exec #{program!(:git)} "$@"
      """)

    {:ok, remote} = Programs.new(Host.ssh("box", ssh, "box", program!(:kill)), programs().paths)
    slow = programs(host(), %{git: slow_git})
    File.write!(Path.join(dir, "gitconfig"), "[user]\n\tname = t\n")

    [copies, slow_copies, slow_config] =
      for {id, programs} <- [{"local", programs()}, {"slow", slow}, {"slow-config", slow}] do
        opts = [dir: Path.join(dir, id), programs: programs]
        opts = if id == "slow-config", do: [git_config: "#{dir}/gitconfig"] ++ opts, else: opts
        start_supervised!({Copies, opts}, id: id)
      end

    copy = fn programs, name ->
      %{programs: programs, dir: Path.join(dir, programs.host.name)}
      |> Map.merge(%{project: "p", name: name, tree: "p"})
    end

    %{
      dir: dir,
      wt: wt,
      copies: copies,
      slow: slow_copies,
      slow_config: slow_config,
      remote: &copy.(remote, &1),
      local: &copy.(programs(), &1)
    }
  end

  defp script(dir, name, text) do
    path = Path.join(dir, name)
    File.write!(path, "#!#{program!(:bash)}\n" <> text)
    File.chmod!(path, 0o755)
    path
  end

  # The part, the copy and the worktree whose sync hangs at `step`.
  defp hung(c, step) when step in ~w(push reset compare send check)a,
    do: {c.copies, c.remote.("at-#{step}"), c.wt}

  defp hung(c, :git_config),
    do: {c.copies, %{c.remote.("w") | dir: Path.join(c.dir, "box-git_config")}, c.wt}

  defp hung(c, :clean), do: {c.copies, c.remote.("+copy-1"), c.wt}
  defp hung(c, :config), do: {c.slow_config, c.remote.("w"), c.wt}
  defp hung(c, :differ), do: {c.slow, c.remote.("at-differ"), c.wt <> "-differ"}
  defp hung(c, step), do: {c.slow, c.local.("at-#{step}"), "#{c.wt}-#{step}"}

  # A timeout is the innermost of nested pairs.
  defp timeout({:timeout, at}), do: at
  defp timeout({_kind, why}), do: timeout(why)

  # The steps wait out one bound together, each in a copy of its own.
  @tag timeout: test_timeout()
  test "a sync cut at its bound names the step, and the time of each before it", c do
    bound = scaled(5_000)

    cut = fn step ->
      {copies, copy, worktree} = hung(c, step)
      {:ok, :taken} = Copies.take(copies, copy, "r1")
      opts = [timeout: bound, lock_wait: bound, read_timeout: bound]
      {step, Copies.sync(copies, copy, "r1", worktree, opts)}
    end

    answers =
      (@steps -- [:begin])
      |> Enum.map(&Task.async(fn -> cut.(&1) end))
      |> Task.await_many(scaled(30_000))

    for {step, answer} <- answers do
      assert {:refused, why} = answer
      assert %{step: ^step, ms: ms, took: took} = timeout(why)
      before = Enum.take_while(@steps, &(&1 != step))
      # Only a numbered copy is cleaned, and here that is the one whose clean hangs.
      assert Keyword.keys(took) == before -- [:clean]
      assert ms in 1..bound
    end

    # A step on the host is the sync's own cut, in the shape its readers match.
    for step <- ~w(push reset clean compare send check)a do
      assert {:refused, {:sync, {:timeout, %{ms: ms, took: took}}}} = answers[step]
      # What it had is what the steps before it left of the bound.
      assert Enum.sum(Keyword.values(took)) + ms <= bound
    end
  end

  test "a removal of sibling trees cut at its bound names its step, and so does the log", c do
    copy = c.remote.("+copy-2")
    bound = scaled(1_000)
    opts = [timeout: scaled(20_000), lock_wait: scaled(5_000)]
    assert {:ok, :taken} = Copies.take(c.copies, copy, "r1")
    assert {:ok, _} = Copies.sync(c.copies, %{copy | tree: "q"}, "r1", c.wt, opts)
    # A removal begins on a turn just taken.
    assert {:ok, :given} = Copies.give_back(c.copies, copy, "r1")
    assert {:ok, :taken} = Copies.take(c.copies, copy, "r2")

    {answer, log} =
      with_log([level: :info], fn ->
        Copies.only_trees(c.copies, copy, "r2", ["p"], timeout: bound, lock_wait: scaled(100))
      end)

    assert {:refused, {:sync, {:timeout, %{ms: ms, step: :trees, took: []}}}} = answer
    assert ms in 1..bound
    assert log =~ ~r/turn of box\/p\/\+copy-2 kept for r2 until \S+ \(sync:timeout in trees\)/
  end

  test "the log line of a cut sync names the step and the time of each before it", c do
    copy = c.remote.("at-reset")
    assert {:ok, :taken} = Copies.take(c.copies, copy, "r1")
    opts = [timeout: scaled(3_000), lock_wait: scaled(100)]
    {_, log} = with_log([level: :info], fn -> Copies.sync(c.copies, copy, "r1", c.wt, opts) end)
    assert log =~ ~r/\(sync:timeout in reset; config \d+ ms, head \d+ ms, .*, push \d+ ms\)/
  end
end
