defmodule CodingAgentFramework.Jobs.GitConfigTest do
  # F-358: a job on another host reads this machine's git config, never the host user's own.
  # The other host is a test sshd of this test's own (TestSshd), whose user's config is the
  # test's: the host entry's `HOME` holds a `.gitconfig` of `diff.external` and `user.name`.
  # This machine's config is the test's file too, handed to `Copies` as `:git_config`. Host
  # `caf` is the same sshd reached as `caf` (F-380): its ssh is a wrapper that logs in as this
  # user, as the pool host module's user would be, and its own config is `HOME`'s. Host `box` is
  # reached as `box` through the same kind of wrapper, so it is never taken as `caf` even when
  # this VM's own user is `caf`, as on a pool host (F-730).
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Copies, Host, Jobs, Programs, TestSshd}

  setup do
    dir = test_dir()
    on_exit(fn -> end_recorded(dir) end)
    wt = Path.join(dir, "wt")
    env = [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_NOSYSTEM", "1"}]
    File.mkdir_p!(wt)
    {_, 0} = System.cmd(program!(:git), ["-C", wt, "init", "-q"], env: env)
    File.write!(Path.join(wt, "a.txt"), "one\n")

    # The host user's own config, which no job there may read.
    host_home = Path.join(dir, "host-home")
    File.mkdir_p!(host_home)

    File.write!(Path.join(host_home, ".gitconfig"), """
    [diff]
    \texternal = false-tool
    [user]
    \tname = host-user
    """)

    # This machine's config: an include, a credential helper, a path under its home, and
    # signing with a key under its home.
    work_home = Path.join(dir, "work-home")
    File.write!(Path.join(dir, "inc.gitconfig"), "[alias]\n\tst = status\n")

    File.write!(Path.join(dir, "work.gitconfig"), """
    [user]
    \tname = work-user
    \temail = work@example.invalid
    \tsigningKey = #{work_home}/signing_key
    [gpg]
    \tformat = ssh
    [commit]
    \tgpgsign = true
    [include]
    \tpath = #{dir}/inc.gitconfig
    [credential]
    \thelper = store
    [core]
    \texcludesFile = #{work_home}/ignore
    \tpager = less
    """)

    sshd = TestSshd.start(Path.join(dir, "sshd"))
    {:ok, remote} = Programs.new(as_user(sshd.host, dir, "box"), programs().paths)
    {:ok, caf} = Programs.new(as_user(sshd.host, dir, "caf"), programs().paths)

    copies =
      start_supervised!(
        {Copies,
         dir: Path.join(dir, "copies"),
         programs: programs(),
         git_config: Path.join(dir, "work.gitconfig"),
         homes: [work_home],
         checkouts: %{"p" => "/src/app_alpha"}}
      )

    hosts = %{
      "box" => %{programs: remote, dir: Path.join(dir, "box"), env: [{"HOME", host_home}]},
      "caf" => %{programs: caf, dir: Path.join(dir, "caf"), env: [{"HOME", host_home}]},
      "test" => %{programs: programs(), dir: Path.join(dir, "ws"), env: [{"HOME", host_home}]}
    }

    opts = [
      dir: Path.join(dir, "jobs"),
      copies: copies,
      hosts: hosts,
      on_late_end: fn _ -> :ok end
    ]

    %{dir: dir, wt: wt, work_home: work_home, jobs: start_supervised!({Jobs, opts})}
  end

  # The sshd's host reached as `name`, through an ssh that logs in as this VM's user instead.
  defp as_user(%Host{reach: {:ssh, ssh, destination}} = host, dir, name) do
    [user, at] = String.split(destination, "@")
    wrapper = Path.join(dir, name <> "-ssh")

    File.write!(wrapper, """
    #!#{program!(:bash)}
    # `#{name}@host`, and rsync's `-l #{name}`, log in as this user.
    words=()
    for w in "$@"; do
      case $w in #{name}) words+=("#{user}") ;; #{name}@*) words+=("#{user}@${w#*@}") ;; *) words+=("$w") ;; esac
    done
    exec #{ssh} "${words[@]}"
    """)

    File.chmod!(wrapper, 0o755)
    %{host | reach: {:ssh, wrapper, name <> "@" <> at}}
  end

  # The job asks git for each key, and says which file `user.name` came from and what
  # `GIT_CONFIG_GLOBAL` it was given.
  defp run(c, id, host) do
    git = program!(:git)

    script = """
    #{git} config user.name
    #{git} config alias.st
    #{git} config diff.external; echo "external: $?"
    #{git} config --show-origin user.name
    echo "global: ${GIT_CONFIG_GLOBAL-unset}"
    """

    run(c, id, host, script)
  end

  defp run(c, id, host, script) do
    where = %{host: host, project: "p", name: "w"}
    Jobs.run(c.jobs, id, where, c.wt, [program!(:sh), "-c", script], timeout: scaled(30_000))
  end

  test "a job on a host reached as caf reads caf's own config, and none is copied there (F-380)",
       c do
    assert {:ok, %{exit: 0, log: log}} = run(c, "c1", "caf")
    host_file = Path.join(c.dir, "host-home/.gitconfig")

    assert String.split(log, "\n", trim: true) == [
             "host-user",
             "false-tool",
             "external: 0",
             "file:#{host_file}\thost-user",
             "global: unset"
           ]

    refute File.exists?(Path.join([c.dir, "caf", "git", "config"]))
  end

  test "a job on another host reads this machine's config, flattened, and not the host's", c do
    file = Path.join([c.dir, "box", "git", "config"])
    assert {:ok, %{exit: 0, log: log}} = run(c, "g1", "box")

    assert String.split(log, "\n", trim: true) == [
             "work-user",
             "status",
             "external: 1",
             "file:#{file}\twork-user",
             "global: #{file}"
           ]
  end

  # This machine signs every commit with a key under its home, which the host cannot have: the
  # copied file turns signing off, so a test's commit in a repository of its own succeeds.
  test "a job's commit in a fresh repository on another host succeeds with signing off", c do
    git = program!(:git)
    fresh = Path.join(c.dir, "fresh")

    script = """
    #{git} init -q "#{fresh}" &&
    #{git} -C "#{fresh}" commit -q --allow-empty -m first; echo "commit: $?"
    #{git} -C "#{fresh}" config commit.gpgsign
    #{git} -C "#{fresh}" log -1 --format=%an
    """

    assert {:ok, %{exit: 0, log: log}} = run(c, "g4", "box", script)
    assert String.split(log, "\n", trim: true) == ["commit: 0", "false", "work-user"]
  end

  test "a credential helper and a path under this machine's home are not copied", c do
    assert {:ok, %{exit: 0}} = run(c, "g2", "box")
    text = File.read!(Path.join([c.dir, "box", "git", "config"]))

    assert text =~ ~s(pager = "less")
    assert text =~ ~s(st = "status")
    refute text =~ "credential"
    refute text =~ "store"
    refute text =~ c.work_home
    refute text =~ "include"
  end

  test "a job on this machine is unchanged: no file is written and its own HOME's config applies",
       c do
    assert {:ok, %{exit: 0, log: log}} = run(c, "g3", "test")
    [name | _] = String.split(log, "\n", trim: true)

    assert name == "host-user"
    assert log =~ "global: unset"
    refute File.exists?(Path.join([c.dir, "ws", "git"]))
  end
end
