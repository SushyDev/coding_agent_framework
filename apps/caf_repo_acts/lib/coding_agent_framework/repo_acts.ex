defmodule CodingAgentFramework.RepoActs do
  @moduledoc """
  One records repo's acts (F-492; `docs/design.md`, "Records"; `model/tla/RepoActs.tla`). An
  app keeps a repo of records with a script of its own, and declares the script's acts in its
  config (`CodingAgentFramework.RepoActs.Spec`). One process per repo takes each call in turn,
  so acts on a repo never overlap (`OneAtATime`).

  **A turn** runs in a task of its own, so the process still answers while an act runs. It
  first cleans the checkout to `origin/<remote_branch>` as fetched (`StartsFetched`): a
  `index.lock` left in it refuses the turn `{:refused, :checkout_locked}`, and is never removed
  here; a rebase or a merge left over is aborted; then `git fetch -q origin`, `git checkout -f
  --detach origin/<remote_branch>`, `git reset --hard` to it and `git clean -ffd`. The fetch
  runs with the repo's `env` alone and never waits on a terminal prompt. Every git
  runs with `core.hooksPath=/dev/null`, so no hook of the repo runs. Then the act's argv runs
  in the checkout. Each command runs within the repo's `timeout`, and its group ends with the
  task (the reaper) when the task dies first.

  An act answers `{:ok, [last_line]}`, the last line of its output, or `{:refused, {:act_failed,
  exit, last_line}}`, the line that says why. `Shell` merges the program's stderr into its
  output, so the last line is the last one the program wrote on either. A call given a second
  act (`then`) runs it in the same turn once the first succeeds, from the checkout the first
  left, with its args checked just before it runs, and answers both lines; a second that fails
  answers `{:refused, {:then_failed, first_line, why}}`. A task that crashes answers
  `{:unknown, {:crash, why}}`, and its rows are settled `unknown`.

  `next_number/4` takes a turn too: the highest number of a prefix in a folder at
  `origin/<remote_branch>`, or the highest ever handed out there, plus one, so numbers only
  grow and none is given twice (`HeldOnce`). The number is reserved (`RepoActs.Table`) until an
  act declared `lands: folder` names a path holding it in that folder, or until `hold` ms pass
  (`ReservedOnce`, `EndsByLandOrDeadline`). A folder has one spelling: `facts/` or `./facts`
  is refused `{:bad_folder, folder}`.

  **A land's check** (F-600, F-612, `LandsOwn`) runs before a `lands:` act's argv, after the
  clean or the turn's first act, on each file the land writes in its folder. A path arg outside
  the checkout lands as `folder/<last part>`, and a file in the folder as itself. A path arg
  that names the folder, or a folder inside it, lands every file there that differs from
  `origin/<remote_branch>` as the checkout holds it: untracked ones git does not ignore, and
  tracked ones added or changed. A file already at origin is an edit and passes, unless the
  land is its holder's first: then someone else put that number there, and the land is refused
  `{:taken_at_origin, path}`. A new file must begin with a number handed out to its caller: else
  it is refused `{:not_reserved, name}`, or `{:reserved_by, other, key}` for another caller's
  number. A path in the checkout outside the folder is refused `{:outside_folder, path}`, and
  a folder outside the checkout `{:unchecked_folder, path}`, as the check cannot tell where its
  files land. A listing of 16 MiB or more is refused `{:listing_too_long, command}` (F-867). A
  refused land runs nothing. A holder may land its number past its deadline, as
  no one else is ever handed it.

  **A land that passes** (F-804, `Mark`, `Push`, `Record`) first marks the rows of the files new
  at origin that hold its caller's numbers, each with the blob `git add` makes of the file
  (`git hash-object --path`, so the path's filters apply). A busy store there refuses the land
  `{:refused, :store_busy}`, and nothing runs. Then its act pushes, and its rows end by `land`,
  all in one transaction. A busy store at that end still answers `ok`, as the push went: one more
  line, `unrecorded: <keys>; the next land of them records it`, the same keys as `unrecorded`
  on the act's row, and a log line. The holder's next land of such a number finds it at origin,
  and passes as an edit when the first commit that added the file holds the row's mark: the land
  ends the row. A record whose blob is not the mark's, or a row with no mark, is someone else's
  as far as the check can tell, and stays refused. So a land's program must push the file as
  it is: one that changes it while it lands it, such as one that adds front matter or formats
  it, pushes another blob than the mark, and its holder's next land stays refused
  `{:taken_at_origin, path}`. The way out is a person's `confirm/4`, as for a row from before
  the mark (F-804b).

  Each act is a row in `Acts` before it runs, with the caller, the repo, the act and its
  args, settled with its outcome. Who may call: the operator; a main session whose project is
  one of the repo's `projects`; its delegate only with `delegates: true`. Anyone else is
  refused `{:not_allowed, caller}`.

  A call waits for its turn at most `wait` ms: one taken later is refused `{:waited, ms}` and
  never runs. A call whose caller is gone when its turn comes is dropped, unanswered. Nothing
  retries.
  """

  use GenServer

  alias CodingAgentFramework.{Acts, PhysicalPath, Programs, Shell, Store}
  alias CodingAgentFramework.RepoActs.{Spec, Table}

  require Logger

  # The longest last line an answer carries: a reason, not a log.
  @line_max 500
  # The most output kept of a command: its tail, which holds the last line.
  @output_max 65_536
  # The most output read of a git listing, whose every name counts (F-867).
  @listing_max 16_777_216
  # Every git runs with no hook of the repo's.
  @no_hooks ["-c", "core.hooksPath=/dev/null"]

  @doc """
  Starts one repo's process. Options: `name` (the repo's name), `repo` (its config, checked by
  `Spec.check/1`), `db` (the SQLite file of its reservations), `acts` (the `Acts` ledger),
  `programs` (this machine's `Programs`: git and env), `reaper` (a `Shell.Reaper`, which ends
  an act's group when its task dies), `env` (`{name, value}` pairs, the whole environment of
  the fetch, which reaches the remote: the tree gives the tool home's and `PATH`), and optionally `role` (a caller's name to `"operator"`,
  `"main"` or `"delegate"`), `project` (a caller's name to its project, or nil) and `clock`
  (ms). A `remote_branch` git's `check-ref-format` refuses stops the start with
  `{:bad_remote_branch, branch}`. The check runs within the repo's `timeout`: past it, the start
  stops with `{:unknown, {:timeout, ms}}`, and on any other exit with `{:unknown, {:git_failed,
  "check-ref-format", status, last_line}}`.
  """
  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc """
  Runs `steps`, one act `{op, args}` or two (the second its `then`), as `caller`, in one turn.
  Answers `{:ok, lines}`, a line per act, and after a land whose end met a busy store one more
  line that names its unrecorded numbers; or the first refusal.
  """
  @spec run(GenServer.server() | nil, String.t(), [{String.t(), map}]) ::
          {:ok, [String.t()]} | {:refused, term} | {:unknown, term}
  def run(server, caller, steps) when is_list(steps) and length(steps) in 1..2,
    do: call(server, {:run, caller, steps, now()}, length(steps))

  @doc """
  The next number of `prefix` in `folder` (relative to the checkout), reserved for `caller`:
  `{:ok, number}`.
  """
  @spec next_number(GenServer.server() | nil, String.t(), term, term) ::
          {:ok, pos_integer} | {:refused, term} | {:unknown, term}
  def next_number(server, caller, folder, prefix),
    do: call(server, {:next, caller, folder, prefix, now()}, 1)

  @doc """
  Gives a row from before F-804's mark its mark (`RepoActs.tla`'s `Confirm`), as `caller`, who
  must be the operator. `path` is the record at origin (`facts/K-8.md`), and `commit` the commit
  that added it. A person has read from the holder's act and from that commit that the record is
  the holder's push, never recorded; no code can tell. Each check refuses on its own:

    * `{:not_allowed, caller}` for anyone but the operator;
    * `{:bad_folder, folder}` for a path whose folder is spelled another way;
    * `{:no_commit, commit}` for a commit the checkout does not hold;
    * `{:not_on_origin, commit}` for a commit `origin/<remote_branch>` does not hold;
    * `{:not_the_add, commit, added}` unless the commit is the first that added `path`, the add
      the repair reads (`added` is that commit, or nil);
    * `{:not_reserved, name}` when no row holds the file's name;
    * `{:landed, key}` for a row its land ended, and `{:marked, key}` for one with a mark.

  Then the row's `landing` is that commit's blob of `path`, and the holder's next land of the
  record repairs it. Answers `{:ok, key}`. Each confirm is a row in `Acts`, `repo:confirm`.
  """
  @spec confirm(GenServer.server() | nil, String.t(), String.t(), String.t()) ::
          {:ok, String.t()} | {:refused, term} | {:unknown, term}
  def confirm(server, caller, path, commit),
    do: call(server, {:confirm, caller, path, commit, now()}, 1)

  @doc """
  The rows a confirm may take, as `caller`, who must be the operator: ended by nothing or by
  their deadline, with no mark, and their key at origin. Each is `%{key, folder, by, path,
  commit, act}`: the file at origin, the first commit that added it, and the holder's last land
  act on the repo, `%{id, act, outcome, reason}`, or nil. Each row is its holder's push that was
  never recorded, or someone else's record of a reserved number: only a person can tell which.
  """
  @spec unconfirmed(GenServer.server() | nil, String.t()) ::
          {:ok, [map]} | {:refused, term} | {:unknown, term}
  def unconfirmed(server, caller), do: call(server, {:unconfirmed, caller, now()}, 1)

  @doc "The repo's reservations, oldest first."
  @spec reservations(GenServer.server()) :: {:ok, [map]}
  def reservations(server), do: GenServer.call(server, :reservations, 5_000)

  # The caller's bound covers its wait and the turn: the clean's commands, a fetch and its acts,
  # each at most `Shell.bound/1`. The bounds are the repo's, so the process answers them first.
  defp call(nil, _request, _acts), do: {:refused, :no_repo}

  defp call(server, request, acts) do
    {wait, timeout} = GenServer.call(server, :bounds, 5_000)
    bound = wait + (7 + acts) * Shell.bound(timeout) + 5_000
    GenServer.call(server, request, bound)
  catch
    :exit, {:noproc, _} -> {:refused, :no_repo}
    :exit, {:timeout, _} -> {:unknown, :timeout}
    :exit, {reason, _} -> {:unknown, {:exit, reason}}
  end

  defp now, do: System.monotonic_time(:millisecond)

  @impl true
  def init(opts) do
    repo = Keyword.fetch!(opts, :repo)
    name = Keyword.fetch!(opts, :name)
    programs = Keyword.fetch!(opts, :programs)

    with :ok <- Spec.check(%{name => repo}),
         {:ok, paths} <- Programs.take(programs, [:git, :env]),
         :ok <- ref_format(programs.host, paths, repo),
         {:ok, db} <- Table.open(Keyword.fetch!(opts, :db)),
         {:ok, tasks} <- Task.Supervisor.start_link() do
      {:ok,
       %{
         name: name,
         repo: repo,
         db: db,
         acts: Keyword.fetch!(opts, :acts),
         host: programs.host,
         paths: paths,
         reaper: Keyword.fetch!(opts, :reaper),
         env: Keyword.fetch!(opts, :env),
         role: Keyword.get(opts, :role, fn _ -> "main" end),
         project: Keyword.get(opts, :project, fn _ -> nil end),
         clock: Keyword.get(opts, :clock, fn -> System.os_time(:millisecond) end),
         tasks: tasks,
         queue: :queue.new(),
         busy: nil
       }}
    else
      {:refused, why} -> {:stop, why}
      {:unknown, _} = why -> {:stop, why}
      {:error, why} -> {:stop, why}
    end
  end

  # git's own rule for a branch's name, so `origin/<remote_branch>` names one ref. git refuses a
  # name with its `die` status, 128. A check past its bound, or any other exit, has not judged
  # the name, so it is not a bad branch.
  defp ref_format(host, paths, %{remote_branch: branch, timeout: timeout}) do
    words = Shell.git_env() ++ [paths.git, "check-ref-format", "--branch", branch]

    case Shell.run(host, paths.env, words, timeout: timeout, max_output: @output_max) do
      {:ok, %{status: 0}} ->
        :ok

      {:ok, %{status: 128}} ->
        {:refused, {:bad_remote_branch, branch}}

      {:ok, %{status: status, output: out}} ->
        {:unknown, {:git_failed, "check-ref-format", status, last_line(out)}}

      other ->
        other
    end
  end

  @impl true
  def handle_call(:bounds, _from, s), do: {:reply, {s.repo.wait, s.repo.timeout}, s}

  def handle_call(:reservations, _from, s), do: {:reply, {:ok, Table.rows(s.db, s.name)}, s}

  def handle_call(request, from, s),
    do: {:noreply, take(%{s | queue: :queue.in({request, from}, s.queue)})}

  @impl true
  # The task names each row it opens, so a crash settles them.
  def handle_info({:row, pid, id}, %{busy: %{pid: pid} = busy} = s),
    do: {:noreply, %{s | busy: %{busy | rows: [id | busy.rows]}}}

  def handle_info({ref, answer}, %{busy: %{ref: ref, from: from}} = s) do
    Process.demonitor(ref, [:flush])
    GenServer.reply(from, answer)
    {:noreply, take(%{s | busy: nil})}
  end

  def handle_info({:DOWN, ref, :process, _pid, why}, %{busy: %{ref: ref} = busy} = s) do
    for id <- busy.rows,
        do: Acts.settle(s.acts, id, :unknown, reason: {:crash, inspect(why)}, acted: true)

    GenServer.reply(busy.from, {:unknown, {:crash, why}})
    {:noreply, take(%{s | busy: nil})}
  end

  def handle_info(_message, s), do: {:noreply, s}

  # The next call whose caller still waits, in a task the process does not link to.
  defp take(%{busy: nil} = s) do
    case :queue.out(s.queue) do
      {{:value, {request, {pid, _} = from}}, queue} ->
        if Process.alive?(pid) do
          parent = self()
          task = Task.Supervisor.async_nolink(s.tasks, fn -> work(s, parent, request) end)
          %{s | busy: %{ref: task.ref, pid: task.pid, from: from, rows: []}, queue: queue}
        else
          take(%{s | queue: queue})
        end

      {:empty, _} ->
        s
    end
  end

  defp take(s), do: s

  defp work(s, parent, {:run, caller, steps, asked}) do
    case turn(s, caller, asked) do
      :ok -> acts(s, parent, caller, steps, [])
      refused -> record_refused(s, parent, caller, steps, refused)
    end
  end

  defp work(s, parent, {:next, caller, folder, prefix, asked}) do
    with {:ok, id} <- claim(s, parent, caller, Spec.next_op(), %{folder: folder, prefix: prefix}) do
      answer =
        with :ok <- turn(s, caller, asked),
             :ok <- numbered?(folder, prefix),
             :ok <- clean(s),
             {:ok, listed} <-
               listing(s, ["ls-tree", "-z", "--name-only", origin(s), "--", folder <> "/"]) do
          reserve(s, caller, folder, prefix, highest(listed, prefix))
        end

      settle(s, id, answer)
    end
  end

  defp work(s, parent, {:confirm, caller, path, commit, asked}) do
    with {:ok, id} <- claim(s, parent, caller, "confirm", %{path: path, commit: commit}) do
      folder = Path.dirname(path)

      answer =
        with :ok <- operator(s, caller, asked),
             :ok <- if(Spec.folder?(folder), do: :ok, else: {:refused, {:bad_folder, folder}}),
             :ok <- clean(s),
             {:ok, sha} <- commit_of(s, commit),
             :ok <- on_origin(s, sha, commit),
             {:ok, added} <- first_add(s, path),
             :ok <- if(added == sha, do: :ok, else: {:refused, {:not_the_add, commit, added}}),
             {:ok, row} <- unmarked(s, folder, Path.basename(path)),
             {:ok, blob} <- blob_at(s, sha, path) do
          confirmed(s, row, blob)
        end

      settle(s, id, answer)
    end
  end

  defp work(s, _parent, {:unconfirmed, caller, asked}) do
    with :ok <- operator(s, caller, asked), :ok <- clean(s) do
      s.db
      |> Table.unmarked(s.name)
      |> Enum.group_by(& &1.folder)
      |> Enum.reduce_while({:ok, []}, fn {folder, rows}, {:ok, found} ->
        case candidates(s, folder, rows) do
          {:ok, more} -> {:cont, {:ok, found ++ more}}
          refused -> {:halt, refused}
        end
      end)
    end
  end

  defp operator(s, caller, asked) do
    if s.role.(caller) == "operator",
      do: turn(s, caller, asked),
      else: {:refused, {:not_allowed, caller}}
  end

  # A hash only: a word git would read as an option, or a ref that moves, names no one commit.
  # `-q --verify` exits 1 for a hash of no object or of a blob or tree; other versions of git
  # may exit 128 for the last two, and either way the hash names no commit.
  defp commit_of(s, commit) do
    with true <- is_binary(commit) and commit =~ ~r/\A[0-9a-f]{7,64}\z/,
         {:ok, out} <- git(s, ["rev-parse", "-q", "--verify", commit <> "^{commit}"]) do
      {:ok, String.trim(out)}
    else
      {:refused, {:git_failed, _, code, _}} when code in [1, 128] ->
        {:refused, {:no_commit, commit}}

      false ->
        {:refused, {:no_commit, commit}}

      other ->
        other
    end
  end

  defp on_origin(s, sha, commit) do
    case git(s, ["merge-base", "--is-ancestor", sha, origin(s)]) do
      {:ok, _} -> :ok
      {:refused, {:git_failed, _, 1, _}} -> {:refused, {:not_on_origin, commit}}
      other -> other
    end
  end

  defp unmarked(s, folder, name) do
    row = Table.holding(s.db, s.name, folder, name)

    cond do
      row == nil -> {:refused, {:not_reserved, name}}
      row.ended_by == "land" -> {:refused, {:landed, Table.key(row)}}
      row.landing != nil -> {:refused, {:marked, Table.key(row)}}
      true -> {:ok, row}
    end
  end

  defp confirmed(s, row, blob) do
    Table.mark(s.db, [{row.id, blob}])
    {:ok, Table.key(row)}
  rescue
    Store.Busy -> {:refused, :store_busy}
  end

  # The rows of one folder whose key is at origin, each with the first commit that added its
  # file and its holder's last land act.
  defp candidates(s, folder, rows) do
    with {:ok, listed} <-
           listing(s, ["ls-tree", "-r", "-z", "--name-only", origin(s), "--", folder <> "/"]) do
      at_origin = String.split(listed, <<0>>, trim: true)

      rows
      |> Enum.flat_map(fn row ->
        case Enum.find(at_origin, &Table.begins?(Path.basename(&1), Table.key(row))) do
          nil -> []
          path -> [{row, path}]
        end
      end)
      |> Enum.reduce_while({:ok, []}, fn {row, path}, {:ok, found} ->
        case first_add(s, path) do
          {:ok, commit} -> {:cont, {:ok, found ++ [candidate(s, row, path, commit)]}}
          refused -> {:halt, refused}
        end
      end)
    end
  end

  defp candidate(s, row, path, commit) do
    lands = for {op, %{lands: folder}} <- s.repo.acts, folder == row.folder, do: "repo:" <> op

    act =
      case Acts.rows(s.acts, actor: row.by, target: "repo:" <> s.name, act: lands) do
        {:ok, [_ | _] = acts} -> acts |> List.last() |> Map.take([:id, :act, :outcome, :reason])
        _ -> nil
      end

    %{key: Table.key(row), folder: row.folder, by: row.by, path: path, commit: commit, act: act}
  end

  # The caller's scope, then its wait: a call taken past its wait is refused and never runs.
  defp turn(s, caller, asked) do
    allowed =
      case s.role.(caller) do
        "operator" -> true
        "main" -> s.project.(caller) in s.repo.projects
        "delegate" -> Map.get(s.repo, :delegates, false) and s.project.(caller) in s.repo.projects
        _ -> false
      end

    waited = now() - asked

    cond do
      not allowed -> {:refused, {:not_allowed, caller}}
      waited > s.repo.wait -> {:refused, {:waited, waited}}
      true -> :ok
    end
  end

  # A call refused before its turn is still a row per act, settled `failed`.
  defp record_refused(s, parent, caller, steps, refused) do
    for {op, args} <- steps,
        {:ok, id} <- [claim(s, parent, caller, op, args)],
        do: settle(s, id, refused)

    refused
  end

  # Each step's act and args are checked just before it runs, so a second step reads the paths
  # the first one wrote.
  defp acts(_s, _parent, _caller, [], lines), do: {:ok, Enum.reverse(lines)}

  defp acts(s, parent, caller, [{op, args} | rest], lines) do
    with {:ok, id} <- claim(s, parent, caller, op, args) do
      answer =
        with {:ok, act} <- s.repo.acts |> Map.fetch(op) |> found(op),
             {:ok, words} <- Spec.fill(act, args),
             :ok <- if(lines == [], do: clean(s), else: :ok),
             {:ok, names, marks} <- own_numbers(s, caller, act, args),
             :ok <- mark(s, marks),
             {:ok, line} <- act(s, act, words) do
          {:ok, line, landed(s, id, act, names, caller)}
        end

      settle(s, id, with({:ok, line, _} <- answer, do: {:ok, line}))

      # Lines gather last first, so the first act's own line is the last one.
      case {answer, lines} do
        {{:ok, line, more}, _} ->
          acts(s, parent, caller, rest, Enum.reverse(more, [line | lines]))

        {refused, []} ->
          refused

        {{kind, why}, done} ->
          {kind, {:then_failed, List.last(done), why}}
      end
    end
  end

  # The marks of a land, before its act pushes (F-804, `RepoActs.tla`'s `Mark`): a busy store
  # refuses the land here, while nothing has left the checkout.
  defp mark(s, marks) do
    with {:ok, blobs} <- blobs(s, marks), do: Table.mark(s.db, blobs)
  rescue
    Store.Busy -> {:refused, :store_busy}
  end

  # The blob `git add` makes of each file, as its program stages it at its path in the checkout:
  # `--path` takes that path's attributes, so a filter such as `eol` gives the blob the push
  # holds, for a file outside the checkout too.
  defp blobs(s, marks) do
    Enum.reduce_while(marks, {:ok, []}, fn {row, file, source}, {:ok, blobs} ->
      case git(s, ["hash-object", "--path=" <> file, "--", source]) do
        {:ok, out} -> {:cont, {:ok, [{row.id, String.trim(out)} | blobs]}}
        refused -> {:halt, refused}
      end
    end)
  end

  # The end of a land's rows, after its push (`Record`). The push is a fact, so a busy store here
  # leaves the answer `ok`, but never silent: one more line, a note on the act's row and a log
  # line name the numbers, and the holder's next land of them ends them (`Repaired`).
  defp landed(s, id, %{lands: folder}, names, caller) when is_binary(folder) do
    rows = Table.ending(s.db, s.name, folder, names, caller)

    try do
      Table.land(s.db, rows, s.clock.())
      []
    rescue
      Store.Busy ->
        keys = Enum.join(Enum.map(rows, &Table.key/1), ", ")
        Acts.note(s.acts, id, :unrecorded, Enum.map(rows, &Table.key/1))
        Logger.warning("repo #{s.name}: a land of #{keys} was pushed, and its end not written")
        ["unrecorded: #{keys}; the next land of them records it"]
    end
  end

  defp landed(_s, _id, _act, _names, _caller), do: []

  # A land's check (`LandsOwn`), on each file the land writes in its folder (`writes/4`), before
  # its act runs: the act's own program pushes, so a refusal after it would come too late. A
  # file already at origin is an edit and passes, unless the land is its holder's first: then
  # someone else wrote that number, and the land would replace it. A new file must hold a number
  # handed to its caller, which its holder may land past its deadline, as no one else is ever
  # handed it. Answers the names whose reservations the land ends, and the marks it writes
  # first: each file new at origin that holds its caller's own number not yet landed.
  defp own_numbers(s, caller, %{lands: folder} = act, args) when is_binary(folder) do
    with {:ok, listed} <-
           listing(s, ["ls-tree", "-r", "-z", "--name-only", origin(s), "--", folder <> "/"]),
         {:ok, files} <- writes(s, folder, act, args),
         at_origin = String.split(listed, <<0>>, trim: true),
         {:ok, marks} <- checked(files, &own_number(s, caller, folder, at_origin, &1)) do
      {:ok, Enum.map(files, &Path.basename(elem(&1, 0))), marks}
    end
  end

  defp own_numbers(_s, _caller, _act, _args), do: {:ok, [], []}

  defp checked(files, check) do
    Enum.reduce_while(files, {:ok, []}, fn file, {:ok, marks} ->
      case check.(file) do
        :ok -> {:cont, {:ok, marks}}
        {:mark, mark} -> {:cont, {:ok, [mark | marks]}}
        refused -> {:halt, refused}
      end
    end)
  end

  # `:ok` when `file`, its path in the checkout, may land, `{:mark, …}` when it may and its row
  # takes a mark first, else the refusal. A holder's first land that finds its number at origin
  # passes only as its own push not recorded (`repaired/3`).
  defp own_number(s, caller, folder, at_origin, {file, source}) do
    name = Path.basename(file)
    row = Table.holding(s.db, s.name, folder, name)
    key = row && Table.key(row)
    first = row != nil and row.by == caller and row.ended_by != "land"
    taken = first && Enum.find(at_origin, &Table.begins?(Path.basename(&1), key))

    cond do
      taken -> repaired(s, row, taken)
      file in at_origin -> :ok
      row == nil -> {:refused, {:not_reserved, name}}
      row.by != caller -> {:refused, {:reserved_by, row.by, key}}
      first -> {:mark, {row, file, source}}
      true -> :ok
    end
  end

  # The holder's record at origin, pushed but not recorded (`RepoActs.tla`'s `Repaired`): the
  # first commit on origin that added `path` holds the blob the row's mark holds. Any other blob
  # is someone else's record, and a row with no mark cannot tell.
  defp repaired(s, %{landing: blob}, path) when is_binary(blob) do
    case added_blob(s, path) do
      {:ok, ^blob} -> :ok
      {:ok, _} -> {:refused, {:taken_at_origin, path}}
      other -> other
    end
  end

  defp repaired(_s, _row, path), do: {:refused, {:taken_at_origin, path}}

  # The blob of `path` in the first commit on origin that added it, or nil.
  defp added_blob(s, path) do
    case first_add(s, path) do
      {:ok, nil} -> {:ok, nil}
      {:ok, commit} -> blob_at(s, commit, path)
      refused -> refused
    end
  end

  # The first commit on origin that added `path`, or nil: the add the repair and a confirm read.
  # `git log` lists the newest first.
  defp first_add(s, path) do
    env = Shell.git_env([{"GIT_LITERAL_PATHSPECS", "1"}])
    log = ["log", "--diff-filter=A", "--format=%H", origin(s), "--", path]

    with {:ok, out} <- git(s, env, log),
         do: {:ok, out |> String.split("\n", trim: true) |> List.last()}
  end

  defp blob_at(s, commit, path) do
    with {:ok, blob} <- git(s, ["rev-parse", commit <> ":" <> path]), do: {:ok, String.trim(blob)}
  end

  # The files a land writes in its folder, each as its path in the checkout (F-612). A file
  # outside the checkout lands as `folder/<last part>`, and one in the folder as itself. A
  # folder, the land's own or one inside it, lands each file in it that differs from origin
  # (`changed/3`). Refused: a path in the checkout outside the land's folder, and a folder
  # outside the checkout, whose files the act may put anywhere.
  defp writes(s, folder, act, args) do
    with {:ok, checkout} <- physical(s.repo.path) do
      act.args
      |> Enum.flat_map(fn {name, type} -> if path?(type), do: List.wrap(args[name]), else: [] end)
      |> Enum.reduce_while({:ok, []}, fn path, {:ok, files} ->
        case written(s, checkout, folder, path) do
          {:ok, more} -> {:cont, {:ok, Enum.uniq_by(files ++ more, &elem(&1, 0))}}
          refused -> {:halt, refused}
        end
      end)
    end
  end

  defp path?(type), do: match?({:path, _}, type) or match?({:list, {:path, _}}, type)

  # Each file as `{its path in the checkout, the file the program takes it from}`.
  defp written(s, checkout, folder, path) do
    with {:ok, real} <- physical(path) do
      inside = if real == checkout, do: "", else: in_checkout(real, checkout)

      cond do
        inside == nil and File.dir?(real) -> {:refused, {:unchecked_folder, path}}
        inside == nil -> {:ok, [{Path.join(folder, Path.basename(real)), real}]}
        inside != folder and not String.starts_with?(inside, folder <> "/") -> outside(path)
        inside == folder or File.dir?(real) -> changed(s, checkout, inside)
        true -> {:ok, [{inside, real}]}
      end
    end
  end

  defp outside(path), do: {:refused, {:outside_folder, path}}

  defp in_checkout(real, checkout) do
    case String.split_at(real, byte_size(checkout) + 1) do
      {^checkout <> "/", inside} -> inside
      _ -> nil
    end
  end

  defp physical(path) do
    case PhysicalPath.resolve(path) do
      {:ok, real} -> {:ok, real}
      {:error, why} -> {:refused, {why, path}}
    end
  end

  # The files under `dir` that differ from origin as the checkout holds them: untracked ones git
  # does not ignore, which the act's `git add -A` would take, and tracked ones added or changed
  # since origin. A deleted file holds no new number. Pathspecs are literal, so a name with `*`
  # names itself.
  defp changed(s, checkout, dir) do
    env = Shell.git_env([{"GIT_LITERAL_PATHSPECS", "1"}])
    untracked = ["ls-files", "-z", "--others", "--exclude-standard", "--", dir]

    tracked = [
      "diff",
      "--name-only",
      "-z",
      "--no-renames",
      "--diff-filter=d",
      origin(s),
      "--",
      dir
    ]

    with {:ok, new} <- listing(s, env, untracked),
         {:ok, edited} <- listing(s, env, tracked) do
      (String.split(new, <<0>>, trim: true) ++ String.split(edited, <<0>>, trim: true))
      |> Enum.uniq()
      |> Enum.map(&{&1, Path.join(checkout, &1)})
      |> then(&{:ok, &1})
    end
  end

  defp found(:error, op), do: {:refused, {:no_act, op}}
  defp found(ok, _op), do: ok

  defp act(s, %{argv: [program | _]}, words) do
    path = Path.expand(program, s.repo.path)

    case Shell.run(s.host, path, words, run_opts(s)) do
      {:ok, %{status: 0, output: out}} -> {:ok, last_line(out)}
      {:ok, %{status: status, output: out}} -> {:refused, {:act_failed, status, last_line(out)}}
      other -> other
    end
  end

  # The checkout made the remote's as fetched, whatever an act before left in it.
  defp clean(s) do
    with :ok <- unlocked(s),
         :ok <- tried(git(s, ["rebase", "--abort"])),
         :ok <- tried(git(s, ["merge", "--abort"])),
         {:ok, _} <- git(s, fetch_env(s), ["fetch", "-q", "origin"]),
         {:ok, _} <- git(s, ["checkout", "-q", "-f", "--detach", origin(s)]),
         {:ok, _} <- git(s, ["reset", "-q", "--hard", origin(s)]),
         {:ok, _} <- git(s, ["clean", "-q", "-ffd"]),
         do: :ok
  end

  # A lock may be a git still running, or one that died: a person decides which.
  defp unlocked(s) do
    with {:ok, out} <- git(s, ["rev-parse", "--git-path", "index.lock"]) do
      lock = Path.expand(String.trim(out), s.repo.path)
      if File.exists?(lock), do: {:refused, :checkout_locked}, else: :ok
    end
  end

  # An abort with nothing to abort exits with git's `die` status, 128. Any other exit, such as a
  # signal's, did not say there was nothing to abort, so it ends the turn.
  defp tried({:ok, _}), do: :ok
  defp tried({:refused, {:git_failed, _, 128, _}}), do: :ok
  defp tried(other), do: other

  defp origin(s), do: "origin/" <> s.repo.remote_branch

  # The fetch alone reaches the remote: it runs with `env` only, as a project's fetch does, and
  # `GIT_TERMINAL_PROMPT=0` last, so a credential no helper answers fails it at once (F-553).
  defp fetch_env(s),
    do:
      ["-i" | for({name, value} <- s.env, do: name <> "=" <> value)] ++ ["GIT_TERMINAL_PROMPT=0"]

  # Git under `env` with `Shell.git_env/1` (F-339): no repository the VM's environment names
  # reaches it.
  defp git(s, args), do: git(s, Shell.git_env(), args)

  # A listing read whole. The shell keeps the tail of an output past its bound, and a name lost
  # there reads as a file not at origin, so an output that reached the bound is no listing.
  defp listing(s, args), do: listing(s, Shell.git_env(), args)

  defp listing(s, env, args) do
    case git(s, env, args, max_output: @listing_max) do
      {:ok, out} when byte_size(out) >= @listing_max ->
        {:refused, {:listing_too_long, hd(args)}}

      other ->
        other
    end
  end

  defp git(s, env, args, opts \\ []) do
    words = env ++ [s.paths.git | @no_hooks] ++ ["-C", s.repo.path | args]

    case Shell.run(s.host, s.paths.env, words, Keyword.merge(run_opts(s), opts)) do
      {:ok, %{status: 0, output: out}} ->
        {:ok, out}

      {:ok, %{status: status, output: out}} ->
        {:refused, {:git_failed, hd(args), status, last_line(out)}}

      other ->
        other
    end
  end

  defp run_opts(s),
    do: [timeout: s.repo.timeout, cd: s.repo.path, reaper: s.reaper, max_output: @output_max]

  defp last_line(out) do
    line = out |> String.split("\n", trim: true) |> List.last() || ""
    if byte_size(line) > @line_max, do: binary_part(line, 0, @line_max), else: line
  end

  defp numbered?(folder, prefix) do
    cond do
      not is_binary(prefix) or prefix == "" or String.contains?(prefix, ["/", "\n", <<0>>]) ->
        {:refused, {:bad_prefix, prefix}}

      not Spec.folder?(folder) ->
        {:refused, {:bad_folder, folder}}

      true ->
        :ok
    end
  end

  defp highest(listed, prefix) do
    pattern = ~r/\A#{Regex.escape(prefix)}(\d+)(?!\d)/

    listed
    |> String.split(<<0>>, trim: true)
    |> Enum.flat_map(fn path ->
      case Regex.run(pattern, Path.basename(path)) do
        [_, n] -> [String.to_integer(n)]
        nil -> []
      end
    end)
    |> Enum.max(fn -> 0 end)
  end

  defp reserve(s, caller, folder, prefix, on_remote) do
    now = s.clock.()
    Table.expire(s.db, s.name, now)
    n = Table.highest(s.db, s.name, folder, prefix, on_remote) + 1

    Table.reserve(s.db, %{
      repo: s.name,
      folder: folder,
      prefix: prefix,
      number: n,
      by: caller,
      at: now,
      until: now + s.repo.hold
    })

    {:ok, n}
  end

  defp claim(s, parent, caller, op, args) do
    with {:ok, id} <-
           Acts.claim(s.acts, caller, "repo:" <> s.name, nil, "repo:" <> op,
             detail: %{args: args}
           ) do
      send(parent, {:row, self(), id})
      {:ok, id}
    end
  end

  # An act that ran and failed is `failed` with its time; a refusal before it ran has none.
  defp settle(s, id, answer) do
    case answer do
      {:ok, v} ->
        Acts.settle(s.acts, id, :verified, acted: true, answer: v)

      {:refused, {:act_failed, _, _} = why} ->
        Acts.settle(s.acts, id, :failed, acted: true, reason: why)

      other ->
        Acts.answered(s.acts, id, other)
    end

    answer
  end
end
