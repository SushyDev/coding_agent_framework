defmodule CodingAgentFramework.RepoActsTest do
  # Contract tests on a real git: a bare `origin`, the repo's checkout, and a stand-in script
  # for the app's own, all in the test's directory (F-492, `model/tla/RepoActs.tla`).
  use ExUnit.Case, async: true

  alias CodingAgentFramework.{Acts, HttpRemote, RepoActs, Shell, Store, TestHost}

  @subject_repo_wait 200

  doctest CodingAgentFramework.RepoActs.Table

  setup do
    dir = TestHost.test_dir()
    git = TestHost.program!(:git)
    sh = TestHost.program!(:sh)
    sleep = TestHost.program!(:sleep)
    mkdir = TestHost.program!(:mkdir)
    rm = TestHost.program!(:rm)

    origin = Path.join(dir, "origin.git")
    work = Path.join(dir, "work")
    kb = Path.join(dir, "kb")
    drafts = Path.join(dir, "drafts")
    File.mkdir_p!(drafts)
    run!(git, ["init", "-q", "--bare", "-b", "main", origin], dir)
    run!(git, ["clone", "-q", origin, work], dir)
    File.mkdir_p!(Path.join(work, "facts"))
    File.mkdir_p!(Path.join(work, "other"))

    for f <- ~w(facts/K-1.md facts/K-7-dark-mode.md facts/notes.md other/K-50.md),
        do: File.write!(Path.join(work, f), f)

    commit!(git, work, "first")
    run!(git, ["clone", "-q", origin, kb], dir)

    # The app's script, played: each act prints and may fail, hold the turn or land files.
    script = Path.join(dir, "kb.sh")

    File.write!(script, """
    #!#{sh}
    log=#{dir}/log
    case "$1" in
      echo) shift; for a in "$@"; do printf '%s\\n' "$a"; done ;;
      head) #{git} rev-parse HEAD ;;
      fail) echo "half done"; echo "no such record: $2" >&2; exit 3 ;;
      # Longer than any scaled timeout: the test waits for the timeout to end it, never for it.
      slow) exec #{sleep} 600 ;;
      mess) echo junk > facts/junk.md; echo changed >> facts/K-1.md; echo messed ;;
      status) if [ -z "$(#{git} status --porcelain)" ]; then echo clean; else echo dirty; fi ;;
      hold)
        #{mkdir} #{dir}/inside 2>/dev/null || echo overlap >> "$log"
        echo "in $2" >> "$log"; #{sleep} "$3"; echo "out $2" >> "$log"
        #{rm} -rf #{dir}/inside; echo "held $2" ;;
      write) printf 'draft\\n' > #{drafts}/"$2"; echo "wrote $2" ;;
      land)
        shift
        for f; do cp "$f" facts/; done
        #{git} add facts && #{git} -c user.name=t -c user.email=t@t commit -q -m land &&
          #{git} push -q origin HEAD:main && echo "landed $#" ;;
      landfail) echo "pushed nothing" >&2; exit 3 ;;
      landgo)
        shift
        for f; do cp "$f" facts/; done
        #{git} add facts && #{git} -c user.name=t -c user.email=t@t commit -q -m land &&
          #{git} push -q origin HEAD:main && : > #{dir}/pushed &&
          { #{TestHost.shell_until_file("#{dir}/go")}; } && echo "landed $#" ;;
      file)
        shift
        for f; do
          case "$f" in */*) #{mkdir} -p "facts/${f%/*}" ;; esac
          printf '%s\\n' "$f" >> "facts/$f"
        done
        echo "filed $#" ;;
      add)
        shift
        #{git} add -A -- "$@" && #{git} -c user.name=t -c user.email=t@t commit -q -m add &&
          #{git} push -q origin HEAD:main && echo "added" ;;
    esac
    """)

    File.chmod!(script, 0o755)

    acts = %{
      "echo" => %{argv: [script, "echo", {:arg, "words"}], args: %{"words" => {:list, :string}}},
      "head" => %{argv: [script, "head"], args: %{}},
      "fail" => %{argv: [script, "fail", {:arg, "key"}], args: %{"key" => :string}},
      "slow" => %{argv: [script, "slow"], args: %{}},
      "mess" => %{argv: [script, "mess"], args: %{}},
      "status" => %{argv: [script, "status"], args: %{}},
      "hold" => %{
        argv: [script, "hold", {:arg, "who"}, {:arg, "for"}],
        args: %{"who" => :string, "for" => :string}
      },
      "write" => %{argv: [script, "write", {:arg, "name"}], args: %{"name" => :string}},
      "land" => %{
        argv: [script, "land", {:arg, "files"}],
        args: %{"files" => {:list, {:path, [drafts]}}},
        lands: "facts"
      },
      # A land that fails after its check, and one that waits for the test's word once it pushed.
      "landfail" => %{
        argv: [script, "landfail", {:arg, "files"}],
        args: %{"files" => {:list, {:path, [drafts]}}},
        lands: "facts"
      },
      "landgo" => %{
        argv: [script, "landgo", {:arg, "files"}],
        args: %{"files" => {:list, {:path, [drafts]}}},
        lands: "facts"
      },
      # As an app's filing act and its land: the first writes records into the checkout, and
      # the second stages its paths, files or folders, with `git add -A` and pushes them.
      "file" => %{argv: [script, "file", {:arg, "names"}], args: %{"names" => {:list, :string}}},
      "add" => %{
        argv: [script, "add", {:arg, "paths"}],
        args: %{"paths" => {:list, {:path, [dir]}}},
        lands: "facts"
      }
    }

    repo = %{
      path: kb,
      remote_branch: "main",
      timeout: TestHost.scaled(5_000),
      wait: TestHost.scaled(30_000),
      hold: 60_000,
      projects: ["app"],
      acts: acts
    }

    {:ok, ledger} =
      Acts.start_link(db: Path.join(dir, "acts.db"), start_id: "s1", host: "h", instance: "i")

    {:ok, clock} = Agent.start_link(fn -> 1_000 end)
    reaper = start_supervised!({Shell.Reaper, programs: TestHost.programs()})

    %{
      dir: dir,
      git: git,
      work: work,
      drafts: drafts,
      repo: repo,
      ledger: ledger,
      clock: clock,
      kb: kb,
      origin: origin,
      start: fn changes -> start(dir, Map.merge(repo, changes), {ledger, reaper}, clock) end,
      start_env: fn env -> start(dir, repo, {ledger, reaper}, clock, env) end,
      start_db: fn changes, db ->
        start(dir, Map.merge(repo, changes), {ledger, reaper}, clock, nil, db)
      end
    }
  end

  # The fetch's environment is git's PATH and the test's HOME, unless a test names `env`.
  defp start(dir, repo, {ledger, reaper}, clock, env \\ nil, db \\ "repo.db") do
    env = env || %{"HOME" => dir, "PATH" => Path.dirname(TestHost.program!(:git))}

    roles = %{"op" => "operator", "d1" => "delegate", "boom" => :raise}
    projects = %{"m1" => "app", "m2" => "app", "m3" => "other", "d1" => "app"}

    start_supervised!(
      {RepoActs,
       name: "kb",
       repo: repo,
       db: Path.join(dir, db),
       acts: ledger,
       programs: TestHost.programs(),
       reaper: reaper,
       env: env,
       role: &role(roles, &1),
       project: &projects[&1],
       clock: fn -> Agent.get(clock, & &1) end},
      id: make_ref()
    )
  end

  # A caller named "boom" makes the turn's task raise, as a bug in it would.
  defp role(roles, caller) do
    case Map.get(roles, caller, "main") do
      :raise -> raise "boom"
      role -> role
    end
  end

  defp run!(git, args, cd) do
    {out, 0} = System.cmd(git, args, cd: cd, stderr_to_stdout: true)
    out
  end

  defp commit!(git, work, message) do
    run!(git, ["add", "-A"], work)
    run!(git, ["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", message], work)
    run!(git, ["push", "-q", "origin", "HEAD:main"], work)
  end

  test "an act answers its last line, from a checkout fetched just before", c do
    repos = c.start.(%{})
    File.write!(Path.join(c.work, "facts/K-2.md"), "two")
    commit!(c.git, c.work, "second")
    head = c.git |> run!(["rev-parse", "HEAD"], c.work) |> String.trim()

    assert RepoActs.run(repos, "m1", [{"head", %{}}]) == {:ok, [head]}
    assert RepoActs.run(repos, "m1", [{"echo", %{"words" => ["a", "b c"]}}]) == {:ok, ["b c"]}
  end

  test "a failed act answers its exit and the line that says why, and each act is a row", c do
    repos = c.start.(%{})

    assert RepoActs.run(repos, "m1", [{"fail", %{"key" => "K-9"}}]) ==
             {:refused, {:act_failed, 3, "no such record: K-9"}}

    assert {:ok, [row]} = Acts.rows(c.ledger, act: "repo:fail")
    assert %{actor: "m1", target: "repo:kb", status: "settled", outcome: "failed"} = row
    assert row.detail =~ "K-9"
    assert row.acted_at
  end

  test "a word that looks like shell reaches the program as it is", c do
    repos = c.start.(%{})
    word = "$(touch #{c.dir}/pwned); `id` | cat > x &"

    assert RepoActs.run(repos, "m1", [{"echo", %{"words" => [word]}}]) == {:ok, [word]}
    refute File.exists?(Path.join(c.dir, "pwned"))
  end

  test "a path out of the roots is refused before anything runs", c do
    repos = c.start.(%{})
    link = Path.join(c.drafts, "escape")
    File.ln_s!("/etc", link)

    for path <- ["/etc/passwd", Path.join(c.drafts, "../kb.sh"), Path.join(link, "passwd")] do
      assert {:refused, {:bad_arg, "files", {:outside_roots, ^path}}} =
               RepoActs.run(repos, "m1", [{"land", %{"files" => [path]}}])
    end

    assert RepoActs.run(repos, "m1", [{"land", %{"files" => ["facts/K-3.md"]}}]) ==
             {:refused, {:bad_arg, "files", {:not_absolute, "facts/K-3.md"}}}

    assert RepoActs.run(repos, "m1", [{"echo", %{"words" => ["a\0b"]}}]) ==
             {:refused, {:bad_arg, "words", :nul}}

    assert RepoActs.run(repos, "m1", [{"echo", %{"words" => ["--upload-pack=x"]}}]) ==
             {:refused, {:bad_arg, "words", :option}}

    assert RepoActs.run(repos, "m1", [{"land", %{"files" => [c.drafts]}}]) ==
             {:refused, {:bad_arg, "files", {:outside_roots, c.drafts}}}

    assert RepoActs.run(repos, "m1", [{"echo", %{}}]) == {:refused, {:missing_args, ["words"]}}
    assert RepoActs.run(repos, "m1", [{"nope", %{}}]) == {:refused, {:no_act, "nope"}}
    assert {:ok, rows} = Acts.rows(c.ledger, actor: "m1")
    assert Enum.all?(rows, &(&1.outcome == "failed" and &1.acted_at == nil))
  end

  test "an act past the repo's timeout is ended and answers unknown", c do
    repos = c.start.(%{timeout: TestHost.scaled(2_000)})

    assert RepoActs.run(repos, "m1", [{"slow", %{}}]) ==
             {:unknown, {:timeout, TestHost.scaled(2_000)}}

    assert {:ok, [%{outcome: "unknown"}]} = Acts.rows(c.ledger, act: "repo:slow")
  end

  test "acts of concurrent callers never overlap", c do
    repos = c.start.(%{})

    answers =
      for who <- ~w(a b c d) do
        Task.async(fn ->
          RepoActs.run(repos, "m1", [{"hold", %{"who" => who, "for" => "0.1"}}])
        end)
      end
      |> Task.await_many(TestHost.scaled(60_000))

    assert Enum.sort(answers) == for(w <- ~w(a b c d), do: {:ok, ["held #{w}"]})
    log = c.dir |> Path.join("log") |> File.read!() |> String.split("\n", trim: true)
    refute "overlap" in log
    assert log |> Enum.chunk_every(2) |> Enum.all?(fn ["in " <> a, "out " <> b] -> a == b end)
  end

  test "a call that waited past the repo's wait never runs", c do
    repos = c.start.(%{wait: @subject_repo_wait})

    first =
      Task.async(fn -> RepoActs.run(repos, "m1", [{"hold", %{"who" => "a", "for" => "1"}}]) end)

    inside = Path.join(c.dir, "inside")
    assert {:ok, _} = TestHost.await(fn -> if File.exists?(inside), do: {:ok, inside} end)

    assert {:refused, {:waited, _}} =
             RepoActs.run(repos, "m2", [{"hold", %{"who" => "b", "for" => "0"}}])

    assert Task.await(first, TestHost.scaled(30_000)) == {:ok, ["held a"]}
    refute File.read!(Path.join(c.dir, "log")) =~ "in b"
  end

  test "then runs a second act in the same turn after the first succeeds", c do
    repos = c.start.(%{})
    draft = Path.join(c.drafts, "K-8-title.md")
    assert RepoActs.next_number(repos, "m1", "facts", "K-") == {:ok, 8}

    assert RepoActs.run(repos, "m1", [
             {"write", %{"name" => "K-8-title.md"}},
             {"land", %{"files" => [draft]}}
           ]) == {:ok, ["wrote K-8-title.md", "landed 1"]}

    assert RepoActs.run(repos, "m1", [
             {"fail", %{"key" => "x"}},
             {"echo", %{"words" => ["never"]}}
           ]) == {:refused, {:act_failed, 3, "no such record: x"}}

    assert {:ok, []} = Acts.rows(c.ledger, act: "repo:echo")

    assert RepoActs.run(repos, "m1", [
             {"echo", %{"words" => ["first"]}},
             {"fail", %{"key" => "y"}}
           ]) == {:refused, {:then_failed, "first", {:act_failed, 3, "no such record: y"}}}
  end

  test "next numbers count the remote and the reservations, until a land or the deadline", c do
    repos = c.start.(%{})

    assert RepoActs.next_number(repos, "m1", "facts", "K-") == {:ok, 8}
    assert RepoActs.next_number(repos, "m2", "facts", "K-") == {:ok, 9}
    assert RepoActs.next_number(repos, "m2", "other", "K-") == {:ok, 51}

    # A land that names K-8 ends its reservation; the remote holds it now.
    draft = Path.join(c.drafts, "K-8-title.md")
    File.write!(draft, "eight")
    assert RepoActs.run(repos, "m1", [{"land", %{"files" => [draft]}}]) == {:ok, ["landed 1"]}
    assert RepoActs.next_number(repos, "m1", "facts", "K-") == {:ok, 10}

    # Past the hold, K-9 and K-10 end by their deadline, and numbers still only grow: K-9 never
    # landed, but its holder may land it late, so it is not handed out again.
    Agent.update(c.clock, &(&1 + 60_000))
    assert RepoActs.next_number(repos, "m2", "facts", "K-") == {:ok, 11}

    {:ok, rows} = RepoActs.reservations(repos)

    assert for(r <- rows, do: {r.folder, r.number, r.by, r.ended_by}) == [
             {"facts", 8, "m1", "land"},
             {"facts", 9, "m2", "deadline"},
             {"other", 51, "m2", "deadline"},
             {"facts", 10, "m1", "deadline"},
             {"facts", 11, "m2", nil}
           ]

    assert RepoActs.next_number(repos, "m1", "../x", "K-") == {:refused, {:bad_folder, "../x"}}
    assert RepoActs.next_number(repos, "m1", nil, "K-") == {:refused, {:bad_folder, nil}}
  end

  test "a land reads only the reservations of the folder it declares", c do
    repos = c.start.(%{})
    assert RepoActs.next_number(repos, "m1", "other", "K-") == {:ok, 51}

    draft = Path.join(c.drafts, "K-51.md")
    File.write!(draft, "fifty-one")

    assert RepoActs.run(repos, "m1", [{"land", %{"files" => [draft]}}]) ==
             {:refused, {:not_reserved, "K-51.md"}}

    {:ok, rows} = RepoActs.reservations(repos)
    assert for(r <- rows, do: {r.folder, r.number, r.ended_by}) == [{"other", 51, nil}]
  end

  test "every turn starts from the remote as fetched, whatever the last act left", c do
    repos = c.start.(%{})
    assert RepoActs.run(repos, "m1", [{"mess", %{}}]) == {:ok, ["messed"]}
    assert RepoActs.run(repos, "m1", [{"status", %{}}]) == {:ok, ["clean"]}

    # A lock left in the checkout may be a git still running: the turn is refused, and the
    # lock stays for a person to look at.
    lock = Path.join(c.repo.path, ".git/index.lock")
    File.write!(lock, "")
    assert RepoActs.run(repos, "m1", [{"status", %{}}]) == {:refused, :checkout_locked}
    assert File.exists?(lock)
  end

  @tag :capture_log
  test "a turn that crashes answers unknown, settles its row and frees the repo", c do
    repos = c.start.(%{})

    assert {:unknown, {:crash, _}} = RepoActs.next_number(repos, "boom", "facts", "K-")
    assert {:ok, [%{outcome: "unknown"}]} = Acts.rows(c.ledger, actor: "boom")
    assert RepoActs.run(repos, "m1", [{"echo", %{"words" => ["after"]}}]) == {:ok, ["after"]}
  end

  test "a call whose caller is gone when its turn comes never runs", c do
    repos = c.start.(%{})

    first =
      Task.async(fn -> RepoActs.run(repos, "m1", [{"hold", %{"who" => "a", "for" => "1"}}]) end)

    inside = Path.join(c.dir, "inside")
    assert {:ok, _} = TestHost.await(fn -> if File.exists?(inside), do: {:ok, inside} end)

    gone = spawn(fn -> RepoActs.run(repos, "m2", [{"hold", %{"who" => "b", "for" => "0"}}]) end)

    queued = fn ->
      if :queue.len(TestHost.state_of(repos).queue) == 1, do: {:ok, :queued}
    end

    assert {:ok, :queued} = TestHost.await(queued)
    Process.exit(gone, :kill)

    assert Task.await(first, TestHost.scaled(30_000)) == {:ok, ["held a"]}
    assert RepoActs.run(repos, "m1", [{"echo", %{"words" => ["next"]}}]) == {:ok, ["next"]}
    refute File.read!(Path.join(c.dir, "log")) =~ "in b"
    assert {:ok, []} = Acts.rows(c.ledger, actor: "m2")
  end

  test "the fetch reaches an http remote through the repo's env and its credential helper", c do
    File.write!(Path.join(c.work, "facts/K-3.md"), "three")
    commit!(c.git, c.work, "third")
    head = c.git |> run!(["rev-parse", "HEAD"], c.work) |> String.trim()
    env = http_remote(c, HttpRemote.credential())

    assert RepoActs.run(c.start_env.(env), "m1", [{"head", %{}}]) == {:ok, [head]}
  end

  test "an http remote with no credential refuses the fetch at once, never a prompt", c do
    # A helper that answers nothing, then an environment with no git config to name a helper.
    env = http_remote(c, "")

    for env <- [env, %{"PATH" => env["PATH"]}] do
      assert {:refused, {:git_failed, "fetch", 128, why}} =
               RepoActs.run(c.start_env.(env), "m1", [{"head", %{}}])

      assert why =~ "could not read Username for 'http://127.0.0.1:"
      assert why =~ "terminal prompts disabled"
    end
  end

  # Serves `origin` over http (`HttpRemote`) and points the repo's checkout at it. Answers the
  # environment whose credential helper prints `answer`.
  defp http_remote(c, answer) do
    server = start_supervised!(HttpRemote.child_spec(c.origin))
    url = HttpRemote.url(server)
    run!(c.git, ["-C", c.kb, "remote", "set-url", "origin", url], c.dir)
    HttpRemote.env(Path.join(c.dir, "home"), url, answer)
  end

  test "a remote branch git refuses stops the repo's start", c do
    assert {:error, {{:bad_remote_branch, "a..b"}, _}} =
             start_bare(c, %{c.repo | remote_branch: "a..b"}, TestHost.programs())
  end

  # A slow git is not a wrong name: the start answers the timeout, not `bad_remote_branch`.
  test "a branch check past the repo's timeout stops the start as unknown", c do
    announced = Path.join(c.dir, "check-started")
    git = Path.join(c.dir, "hanging-git")
    sh = TestHost.program!(:sh)
    sleep = TestHost.program!(:sleep)
    File.write!(git, "#!#{sh}\necho started > '#{announced}'\nexec #{sleep} 60\n")
    File.chmod!(git, 0o755)
    programs = TestHost.programs(TestHost.host(), %{git: git})
    timeout = TestHost.scaled(300)

    assert {:error, {{:unknown, {:timeout, ^timeout}}, _}} =
             start_bare(c, %{c.repo | timeout: timeout}, programs)

    assert File.read!(announced) == "started\n"
  end

  defp start_bare(c, repo, programs) do
    start_supervised(
      {RepoActs,
       name: "kb",
       repo: repo,
       db: Path.join(c.dir, "repo.db"),
       acts: c.ledger,
       programs: programs,
       reaper: nil}
    )
  end

  test "concurrent callers never get the same number", c do
    repos = c.start.(%{})

    numbers =
      for who <- ~w(m1 m2 m1 m2 m1 m2) do
        Task.async(fn -> RepoActs.next_number(repos, who, "facts", "K-") end)
      end
      |> Task.await_many(TestHost.scaled(60_000))

    assert Enum.sort(numbers) == for(n <- 8..13, do: {:ok, n})
  end

  test "a main reaches only its project's repos, and a delegate only when allowed", c do
    repos = c.start.(%{})
    echo = [{"echo", %{"words" => ["hi"]}}]

    assert RepoActs.run(repos, "op", echo) == {:ok, ["hi"]}
    assert RepoActs.run(repos, "m3", echo) == {:refused, {:not_allowed, "m3"}}
    assert RepoActs.run(repos, "d1", echo) == {:refused, {:not_allowed, "d1"}}
    assert RepoActs.next_number(repos, "d1", "facts", "K-") == {:refused, {:not_allowed, "d1"}}

    open = c.start.(%{delegates: true})
    assert RepoActs.run(open, "d1", echo) == {:ok, ["hi"]}
  end

  describe "a land's check of its numbers (F-600)" do
    # Writes a draft of `name` and lands it as `caller`.
    defp land(c, repos, caller, name) do
      draft = Path.join(c.drafts, name)
      File.write!(draft, "#{caller} #{name}")
      RepoActs.run(repos, caller, [{"land", %{"files" => [draft]}}])
    end

    defp at_origin(c, path),
      do: run!(c.git, ["-C", c.kb, "show", "origin/main:" <> path], c.dir)

    test "a land of a number reserved for another caller is refused, in both orders", c do
      repos = c.start.(%{})
      assert RepoActs.next_number(repos, "m1", "facts", "K-") == {:ok, 8}
      assert RepoActs.next_number(repos, "m2", "facts", "K-") == {:ok, 9}

      assert land(c, repos, "m2", "K-8-mine.md") == {:refused, {:reserved_by, "m1", "K-8"}}
      assert land(c, repos, "m1", "K-9.md") == {:refused, {:reserved_by, "m2", "K-9"}}

      # Each still lands its own, and the refused ones ran nothing.
      assert land(c, repos, "m1", "K-8-title.md") == {:ok, ["landed 1"]}
      assert land(c, repos, "m2", "K-9.md") == {:ok, ["landed 1"]}
      assert at_origin(c, "facts/K-9.md") == "m2 K-9.md"
      assert {:ok, rows} = Acts.rows(c.ledger, act: "repo:land")
      assert Enum.count(rows, &(&1.outcome == "verified")) == 2
    end

    test "a record already at origin is an edit, by anyone; a new path still needs its number",
         c do
      repos = c.start.(%{})

      for {first, second} <- [{"m1", "m2"}, {"m2", "m1"}] do
        {:ok, n} = RepoActs.next_number(repos, first, "facts", "K-")
        assert land(c, repos, first, "K-#{n}.md") == {:ok, ["landed 1"]}

        assert land(c, repos, second, "K-#{n}.md") == {:ok, ["landed 1"]}
        assert at_origin(c, "facts/K-#{n}.md") == "#{second} K-#{n}.md"

        assert land(c, repos, second, "K-#{n}-other.md") ==
                 {:refused, {:reserved_by, first, "K-#{n}"}}

        assert land(c, repos, first, "K-#{n}-more.md") == {:ok, ["landed 1"]}
      end
    end

    # F-867: the listing at origin is longer than the output the part keeps of an act, and git
    # sorts names as text, so K-1 and K-10000 come first in it.
    test "a folder whose listing is long is still read whole", c do
      long = String.duplicate("x", 70)

      for n <- 2_000..3_199,
          do: File.write!(Path.join(c.work, "facts/K-#{n}-#{long}.md"), "#{n}")

      File.write!(Path.join(c.work, "facts/K-10000.md"), "ten thousand")
      commit!(c.git, c.work, "many")
      listed = run!(c.git, ["-C", c.work, "ls-tree", "--name-only", "HEAD", "facts/"], c.dir)
      assert byte_size(listed) > 65_536

      repos = c.start.(%{})
      # An edit of a record at origin, by a caller with no number.
      assert land(c, repos, "m2", "K-1.md") == {:ok, ["landed 1"]}
      assert at_origin(c, "facts/K-1.md") == "m2 K-1.md"

      # The next number is past the highest one.
      assert RepoActs.next_number(repos, "m1", "facts", "K-") == {:ok, 10_001}

      # A number taken by hand is seen, so its holder's land does not go beside it.
      run!(c.git, ["pull", "-q", "--ff-only", "origin", "main"], c.work)
      File.write!(Path.join(c.work, "facts/K-10001-hand.md"), "by hand")
      commit!(c.git, c.work, "by hand")

      assert land(c, repos, "m1", "K-10001.md") ==
               {:refused, {:taken_at_origin, "facts/K-10001-hand.md"}}
    end

    test "a holder's first land over a record pushed by hand is refused, never replaces it", c do
      repos = c.start.(%{})

      # Case 1's order: 8 reserved, the same path pushed by hand, edited through the act by
      # another caller, and then the holder's land.
      assert RepoActs.next_number(repos, "m1", "facts", "K-") == {:ok, 8}
      File.write!(Path.join(c.work, "facts/K-8.md"), "by hand")
      commit!(c.git, c.work, "by hand")
      assert land(c, repos, "m2", "K-8.md") == {:ok, ["landed 1"]}
      {:ok, rows} = RepoActs.reservations(repos)
      assert [%{number: 8, by: "m1", ended_by: nil}] = rows

      assert land(c, repos, "m1", "K-8.md") == {:refused, {:taken_at_origin, "facts/K-8.md"}}
      assert at_origin(c, "facts/K-8.md") == "m2 K-8.md"

      # Another path of the holder's number, pushed by hand.
      assert RepoActs.next_number(repos, "m1", "facts", "K-") == {:ok, 9}
      run!(c.git, ["pull", "-q", "--ff-only", "origin", "main"], c.work)
      File.write!(Path.join(c.work, "facts/K-9-hand.md"), "by hand")
      commit!(c.git, c.work, "by hand too")

      assert land(c, repos, "m1", "K-9.md") ==
               {:refused, {:taken_at_origin, "facts/K-9-hand.md"}}
    end

    test "a new path of a number never handed out is refused", c do
      repos = c.start.(%{})

      for name <- ["K-30.md", "draft.md"],
          do: assert(land(c, repos, "m1", name) == {:refused, {:not_reserved, name}})

      # Records at origin that no one reserved are edits.
      for name <- ["K-1.md", "notes.md"],
          do: assert(land(c, repos, "m1", name) == {:ok, ["landed 1"]})

      # One unchecked path refuses the whole land.
      assert {:ok, 8} = RepoActs.next_number(repos, "m1", "facts", "K-")
      mine = Path.join(c.drafts, "K-8.md")
      File.write!(mine, "eight")

      assert RepoActs.run(repos, "m1", [
               {"land", %{"files" => [mine, Path.join(c.drafts, "K-30.md")]}}
             ]) ==
               {:refused, {:not_reserved, "K-30.md"}}
    end

    test "the holder lands its number past its deadline, and no one else does", c do
      repos = c.start.(%{})
      assert RepoActs.next_number(repos, "m1", "facts", "K-") == {:ok, 8}
      Agent.update(c.clock, &(&1 + 60_000))
      assert RepoActs.next_number(repos, "m2", "facts", "K-") == {:ok, 9}

      assert land(c, repos, "m2", "K-8.md") == {:refused, {:reserved_by, "m1", "K-8"}}
      assert land(c, repos, "m1", "K-8.md") == {:ok, ["landed 1"]}

      # The late land is the holder's land: its next one is an edit.
      File.write!(Path.join(c.drafts, "K-8.md"), "amended")

      assert RepoActs.run(repos, "m1", [{"land", %{"files" => [Path.join(c.drafts, "K-8.md")]}}]) ==
               {:ok, ["landed 1"]}
    end

    test "a folder written another way is refused, so its numbers cannot pass the check", c do
      repos = c.start.(%{})
      assert RepoActs.next_number(repos, "m1", "facts", "K-") == {:ok, 8}

      for folder <- ["facts/", "./facts", "facts//", "facts/."],
          do:
            assert(
              RepoActs.next_number(repos, "m2", folder, "K-") == {:refused, {:bad_folder, folder}}
            )

      assert RepoActs.next_number(repos, "m2", "facts", "K-") == {:ok, 9}
    end

    test "a second instance with its own table hands out the same number; origin refuses the later land",
         c do
      kb2 = Path.join(c.dir, "kb2")
      run!(c.git, ["clone", "-q", c.origin, kb2], c.dir)
      one = c.start.(%{})
      two = c.start_db.(%{path: kb2}, "repo2.db")

      assert RepoActs.next_number(one, "m1", "facts", "K-") == {:ok, 8}
      assert RepoActs.next_number(two, "m2", "facts", "K-") == {:ok, 8}

      assert land(c, two, "m2", "K-8.md") == {:ok, ["landed 1"]}
      assert land(c, one, "m1", "K-8-title.md") == {:refused, {:taken_at_origin, "facts/K-8.md"}}
    end
  end

  describe "a land pushed but not recorded (F-804)" do
    defp origin_ls(c),
      do: run!(c.git, ["-C", c.origin, "ls-tree", "-r", "--name-only", "main"], c.dir)

    test "a mark that meets a busy store refuses the land before its push", c do
      repos = c.start.(%{})
      assert RepoActs.next_number(repos, "m1", "facts", "K-") == {:ok, 8}

      {:ok, lock} = TestHost.await(fn -> Store.hold(Path.join(c.dir, "repo.db")) end)
      answer = land(c, repos, "m1", "K-8.md")
      :ok = Store.let_go(lock)

      assert answer == {:refused, :store_busy}
      refute origin_ls(c) =~ "K-8"
      assert land(c, repos, "m1", "K-8.md") == {:ok, ["landed 1"]}
    end

    # The checkout's attributes make LF of CRLF, so the blob the push makes is not the draft's
    # bytes: the mark is `git add`'s blob, which the repair finds at origin.
    test "an end that meets a busy store answers ok and names it, and the next land records it",
         c do
      File.write!(Path.join(c.work, ".gitattributes"), "*.md text eol=lf\n")
      commit!(c.git, c.work, "attributes")
      repos = c.start.(%{})
      assert RepoActs.next_number(repos, "m1", "facts", "K-") == {:ok, 8}
      draft = Path.join(c.drafts, "K-8.md")
      File.write!(draft, "one\r\ntwo\r\n")

      {answer, log} =
        CodingAgentFramework.TestLog.with_log(fn ->
          land =
            Task.async(fn -> RepoActs.run(repos, "m1", [{"landgo", %{"files" => [draft]}}]) end)

          pushed = Path.join(c.dir, "pushed")

          {:ok, _} =
            TestHost.await(fn ->
              if File.exists?(pushed), do: {:ok, pushed}, else: {:not_yet, nil}
            end)

          {:ok, lock} = TestHost.await(fn -> Store.hold(Path.join(c.dir, "repo.db")) end)
          File.write!(Path.join(c.dir, "go"), "")
          answer = Task.await(land, TestHost.scaled(30_000))
          :ok = Store.let_go(lock)
          answer
        end)

      assert answer == {:ok, ["landed 1", "unrecorded: K-8; the next land of them records it"]}
      assert log =~ "a land of K-8 was pushed, and its end not written"

      assert {:ok, [%{outcome: "verified", detail: detail}]} =
               Acts.rows(c.ledger, act: "repo:landgo")

      assert detail =~ ~s("unrecorded":["K-8"])

      pushed = String.trim(run!(c.git, ["-C", c.origin, "rev-parse", "main:facts/K-8.md"], c.dir))
      raw = String.trim(run!(c.git, ["hash-object", "--no-filters", draft], c.dir))
      assert {:ok, [%{number: 8, ended_by: nil, landing: ^pushed}]} = RepoActs.reservations(repos)
      refute raw == pushed

      # The holder's next land of its record is an edit, and ends the row by its land.
      assert land(c, repos, "m1", "K-8.md") == {:ok, ["landed 1"]}
      assert {:ok, [%{ended_by: "land"}]} = RepoActs.reservations(repos)
    end

    test "a mark left by a failed land never takes another's record; the very bytes pass", c do
      repos = c.start.(%{})

      for {caller, n} <- [{"m1", 8}, {"m2", 9}] do
        assert RepoActs.next_number(repos, caller, "facts", "K-") == {:ok, n}
        draft = Path.join(c.drafts, "K-#{n}.md")
        File.write!(draft, "#{caller} K-#{n}.md")

        assert RepoActs.run(repos, caller, [{"landfail", %{"files" => [draft]}}]) ==
                 {:refused, {:act_failed, 3, "pushed nothing"}}
      end

      # By hand: K-8 with other bytes, K-9 with the very bytes m2 marked.
      File.write!(Path.join(c.work, "facts/K-8.md"), "by hand")
      File.write!(Path.join(c.work, "facts/K-9.md"), "m2 K-9.md")
      commit!(c.git, c.work, "by hand")

      assert land(c, repos, "m1", "K-8.md") == {:refused, {:taken_at_origin, "facts/K-8.md"}}

      # An edit brings new bytes, as the land's commit needs a change.
      edit = Path.join(c.drafts, "K-9.md")
      File.write!(edit, "m2 amended")
      assert RepoActs.run(repos, "m2", [{"land", %{"files" => [edit]}}]) == {:ok, ["landed 1"]}
    end
  end

  describe "a confirm of a row from before the mark (F-804b)" do
    # Lands `name` with `text` as `caller`: an edit brings new bytes, as the land's commit needs.
    defp edit(c, repos, caller, name, text) do
      draft = Path.join(c.drafts, name)
      File.write!(draft, text)
      RepoActs.run(repos, caller, [{"land", %{"files" => [draft]}}])
    end

    defp head(c, dir), do: String.trim(run!(c.git, ["-C", dir, "rev-parse", "HEAD"], c.dir))

    test "the operator confirms a row from before the mark, and its holder's next land repairs it",
         c do
      repos = c.start.(%{})
      assert RepoActs.next_number(repos, "m1", "facts", "K-") == {:ok, 8}

      # As before F-804: the holder's record reached origin, and its row has no mark.
      File.write!(Path.join(c.work, "facts/K-8.md"), "m1 K-8.md")
      commit!(c.git, c.work, "a land before the mark")
      add = head(c, c.work)

      assert edit(c, repos, "m1", "K-8.md", "amended") ==
               {:refused, {:taken_at_origin, "facts/K-8.md"}}

      assert {:ok, [row]} = RepoActs.unconfirmed(repos, "op")

      assert %{key: "K-8", folder: "facts", by: "m1", path: "facts/K-8.md", commit: ^add} = row
      assert %{act: "repo:land"} = row.act

      assert RepoActs.confirm(repos, "op", "facts/K-8.md", add) == {:ok, "K-8"}
      assert RepoActs.unconfirmed(repos, "op") == {:ok, []}
      assert edit(c, repos, "m1", "K-8.md", "amended") == {:ok, ["landed 1"]}
      assert {:ok, [%{ended_by: "land"}]} = RepoActs.reservations(repos)

      assert {:ok, [%{actor: "op", outcome: "verified"}]} =
               Acts.rows(c.ledger, act: "repo:confirm")
    end

    test "a confirm refuses each of its checks on its own", c do
      repos = c.start.(%{})

      first =
        String.trim(run!(c.git, ["-C", c.origin, "rev-list", "--max-parents=0", "main"], c.dir))

      assert RepoActs.next_number(repos, "m1", "facts", "K-") == {:ok, 8}

      File.write!(Path.join(c.work, "facts/K-8.md"), "by hand")
      commit!(c.git, c.work, "add K-8")
      add = head(c, c.work)
      File.write!(Path.join(c.work, "facts/K-8.md"), "edited")
      commit!(c.git, c.work, "edit K-8")
      edited = head(c, c.work)

      # A commit the checkout holds and origin does not.
      File.write!(Path.join(c.kb, "facts/K-8.md"), "never pushed")
      run!(c.git, ["add", "-A"], c.kb)

      run!(
        c.git,
        ["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "local"],
        c.kb
      )

      local = head(c, c.kb)
      none = String.duplicate("0", 40)
      blob = String.trim(run!(c.git, ["-C", c.work, "rev-parse", "HEAD:facts/K-8.md"], c.dir))

      for {caller, path, commit, why} <- [
            {"m1", "facts/K-8.md", add, {:not_allowed, "m1"}},
            {"op", "facts/K-8.md", "HEAD", {:no_commit, "HEAD"}},
            {"op", "facts/K-8.md", none, {:no_commit, none}},
            {"op", "facts/K-8.md", blob, {:no_commit, blob}},
            {"op", "facts/K-8.md", local, {:not_on_origin, local}},
            {"op", "facts/K-8.md", edited, {:not_the_add, edited, add}},
            {"op", "facts/K-1.md", first, {:not_reserved, "K-1.md"}}
          ],
          do: assert(RepoActs.confirm(repos, caller, path, commit) == {:refused, why})

      assert RepoActs.unconfirmed(repos, "m1") == {:refused, {:not_allowed, "m1"}}

      assert RepoActs.confirm(repos, "op", "facts/K-8.md", add) == {:ok, "K-8"}
      assert RepoActs.confirm(repos, "op", "facts/K-8.md", add) == {:refused, {:marked, "K-8"}}
      assert edit(c, repos, "m1", "K-8.md", "mine") == {:ok, ["landed 1"]}
      assert RepoActs.confirm(repos, "op", "facts/K-8.md", add) == {:refused, {:landed, "K-8"}}
    end
  end

  describe "a land given its folder (F-612)" do
    # Files `names` under the checkout's `facts` and lands `paths` in the same turn, as `caller`.
    defp file_and_add(c, repos, caller, names, paths) do
      RepoActs.run(repos, caller, [
        {"file", %{"names" => names}},
        {"add", %{"paths" => Enum.map(paths, &Path.join(c.kb, &1))}}
      ])
    end

    defp listed(c),
      do: run!(c.git, ["-C", c.kb, "ls-tree", "-r", "--name-only", "origin/main", "facts"], c.dir)

    test "lands the caller's own numbers, where the first check read the folder as a number", c do
      repos = c.start.(%{})
      assert RepoActs.next_number(repos, "m1", "facts", "K-") == {:ok, 8}
      assert RepoActs.next_number(repos, "m1", "facts", "K-") == {:ok, 9}

      assert file_and_add(c, repos, "m1", ["K-8.md", "sub/K-9-title.md"], ["facts"]) ==
               {:ok, ["filed 2", "added"]}

      assert at_origin(c, "facts/sub/K-9-title.md") == "sub/K-9-title.md\n"
      {:ok, rows} = RepoActs.reservations(repos)
      assert for(r <- rows, do: {r.number, r.ended_by}) == [{8, "land"}, {9, "land"}]

      # The files already at origin it leaves alone are not its; one it changes is an edit.
      assert file_and_add(c, repos, "m2", ["K-1.md", "K-8.md"], ["facts"]) ==
               {:ok, ["filed 2", "added"]}

      assert at_origin(c, "facts/K-8.md") == "K-8.md\nK-8.md\n"

      # A named file in the folder, and a folder inside it, are checked the same way.
      assert RepoActs.next_number(repos, "m2", "facts", "K-") == {:ok, 10}

      assert file_and_add(c, repos, "m2", ["K-10.md"], ["facts/K-10.md"]) ==
               {:ok, ["filed 1", "added"]}

      assert file_and_add(c, repos, "m2", ["sub/K-30.md"], ["facts/sub"]) ==
               {:refused, {:then_failed, "filed 1", {:not_reserved, "K-30.md"}}}
    end

    test "refuses a file of a number no one handed out, or another's, and lands nothing", c do
      repos = c.start.(%{})
      before = listed(c)

      # A filing act that numbers its records itself, as the app's did.
      assert file_and_add(c, repos, "m1", ["K-8.md"], ["facts"]) ==
               {:refused, {:then_failed, "filed 1", {:not_reserved, "K-8.md"}}}

      assert RepoActs.next_number(repos, "m2", "facts", "K-") == {:ok, 8}

      assert file_and_add(c, repos, "m1", ["K-8-mine.md"], ["facts"]) ==
               {:refused, {:then_failed, "filed 1", {:reserved_by, "m2", "K-8"}}}

      # One file of a number no one handed out refuses the whole folder.
      assert RepoActs.next_number(repos, "m1", "facts", "K-") == {:ok, 9}

      assert file_and_add(c, repos, "m1", ["K-9.md", "K-30.md"], ["facts"]) ==
               {:refused, {:then_failed, "filed 2", {:not_reserved, "K-30.md"}}}

      run!(c.git, ["-C", c.kb, "fetch", "-q", "origin"], c.dir)
      assert listed(c) == before
      {:ok, rows} = RepoActs.reservations(repos)
      assert for(r <- rows, do: {r.number, r.ended_by}) == [{8, nil}, {9, nil}]
    end

    test "refuses a holder's first land over a record pushed by hand", c do
      repos = c.start.(%{})
      assert RepoActs.next_number(repos, "m1", "facts", "K-") == {:ok, 8}
      File.write!(Path.join(c.work, "facts/K-8.md"), "by hand\n")
      commit!(c.git, c.work, "by hand")

      assert file_and_add(c, repos, "m1", ["K-8.md"], ["facts"]) ==
               {:refused, {:then_failed, "filed 1", {:taken_at_origin, "facts/K-8.md"}}}

      assert at_origin(c, "facts/K-8.md") == "by hand\n"
    end

    test "refuses a path in the checkout outside its folder, and a folder it cannot read", c do
      repos = c.start.(%{})
      sub = Path.join(c.drafts, "sub")
      File.mkdir_p!(sub)

      for path <- [c.kb, Path.join(c.kb, "other"), Path.join(c.kb, "other/K-50.md")],
          do:
            assert(
              RepoActs.run(repos, "m1", [{"add", %{"paths" => [path]}}]) ==
                {:refused, {:outside_folder, path}}
            )

      assert RepoActs.run(repos, "m1", [{"add", %{"paths" => [sub]}}]) ==
               {:refused, {:unchecked_folder, sub}}
    end
  end
end
