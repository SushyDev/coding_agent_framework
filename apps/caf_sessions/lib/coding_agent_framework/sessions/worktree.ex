defmodule CodingAgentFramework.Sessions.Worktree do
  @moduledoc """
  The checks of a start's worktree (`docs/design.md`, "The worktree"; `model/tla/Start.tla`'s
  `Checked`, `Added` and `SweepRemoves`), as pure functions of what git prints. `Sessions` runs the
  commands through `Shell` and decides with these.

  A project is data: `%{name, repo, trunk, remote, setup, setup_timeout, env}`. The worktree of
  session `name` lives at `<root>/<project>/<name>`, where `root` is the physical path of
  `<home>/worktrees`, since git prints worktree paths with symlinks resolved.

  `remote` names the remote in `repo` that trunk lands on, such as `"origin"`. A new branch
  starts from that remote's trunk, fetched just before the add, because the local trunk branch
  lags: changes land on the remote, and nothing moves the local branch (F-510). `remote: nil`
  is the app's explicit choice of the local trunk, for a repository with no remote.

      iex> alias CodingAgentFramework.Sessions.Worktree
      iex> {:ok, p} = Worktree.project(%{name: "app", repo: "/src/app", trunk: "main",
      ...>   remote: "origin", setup: [["/usr/bin/make", "deps"]], setup_timeout: 60_000,
      ...>   env: %{"HOME" => "/h"}})
      iex> Worktree.path("/srv/caf/worktrees", p, "reviewer")
      "/srv/caf/worktrees/app/reviewer"
      iex> Worktree.branch("framework/f-55-worktrees")
      :ok
      iex> Worktree.branch("-x")
      {:refused, {:bad, :branch}}
  """

  @type project :: %{
          name: String.t(),
          repo: String.t(),
          trunk: String.t(),
          remote: String.t() | nil,
          setup: [[String.t()]],
          setup_timeout: pos_integer,
          env: %{String.t() => String.t()}
        }
  # What `git worktree list` says of a path: not listed, or listed on a branch or detached.
  @type listed :: :absent | {:branch, String.t()} | :detached

  @component ~r/\A[A-Za-z0-9_-]{1,64}\z/
  @keys [:name, :repo, :trunk, :remote, :setup, :setup_timeout, :env]

  @doc "Checks a project's data. Every command's program and the repository are absolute."
  @spec project(map) :: {:ok, project} | {:refused, term}
  def project(%{} = data) do
    p = Map.take(data, @keys)

    cond do
      map_size(p) != length(@keys) -> {:refused, {:missing, :project, @keys -- Map.keys(p)}}
      not (is_binary(p.name) and p.name =~ @component) -> {:refused, {:bad, :project}}
      not absolute?(p.repo) -> {:refused, {:bad, :repo}}
      branch(p.trunk) != :ok -> {:refused, {:bad, :trunk}}
      not (is_nil(p.remote) or branch(p.remote) == :ok) -> {:refused, {:bad, :remote}}
      true -> with {:ok, _} <- setup(p), do: {:ok, p}
    end
  end

  def project(_), do: {:refused, {:bad, :project}}

  @doc """
  Checks and picks what a project's setup needs, all that a node's config says of a project.

      iex> alias CodingAgentFramework.Sessions.Worktree
      iex> Worktree.setup(%{setup: [["/usr/bin/make", "deps"]], setup_timeout: 60_000, env: %{}, cap: 3})
      {:ok, %{setup: [["/usr/bin/make", "deps"]], setup_timeout: 60_000, env: %{}}}
      iex> Worktree.setup(%{setup: [], env: %{}})
      {:refused, {:missing, :project, [:setup_timeout]}}
  """
  @spec setup(term) :: {:ok, map} | {:refused, term}
  def setup(%{} = data) do
    keys = [:setup, :setup_timeout, :env]
    p = Map.take(data, keys)

    cond do
      map_size(p) != length(keys) -> {:refused, {:missing, :project, keys -- Map.keys(p)}}
      not (is_list(p.setup) and Enum.all?(p.setup, &command?/1)) -> {:refused, {:bad, :setup}}
      not (is_integer(p.setup_timeout) and p.setup_timeout > 0) -> {:refused, {:bad, :setup}}
      not env?(p.env) -> {:refused, {:bad, :env}}
      true -> {:ok, p}
    end
  end

  def setup(_), do: {:refused, {:bad, :project}}

  @doc """
  Checks a branch name: a plain ref name, stricter than `git check-ref-format --branch`, so it
  is never read as an option or a revision.
  """
  @spec branch(term) :: :ok | {:refused, {:bad, :branch}}
  def branch(name) when is_binary(name) do
    parts = String.split(name, "/")

    if name =~ ~r/\A[A-Za-z0-9][A-Za-z0-9._\/-]{0,199}\z/ and
         Enum.all?(
           parts,
           &(&1 != "" and not String.starts_with?(&1, ".") and
               not String.ends_with?(&1, [".", ".lock"]))
         ) and
         not String.contains?(name, ".."),
       do: :ok,
       else: {:refused, {:bad, :branch}}
  end

  def branch(_), do: {:refused, {:bad, :branch}}

  @doc "The path of session `name`'s worktree of `project` under `root`."
  @spec path(String.t(), project, String.t()) :: String.t()
  def path(root, project, name), do: Path.join([root, project.name, name])

  @doc "Whether a session's name can be a path component."
  @spec name?(String.t()) :: boolean
  def name?(name), do: is_binary(name) and name =~ @component

  @doc "The `env -i` arguments before a git or setup command: the project's environment only."
  @spec env_args(project) :: [String.t()]
  def env_args(project),
    do: ["-i" | Enum.map(Enum.sort(project.env), fn {k, v} -> "#{k}=#{v}" end)]

  @doc """
  The `env -i` arguments before git `command`. Only the fetch reaches the remote, so only it runs
  with the project's environment: the app gives it the tool home's `GIT_CONFIG_GLOBAL` (with
  GitHub's credential helper) and `GH_CONFIG_DIR`, and the `PATH` and `HOME` an agent's git
  gets. `GIT_TERMINAL_PROMPT=0` comes last, so a credential no helper answers refuses the fetch
  at once rather than waiting on a terminal. Every other command reads the checkout alone and
  runs with nothing (F-551).

      iex> alias CodingAgentFramework.Sessions.Worktree
      iex> p = %{env: %{"PATH" => "/bin", "GIT_TERMINAL_PROMPT" => "1"}}
      iex> Worktree.env_args(p, :fetch)
      ["-i", "GIT_TERMINAL_PROMPT=1", "PATH=/bin", "GIT_TERMINAL_PROMPT=0"]
      iex> Worktree.env_args(p, :list)
      ["-i"]
  """
  @spec env_args(project, term) :: [String.t()]
  def env_args(project, :fetch), do: remote_env_args(project)
  def env_args(_project, _command), do: ["-i"]

  @doc """
  The `env -i` arguments before a git that reaches the remote: the project's environment, then
  `GIT_TERMINAL_PROMPT=0`, so a credential no helper answers fails at once with git's reason.
  The worktree's fetch and `Mains`' clone and pull use it (F-551, F-553).

      iex> alias CodingAgentFramework.Sessions.Worktree
      iex> Worktree.remote_env_args(%{env: %{"HOME" => "/h"}})
      ["-i", "HOME=/h", "GIT_TERMINAL_PROMPT=0"]
  """
  @spec remote_env_args(project) :: [String.t()]
  def remote_env_args(project), do: env_args(project) ++ ["GIT_TERMINAL_PROMPT=0"]

  @doc """
  git's arguments: `:list`, `{:status, path}`, `{:branch?, b}`, `:fetch`, `{:add, path, b}`,
  `{:remove, path}`. `:fetch` moves the remote-tracking trunk only forward. The add makes the
  directory and git's record of it, on a branch that is there, and writes no file: `Tree` does
  that under its own bound (F-901).

      iex> alias CodingAgentFramework.Sessions.Worktree
      iex> p = %{repo: "/r", trunk: "main", remote: "origin"}
      iex> Worktree.git(p, :fetch)
      ["-C", "/r", "fetch", "--quiet", "--no-tags", "origin", "refs/heads/main:refs/remotes/origin/main"]
      iex> Worktree.git(p, {:add, "/w", "b"})
      ["-C", "/r", "worktree", "add", "--no-checkout", "--", "/w", "b"]
  """
  @spec git(project, term) :: [String.t()]
  def git(p, :list), do: ["-C", p.repo, "worktree", "list", "--porcelain", "-z"]
  # `--no-optional-locks`: a read writes nothing back, so an agent's git in that worktree never
  # meets this read's `index.lock` (F-145).
  def git(_p, {:status, path}),
    do: ["--no-optional-locks", "-C", path, "status", "--porcelain", "--untracked-files=all"]

  def git(p, {:branch?, b}),
    do: ["-C", p.repo, "show-ref", "--verify", "--quiet", "refs/heads/" <> b]

  def git(p, {:add, path, b}),
    do: ["-C", p.repo, "worktree", "add", "--no-checkout", "--", path, b]

  # No `+` in the refspec: a remote trunk that was rewritten refuses the fetch, never moves back.
  def git(%{remote: remote} = p, :fetch) when is_binary(remote) do
    refspec = "refs/heads/#{p.trunk}:refs/remotes/#{remote}/#{p.trunk}"
    ["-C", p.repo, "fetch", "--quiet", "--no-tags", remote, refspec]
  end

  def git(p, {:remove, path}), do: ["-C", p.repo, "worktree", "remove", "--", path]

  # F-689: the tidy pass's reads. The merge of a head into trunk, written as a tree and never
  # checked out; trunk's own tree; the remote branch that holds a head; the ignored files a
  # removal deletes, by their top folder.
  def git(p, {:merged, head}),
    do: ["-C", p.repo, "merge-tree", "--write-tree", "--no-messages", base(p), head]

  def git(p, :trunk_tree), do: ["-C", p.repo, "rev-parse", "--verify", base(p) <> "^{tree}"]

  def git(%{remote: remote} = p, {:pushed, head, b}) when is_binary(remote),
    do: ["-C", p.repo, "for-each-ref", "--contains", head, "refs/remotes/#{remote}/#{b}"]

  def git(_p, {:ignored, path}),
    do: ["--no-optional-locks", "-C", path, "status", "--porcelain", "--ignored"]

  @doc """
  What `git worktree list --porcelain -z` says of `path`.

      iex> out = "worktree /r\\0HEAD 1\\0branch refs/heads/main\\0\\0worktree /w/a\\0HEAD 1\\0detached\\0\\0"
      iex> CodingAgentFramework.Sessions.Worktree.listed(out, "/r")
      {:branch, "main"}
      iex> CodingAgentFramework.Sessions.Worktree.listed(out, "/w/a")
      :detached
      iex> CodingAgentFramework.Sessions.Worktree.listed(out, "/w/b")
      :absent
  """
  @spec listed(String.t(), String.t()) :: listed
  def listed(output, path) do
    output
    |> String.split("\0\0", trim: true)
    |> Enum.map(&String.split(&1, "\0", trim: true))
    |> Enum.find_value(:absent, fn
      ["worktree " <> ^path | fields] ->
        Enum.find_value(fields, :detached, fn
          "branch refs/heads/" <> b -> {:branch, b}
          _ -> nil
        end)

      _ ->
        nil
    end)
  end

  @doc """
  `Checked`: what a start does at its path. `status` is `git status`'s output for a listed path
  (nil when not listed). `how` is the start's kind: `:new`; `:resume`; or `:kept`, a start of a
  name whose own row ended with its tree kept (F-640). A free path is added, except for a resume,
  which needs its tree. A tree on the branch is reused when clean; a resume or a kept start takes
  it as it is, changes and all, since it holds the name's own work. Anything else is refused.

      iex> alias CodingAgentFramework.Sessions.Worktree
      iex> Worktree.decide(:absent, nil, "b", :new)
      :add
      iex> Worktree.decide({:branch, "b"}, " M x\\n", "b", :new)
      {:refused, {:worktree, :dirty}}
      iex> Worktree.decide({:branch, "b"}, " M x\\n", "b", :kept)
      :reuse
      iex> Worktree.decide(:absent, nil, "b", :resume)
      {:refused, {:worktree, :absent}}
  """
  @spec decide(listed, String.t() | nil, String.t(), :new | :resume | :kept) ::
          :add | :reuse | {:refused, term}
  def decide(:absent, _status, _branch, :resume), do: {:refused, {:worktree, :absent}}
  def decide(:absent, _status, _branch, _how), do: :add
  def decide({:branch, b}, status, b, how) when status == "" or how != :new, do: :reuse
  def decide({:branch, b}, _status, b, _how), do: {:refused, {:worktree, :dirty}}
  def decide({:branch, other}, _status, _b, _how), do: {:refused, {:worktree, {:on, other}}}
  def decide(:detached, _status, _b, _how), do: {:refused, {:worktree, :detached}}

  @doc """
  Whether `branch` is free for a tree at `path`. git checks a branch out in one worktree only, so
  a tree at another path on it refuses the start with that path, before any add (F-640). Such a
  tree is most often one kept for an ended agent, and the last part of its path is that agent's
  name: its main starts that name again, which takes the tree, or releases it.

      iex> out = "worktree /w/a\\0HEAD 1\\0branch refs/heads/b\\0\\0"
      iex> CodingAgentFramework.Sessions.Worktree.branch_free(out, "/w/c", "b")
      {:refused, {:worktree, {:branch_in, "/w/a"}}}
      iex> CodingAgentFramework.Sessions.Worktree.branch_free(out, "/w/a", "b")
      :ok
  """
  @spec branch_free(String.t(), String.t(), String.t()) :: :ok | {:refused, term}
  def branch_free(output, path, branch) do
    output
    |> String.split("\0\0", trim: true)
    |> Enum.map(&String.split(&1, "\0", trim: true))
    |> Enum.find_value(:ok, fn
      ["worktree " <> other | fields] when other != path ->
        if ("branch refs/heads/" <> branch) in fields,
          do: {:refused, {:worktree, {:branch_in, other}}}

      _ ->
        nil
    end)
  end

  @doc """
  The commit `git worktree list --porcelain -z` says `path` is at, or nil when it is not listed.

      iex> out = "worktree /w/a\\0HEAD 9f3c\\0branch refs/heads/b\\0\\0"
      iex> CodingAgentFramework.Sessions.Worktree.head(out, "/w/a")
      "9f3c"
  """
  @spec head(String.t(), String.t()) :: String.t() | nil
  def head(output, path) do
    output
    |> String.split("\0\0", trim: true)
    |> Enum.find_value(fn tree ->
      case String.split(tree, "\0", trim: true) do
        ["worktree " <> ^path | fields] -> Enum.find_value(fields, &head_field/1)
        _ -> nil
      end
    end)
  end

  defp head_field("HEAD " <> commit), do: commit
  defp head_field(_), do: nil

  @doc """
  Whether `cwd` is the worktree the framework made for session `name` of project `project`
  under `root`: the sweep reads no other path (F-311).

      iex> alias CodingAgentFramework.Sessions.Worktree
      iex> Worktree.made?("/srv/caf/worktrees", "app", "app-fix", "/srv/caf/worktrees/app/app-fix")
      true
      iex> Worktree.made?("/srv/caf/worktrees", "app", "app-fix", "/src/app/.claude/worktrees/x")
      false
  """
  @spec made?(String.t(), term, term, term) :: boolean
  def made?(root, project, name, cwd) do
    is_binary(project) and project =~ @component and name?(name) and is_binary(cwd) and
      cwd == Path.join([root, project, name])
  end

  @doc """
  `SweepRemoves`' check (F-311, `Start.tla`): an ended row's tree is removed only when it is
  listed on the row's branch, so its head is the branch's and the branch keeps the work, it is
  clean, and no job, service or copy uses it (`uses`, what does). Anything else is kept, and the
  answer says why.

      iex> alias CodingAgentFramework.Sessions.Worktree
      iex> Worktree.sweep({:branch, "b"}, "", "b", [])
      :remove
      iex> Worktree.sweep(:detached, "", "b", [])
      {:keep, {:worktree, :detached}}
      iex> Worktree.sweep({:branch, "b"}, "", "b", ["job j1"])
      {:keep, {:used, ["job j1"]}}
  """
  @spec sweep(listed, String.t() | nil, String.t(), [String.t()]) :: :remove | {:keep, term}
  def sweep({:branch, b}, "", b, []), do: :remove
  def sweep({:branch, b}, "", b, uses), do: {:keep, {:used, uses}}
  def sweep({:branch, b}, _status, b, _uses), do: {:keep, {:worktree, :dirty}}
  def sweep({:branch, other}, _status, _b, _uses), do: {:keep, {:worktree, {:on, other}}}
  def sweep(listed, _status, _b, _uses), do: {:keep, {:worktree, listed}}

  @doc """
  Whether a head is landed (F-689): the merge of the head into trunk, as `git merge-tree
  --write-tree` prints it (`merged`, its exit status 0), is trunk's own tree. Then every change
  the branch makes is in trunk already, however it got there: a fast-forward, a merge commit,
  or a squash merge, whose commit is not the head's descendant. A merge with conflicts (exit
  1), or one whose tree differs, as when trunk changed the same lines since, is not landed: the
  check errs toward keeping a tree.

      iex> alias CodingAgentFramework.Sessions.Worktree
      iex> Worktree.landed?("4b82\\n", "4b82\\n")
      true
      iex> Worktree.landed?("9e01\\n", "4b82\\n")
      false
  """
  @spec landed?(String.t(), String.t()) :: boolean
  def landed?(merged, trunk_tree) do
    [tree | _] = String.split(merged, "\n", parts: 2)
    tree != "" and tree == String.trim(trunk_tree)
  end

  @doc """
  The lines of `<pid>\\t<cwd>` that `cwd_users/2` reads, from what `lsof -w -a -d cwd -Fn`
  printed: a `p<pid>` line starts each process, and its `n<path>` line names the directory.
  This is the read on macOS, which has no `/proc`. The `f` line that some `lsof` versions
  print with each file is skipped, as is any other line.

      iex> out = "p12\\nfcwd\\nn/w/app/a\\np13\\nn/\\n"
      iex> CodingAgentFramework.Sessions.Worktree.lsof_cwds(out)
      "12\\t/w/app/a\\n13\\t/\\n"
  """
  @spec lsof_cwds(String.t()) :: String.t()
  def lsof_cwds(output) do
    {lines, _pid} =
      output
      |> String.split("\n", trim: true)
      |> Enum.reduce({[], nil}, fn
        "p" <> pid, {lines, _} -> {lines, pid}
        "n" <> cwd, {lines, pid} when pid != nil -> {["#{pid}\t#{cwd}\n" | lines], pid}
        _other, acc -> acc
      end)

    lines |> Enum.reverse() |> Enum.join()
  end

  @doc """
  The processes whose working directory is `path` or under it, from lines of `<pid>\\t<cwd>`
  (F-689; F-640's new-6): a run the framework did not start, such as a test run or a shell in
  the tree, keeps it.

      iex> out = "12\\t/w/app/a\\n13\\t/w/app/a/lib\\n14\\t/w/app/ab\\n"
      iex> CodingAgentFramework.Sessions.Worktree.cwd_users(out, "/w/app/a")
      ["process 12", "process 13"]
  """
  @spec cwd_users(String.t(), String.t()) :: [String.t()]
  def cwd_users(output, path) do
    for line <- String.split(output, "\n", trim: true),
        [pid, cwd] <- [String.split(line, "\t", parts: 2)],
        cwd == path or String.starts_with?(cwd, path <> "/"),
        do: "process " <> pid
  end

  @doc """
  The ignored files and folders `git status --porcelain --ignored` lists in a tree: what
  `git worktree remove` deletes with it. A removal records them in its act (F-640's new-4).

      iex> CodingAgentFramework.Sessions.Worktree.ignored("!! _build/\\n?? x\\n!! tmp/run.log\\n")
      ["_build/", "tmp/run.log"]
  """
  @spec ignored(String.t()) :: [String.t()]
  def ignored(output) do
    for "!! " <> entry <- String.split(output, "\n", trim: true), do: entry
  end

  @doc """
  The tidy pass's verdict on a tree whose agent ended or whose row is gone (F-689,
  `Worktree.tla`'s `Check` and `Recheck`): removed only when listed on a branch, clean, used by
  nothing, and its head landed or pushed (`saved`). `interrupted` is whether the newest row at
  the path is a start a restart cut (F-640's new-3), whose dirty tree no start of the name takes.

      iex> alias CodingAgentFramework.Sessions.Worktree
      iex> Worktree.tidy({:branch, "b"}, "", [], :landed, false)
      {:remove, :landed}
      iex> Worktree.tidy({:branch, "b"}, "", [], :unpushed, false)
      {:keep, :unpushed}
      iex> Worktree.tidy({:branch, "b"}, " M x\\n", [], nil, true)
      {:keep, :dirty_interrupted_start}
      iex> Worktree.tidy(:detached, nil, [], nil, false)
      {:keep, {:worktree, :detached}}
  """
  @spec tidy(listed, String.t() | nil, [String.t()], :landed | :pushed | :unpushed | nil, boolean) ::
          {:remove, :landed | :pushed} | {:keep, term}
  def tidy({:branch, _}, "", [], saved, _) when saved in [:landed, :pushed], do: {:remove, saved}
  def tidy({:branch, _}, "", [], _saved, _), do: {:keep, :unpushed}
  def tidy({:branch, _}, "", used, _saved, _), do: {:keep, {:used, used}}
  def tidy({:branch, _}, _dirty, _used, _saved, true), do: {:keep, :dirty_interrupted_start}
  def tidy({:branch, _}, _dirty, _used, _saved, false), do: {:keep, :dirty}
  def tidy(listed, _status, _used, _saved, _), do: {:keep, {:worktree, listed}}

  @doc """
  The ref a new branch starts from: the remote's trunk as fetched, or the local one.

      iex> CodingAgentFramework.Sessions.Worktree.base(%{remote: "origin", trunk: "main"})
      "refs/remotes/origin/main"
  """
  @spec base(map) :: String.t()
  def base(%{remote: nil, trunk: trunk}), do: trunk
  def base(%{remote: remote, trunk: trunk}), do: "refs/remotes/#{remote}/#{trunk}"

  defp command?([program | args]), do: absolute?(program) and Enum.all?(args, &is_binary/1)
  defp command?(_), do: false

  defp env?(env),
    do:
      is_map(env) and
        Enum.all?(env, fn {k, v} ->
          is_binary(k) and k =~ ~r/\A[A-Za-z_][A-Za-z0-9_]*\z/ and is_binary(v)
        end)

  defp absolute?(path), do: is_binary(path) and Path.type(path) == :absolute
end
