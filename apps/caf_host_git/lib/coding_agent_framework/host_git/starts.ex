defmodule CodingAgentFramework.HostGit.Starts do
  @moduledoc """
  `host_starts`: one row per start on a branch, over all hosts (`model/tla/HostGit.tla`'s half on
  the workstation). The rows say who holds a branch, what an agent's end named, what was fetched
  of it, and whether it may land. No host is asked, and no git runs: `CodingAgentFramework.HostGit`
  does that, and the caller writes its answers here.

  The row's `id` is the start: the model's fence, and the `<start>` of the ref its commits are
  fetched into. SQLite never gives an id twice, and a later start has a higher one. The branch's
  holder is the row with `holds = 1`. An index lets a branch have one such row, whatever host it
  names, so two starts can never both hold it.

  Each function that writes is one transaction on the caller's `db`, except `told/3`,
  `goes_on/2`, `stays/2` and those named `_within`: they write in the caller's transaction, so an end is
  kept in one commit with what told it, and a start with the row that says what it waits for. None
  starts a process. A row holds no path: `HostGit.path/2` makes it from the host's folder, the project and
  the agent.

  A start may go on in its worktree, as a resume does. A removal that was given up may still run there,
  so the use gets a number first: `again/2` writes it, `HostGit.use_again/3` marks it on the host,
  `marked/3` keeps the answer, and `goes_on/2` is written with the order. `ran/2` says that the new run
  began. Until then the end that was told stays, since the host may refuse the order with nothing run, and
  `stays/2` takes the start back to it. All that time the branch neither lands nor is released.

  An end may never be told: a person passed over it, or the host lost its store. Then a person's word that
  nothing of the agent runs there is `by_word/2`, and the commit of the next fetch is the end
  (`fetched/4`). A head that comes before that fetch is the end.

  A process that left its group may commit after the end was told, or rewrite the branch. Then the
  end and what was fetched are two commits, and `choose/3` takes the one that a person names.

  A removal is `removing/2`, then `HostGit.remove/3`, then `removed/3`.

  A landing takes time, so it is two calls. `land/2` checks that the start may land, marks it
  `landing` and holds the branch, also when it was released before, so that no other start is
  asked meanwhile. Then the caller merges the row's `ended` commit. It calls `landed/2` when that
  is done, or `not_landed/2` when the merge failed. After a crash in between, `landing/1` lists
  the rows whose merge may or may not have reached trunk. The model lands in one step;
  `docs/build-notes/F-891f.md` says why that is enough.

      iex> alias CodingAgentFramework.HostGit.Starts
      iex> {:ok, db} = Starts.open(Path.join(CodingAgentFramework.TestHost.test_dir(), "doc.db"))
      iex> base = String.duplicate("a", 40)
      iex> ask = %{project: "app", agent: "app-fix", branch: "fix/1", host: "box", base: base}
      iex> {:ok, first} = Starts.ask(db, ask)
      iex> {:refused, {:held, held}} = Starts.ask(db, %{ask | agent: "app-two", host: "laptop"})
      iex> {held.id == first.id, held.host}
      {true, "box"}
      iex> Starts.release(db, first.id)
      {:refused, :not_told}
  """

  alias CodingAgentFramework.Store

  @columns ~w(id project agent branch host base ended got holds given landing landed
              lost use again removal awaits words tip)a
  @flags ~w(holds given landing landed lost awaits)a
  @schema """
  CREATE TABLE IF NOT EXISTS host_starts (
    id INTEGER PRIMARY KEY AUTOINCREMENT, project TEXT NOT NULL, agent TEXT NOT NULL,
    branch TEXT NOT NULL, host TEXT NOT NULL, base TEXT NOT NULL, ended TEXT, got TEXT,
    holds INTEGER NOT NULL DEFAULT 1, given INTEGER NOT NULL DEFAULT 0,
    landing INTEGER NOT NULL DEFAULT 0, landed INTEGER NOT NULL DEFAULT 0,
    lost INTEGER NOT NULL DEFAULT 0, use INTEGER NOT NULL DEFAULT 1, again TEXT, removal TEXT,
    awaits INTEGER NOT NULL DEFAULT 0, words INTEGER NOT NULL DEFAULT 0,
    tip TEXT);
  CREATE UNIQUE INDEX IF NOT EXISTS host_starts_holder
    ON host_starts (project, branch) WHERE holds = 1;
  CREATE INDEX IF NOT EXISTS host_starts_branch ON host_starts (project, branch);
  """

  # As `Sessions.Worktree.name?/1`: one part of a path and of a ref.
  @name ~r/\A[A-Za-z0-9_-]{1,64}\z/
  # A host's name is one part of the fetched ref too, and may hold a dot.
  @host ~r/\A[A-Za-z0-9_-]+(\.[A-Za-z0-9_-]+)*\z/
  @commit ~r/\A([0-9a-f]{40}|[0-9a-f]{64})\z/

  @type db :: Store.db()
  @typedoc """
  A start. `base` is the commit it was asked to begin at, `ended` the commit its end named, `got`
  the commit fetched last, or the told one that a person chose instead (`choose/3`). `tip` is the
  commit fetched last, whatever was chosen, or nil since a new run began: a removal names it. `lost`
  says that its host answered and does not have the commit. `use` is the number of its worktree's
  newest use. `again` is `asked` while the host has not marked that use, then `marked`, then
  `ordered` until the host said what became of the order, else nil. `removal` is `asked`, `refused`
  or `gone`, or nil. `awaits` says that the next fetch gives the end, by a person's word, and
  `words` counts those words, and the calls that wanted a fetch (`wanted/2`), so that a fetch is known to
  have begun after the last one.
  """
  @type row :: %{
          id: pos_integer,
          project: String.t(),
          agent: String.t(),
          branch: String.t(),
          host: String.t(),
          base: String.t(),
          ended: String.t() | nil,
          got: String.t() | nil,
          holds: boolean,
          given: boolean,
          landing: boolean,
          landed: boolean,
          lost: boolean,
          use: pos_integer,
          again: String.t() | nil,
          removal: String.t() | nil,
          awaits: boolean,
          words: non_neg_integer,
          tip: String.t() | nil
        }
  @typedoc "Why the commit a start ended at is not here."
  @type not_here ::
          :not_told
          | {:not_fetched, String.t()}
          | {:moved, %{told: String.t(), fetched: String.t()}}
          | {:lost, String.t()}

  @doc "Opens (and creates) the file at `path`, with the table."
  @spec open(String.t()) :: {:ok, db} | {:refused, term}
  def open(path), do: Store.open(path, @schema)

  @doc "The table's schema, for a part that opens the instance's file with its own beside it."
  @spec schema() :: String.t()
  def schema, do: @schema

  @doc "Start `id`'s row, or nil."
  @spec get(db, pos_integer) :: row | nil
  def get(db, id), do: db |> select("id = ?1", [id]) |> List.first()

  @doc "The row that holds `branch` of `project`, or nil when the branch is free."
  @spec holder(db, String.t(), String.t()) :: row | nil
  def holder(db, project, branch) do
    db
    |> select("project = ?1 AND branch = ?2 AND holds = 1", [project, branch])
    |> List.first()
  end

  @doc """
  `Ask`: a start on `branch`, which it holds from now on. `base` is the full id of the commit it
  begins at. Refused `{:held, row}`, naming the holder, while another start holds the branch on
  any host, and `{:bad, field}` for a value no path or ref can hold.
  """
  @spec ask(db, %{
          project: String.t(),
          agent: String.t(),
          branch: String.t(),
          host: String.t(),
          base: String.t()
        }) :: {:ok, row} | {:refused, {:held, row} | {:bad, atom}}
  def ask(db, ask), do: Store.transaction(db, fn -> ask_within(db, ask) end)

  @doc "`ask/2` in a transaction that the caller holds, for a row of its own beside this one."
  @spec ask_within(db, map) :: {:ok, row} | {:refused, {:held, row} | {:bad, atom}}
  def ask_within(db, %{project: project, agent: agent, branch: branch, host: host, base: base}) do
    fields = [project: project, agent: agent, branch: branch, host: host, base: base]

    case Enum.find(fields, fn {field, value} -> not good?(field, value) end) do
      {field, _} ->
        {:refused, {:bad, field}}

      nil ->
        case holder(db, project, branch) do
          nil ->
            [[id]] = Store.insert(db, "host_starts", fields, "RETURNING id")
            {:ok, get(db, id)}

          row ->
            {:refused, {:held, row}}
        end
    end
  end

  @doc """
  `Tell`: the start's process ended, with its branch at `commit`. The same word again changes
  nothing; another commit is refused `{:told, commit}`, naming the first, also when a person's word and a
  fetch gave that one. The caller logs it.

  It opens no transaction. Call it inside a `Store.transaction/3` on `db`, with the write that
  must be kept or lost with it. That transaction holds the write lock from its start, so the row
  read here is still the one that is written.

      Store.transaction(db, fn ->
        keep_cursor(db, cursor)
        Starts.told(db, id, commit)
      end)
  """
  @spec told(db, pos_integer, String.t()) :: {:ok, row} | {:refused, term}
  def told(db, id, commit) do
    change_within(db, id, fn
      row when row.ended == commit ->
        {:ok, []}

      %{ended: nil} ->
        if good?(:base, commit), do: {:ok, ended: commit, awaits: 0}, else: bad(:commit)

      row ->
        {:refused, {:told, row.ended}}
    end)
  end

  @doc """
  What `HostGit.fetch/3` answered: the commit the start's ref here holds now, or `:lost` when its
  host answered that it does not have it, or not the branch. A later fetch that brings it takes the loss
  back. One that brings nothing new leaves what a person chose.

  `began` is the start's row as it was read before the fetch began. When a person's word was on it already,
  and no later one came, the commit is the start's end too. Without `began` it never is.
  """
  @spec fetched(db, pos_integer, String.t() | :lost, row | nil) :: {:ok, row} | {:refused, term}
  def fetched(db, id, commit, began \\ nil)
  def fetched(db, id, :lost, _began), do: change(db, id, fn _row -> {:ok, lost: 1} end)

  def fetched(db, id, commit, began) do
    change(db, id, fn row ->
      ends = if after_word?(row, began), do: [ended: commit, awaits: 0], else: []
      got = if ends == [] and commit == row.tip, do: row.got, else: commit
      new = [got: got, tip: commit, lost: 0]
      if good?(:base, commit), do: {:ok, new ++ ends}, else: bad(:commit)
    end)
  end

  defp after_word?(%{awaits: true, words: n}, %{awaits: true, words: n}), do: true
  defp after_word?(_row, _began), do: false

  @doc """
  No agent ever ran for the start, so its branch is where it was asked to begin, and that commit is here. A
  start that has an end keeps it. In the caller's transaction.
  """
  @spec never_ran(db, pos_integer) :: {:ok, row} | {:refused, term}
  def never_ran(db, id) do
    change_within(db, id, fn
      %{ended: nil, base: base} -> {:ok, ended: base, got: base, tip: base, awaits: 0}
      _row -> {:ok, []}
    end)
  end

  @doc """
  `Choose`: a person takes `take`, the commit `told` or the one `fetched`, for the start's end. The
  caller gave both a ref before (`HostGit.keep/3`). In the caller's transaction. Refused
  `{:not_offered, take}` for another commit, `:changed` when the row has other commits by now, and
  `:again` while the start is ordered to go on.
  """
  @spec choose(db, pos_integer, map) :: {:ok, row} | {:refused, term}
  def choose(db, id, %{told: told, fetched: fetched, take: take}) do
    change_within(db, id, fn
      %{again: "ordered"} -> {:refused, :again}
      %{ended: ^told, got: ^fetched, tip: ^fetched} when take == fetched -> {:ok, ended: fetched}
      %{ended: ^told, got: ^fetched, tip: ^fetched} when take == told -> {:ok, got: told}
      %{ended: ^told, got: ^fetched, tip: ^fetched} -> {:refused, {:not_offered, take}}
      _row -> {:refused, :changed}
    end)
  end

  @doc """
  A removal that the host refused may be asked once more, by a person's word. In the caller's
  transaction.
  """
  @spec ask_again(db, pos_integer) :: {:ok, row} | {:refused, term}
  def ask_again(db, id) do
    change_within(db, id, fn
      %{removal: "refused"} -> {:ok, removal: nil}
      _row -> {:ok, []}
    end)
  end

  @doc """
  `Says`: a person looked on the host, and nothing of the agent runs there. A start with no end gets it from
  the next fetch that begins now. It is on the row, so a restart loses nothing. One that was ordered to go on
  may have run, so an earlier end does not count. Another start with an end keeps it. In the caller's
  transaction.
  """
  @spec by_word(db, pos_integer) :: {:ok, row} | {:refused, term}
  def by_word(db, id) do
    change_within(db, id, fn
      %{again: again, ended: ended} when again != "ordered" and ended != nil -> {:ok, []}
      row -> {:ok, again: nil, ended: nil, awaits: 1, words: row.words + 1}
    end)
  end

  @doc """
  A call from the start's host is about a commit that is not here (`HostCall.tla`), so one more fetch is
  due. It changes no end. One that runs now began before the call, and does not count for it.
  """
  @spec wanted(db, pos_integer) :: {:ok, row} | {:refused, term}
  def wanted(db, id), do: change(db, id, fn row -> {:ok, words: row.words + 1} end)

  @doc """
  `GiveUp`: a person's word that the start is given up, though its host does not answer. The
  branch is free for another start. What the old one still does is fetched under its own ref and
  kept, and never lands. Refused `:told` once its end is known: then `release/2` frees it. A
  start that is ordered to go on may have no end again, so it is not refused.
  """
  @spec give_up(db, pos_integer) :: {:ok, row} | {:refused, term}
  def give_up(db, id), do: Store.transaction(db, fn -> give_up_within(db, id) end)

  @doc "`give_up/2` in a transaction that the caller holds."
  @spec give_up_within(db, pos_integer) :: {:ok, row} | {:refused, term}
  def give_up_within(db, id) do
    change_within(db, id, fn
      %{given: true} -> {:ok, []}
      # Its new run may have begun. What the host answers to the order settles its end.
      %{again: "ordered"} -> {:ok, given: 1, holds: 0}
      %{ended: nil} -> {:ok, given: 1, holds: 0, again: nil}
      _row -> {:refused, :told}
    end)
  end

  @doc """
  `GiveUp` with `Drops`: a person gives up a start whose last commit is not here, also when its end was told. Only
  for a host that was removed, which the caller checks in the same transaction: from any other the commit can still
  be fetched. The row keeps the commits. Refused `:here` when nothing is missing, so `release/2` frees the branch;
  `:not_held`; and `{:landing, id}`.
  """
  @spec drop_within(db, pos_integer) :: {:ok, row} | {:refused, term}
  def drop_within(db, id) do
    change_within(db, id, fn
      %{holds: false} ->
        {:refused, :not_held}

      %{landing: true} ->
        {:refused, {:landing, id}}

      row ->
        if here(row) == :ok, do: {:refused, :here}, else: {:ok, given: 1, holds: 0, again: nil}
    end)
  end

  @doc """
  `Release`: lets the branch go with no landing. Only once the start's end was told and the commit
  it named is here, so another start can go on from it. Refused `:not_held` by a start that does
  not hold the branch, `{:landing, id}` while its merge goes on (`not_landed/2` ends that), `:again`
  while it is to go on in its worktree, else
  with `t:not_here/0`.
  """
  @spec release(db, pos_integer) :: {:ok, row} | {:refused, term}
  def release(db, id) do
    change(db, id, fn
      %{holds: false} -> {:refused, :not_held}
      %{landing: true} -> {:refused, {:landing, id}}
      %{again: again} when again != nil -> {:refused, :again}
      row -> with :ok <- here(row), do: {:ok, holds: 0}
    end)
  end

  @doc """
  `Land`'s check: whether the start may land its `ended` commit. It is `landing` from now on, and
  holds the branch until `landed/2` or `not_landed/2`. Refused `:given_up`; `:landed`, already;
  `{:landing, id}` while its merge goes on; `:again` while it is to go on; `{:later, ids}` when
  later starts on the branch were not given up, held or released; or with `t:not_here/0`.
  """
  @spec land(db, pos_integer) :: {:ok, row} | {:refused, term}
  def land(db, id) do
    change(db, id, fn
      %{given: true} -> {:refused, :given_up}
      %{landed: true} -> {:refused, :landed}
      %{landing: true} -> {:refused, {:landing, id}}
      %{again: again} when again != nil -> {:refused, :again}
      row -> with [] <- later(db, row), :ok <- here(row), do: {:ok, landing: 1, holds: 1}
    end)
  end

  @doc """
  `Land`: the start's commit is on trunk, and the branch is free. The same word again changes
  nothing. Refused `:not_landing` without `land/2` before it. Nothing else is checked again: no
  start was asked since `land/2`, and the commit its end named does not change.
  """
  @spec landed(db, pos_integer) :: {:ok, row} | {:refused, term}
  def landed(db, id) do
    change(db, id, fn
      %{landed: true} -> {:ok, []}
      %{landing: true} -> {:ok, landed: 1, landing: 0, holds: 0}
      _row -> {:refused, :not_landing}
    end)
  end

  @doc """
  The merge that followed `land/2` did not reach trunk. The start holds the branch, so it may
  land again, or be released. Refused `:not_landing` without `land/2` before it.
  """
  @spec not_landed(db, pos_integer) :: {:ok, row} | {:refused, term}
  def not_landed(db, id) do
    change(db, id, fn
      %{landing: true} -> {:ok, landing: 0}
      _row -> {:refused, :not_landing}
    end)
  end

  @doc """
  The rows whose merge was begun and not settled, oldest first. After a restart the caller looks
  whether trunk has each row's `ended` commit, then calls `landed/2` or `not_landed/2`.
  """
  @spec landing(db) :: [row]
  def landing(db), do: select(db, "landing = 1 ORDER BY id", [])

  @doc """
  `Again`: the start is to go on in its worktree. It takes its branch again, and the use gets its number.
  The caller knows that no process of the last run is left to be ordered. The same word again changes
  nothing. Refused:

    * `:given_up`; `:landed`; and `{:landing, id}`;
    * `:ordered`, until the host answered the last order;
    * `:awaits`, while the next fetch is to give its end;
    * `{:removal, state}` after a removal that was asked and not refused: the start is over then;
    * `{:held, row}` while another start holds the branch;
    * `{:later, ids}` when later starts on it were not given up.
  """
  @spec again(db, pos_integer) :: {:ok, row} | {:refused, term}
  def again(db, id) do
    change(db, id, fn
      %{given: true} -> {:refused, :given_up}
      %{landed: true} -> {:refused, :landed}
      %{landing: true} -> {:refused, {:landing, id}}
      %{removal: state} when state in ["asked", "gone"] -> {:refused, {:removal, state}}
      %{again: "ordered"} -> {:refused, :ordered}
      %{awaits: true} -> {:refused, :awaits}
      %{again: again} when again != nil -> {:ok, []}
      row -> with :ok <- mine(db, row), do: {:ok, use: row.use + 1, again: "asked", holds: 1}
    end)
  end

  defp mine(db, row) do
    case holder(db, row.project, row.branch) do
      %{id: id} = other when id != row.id -> {:refused, {:held, other}}
      _ -> with [] <- later(db, row), do: :ok
    end
  end

  @doc """
  `Marks`: what `HostGit.use_again/3` answered for use number `use`: `:marked`, or `:gone` when the
  worktree was removed. Then the start is over, at the end it had. An answer for another use than the
  row's, or a second one, or one for a start that was stopped, is refused `:not_again` and changes nothing.
  """
  @spec marked(db, pos_integer, {pos_integer, :marked | :gone}) :: {:ok, row} | {:refused, term}
  def marked(db, id, {use, answer}) do
    change(db, id, fn
      %{again: "asked", use: ^use} ->
        {:ok, if(answer == :gone, do: [again: nil, removal: "gone"], else: [again: "marked"])}

      _row ->
        {:refused, :not_again}
    end)
  end

  @doc """
  `GoesOn`: the start is ordered. The end that was told stays on the row. In the caller's transaction,
  with the order. Refused `:not_marked` until the host answered.
  """
  @spec goes_on(db, pos_integer) :: {:ok, row} | {:refused, term}
  def goes_on(db, id) do
    change_within(db, id, fn
      %{again: "marked"} -> {:ok, again: "ordered"}
      _row -> {:refused, :not_marked}
    end)
  end

  @doc """
  `Hears`: the new run began, or may have. So the end that an earlier run told is not the end any
  more, and the new run's head will be. A choice between two commits counts no more either. In the
  caller's transaction, with the fact. A start that was not ordered to go on stays as it is.
  """
  @spec ran(db, pos_integer) :: {:ok, row} | {:refused, term}
  def ran(db, id) do
    change_within(db, id, fn
      %{again: "ordered"} -> {:ok, again: nil, ended: nil, tip: nil}
      _row -> {:ok, []}
    end)
  end

  @doc """
  `Stops`, or `Hears` of a refused order with no process run: the start does not go on after all, and
  the end that was told stays its end. In the caller's transaction.
  """
  @spec stays(db, pos_integer) :: {:ok, row} | {:refused, term}
  def stays(db, id), do: change_within(db, id, fn _row -> {:ok, again: nil} end)

  @doc """
  `AskRemove`: the worktree is to go from the host. The caller removes it by the row that this answers,
  and writes the answer with `removed/3`. After no answer it asks again: until then the start is over,
  since that removal may still run. Refused `:again` while the start is to go on, or with
  `t:not_here/0`. One that was given up needs no end: the host then removes it only if it was never made.
  """
  @spec removing(db, pos_integer) :: {:ok, row} | {:refused, term}
  def removing(db, id) do
    change(db, id, fn
      %{removal: "gone"} -> {:ok, []}
      %{again: again} when again != nil -> {:refused, :again}
      %{given: true, ended: nil} -> {:ok, removal: "asked"}
      row -> with :ok <- here(row), do: {:ok, removal: "asked"}
    end)
  end

  @doc """
  `Removes`: what the host answered to the removal, `:gone` or `:refused`. Never called for `:unknown`.
  """
  @spec removed(db, pos_integer, :gone | :refused) :: {:ok, row} | {:refused, term}
  def removed(db, id, answer) when answer in [:gone, :refused] do
    change(db, id, fn
      %{removal: "asked"} -> {:ok, removal: answer}
      %{removal: "gone"} when answer == :gone -> {:ok, []}
      _row -> {:refused, :not_asked}
    end)
  end

  @doc """
  Whether the commit the start ended at is here, by its row: `:ok`, or why not. The report comes
  over one way and the commits over another, so either may be first.

      iex> alias CodingAgentFramework.HostGit.Starts
      iex> Starts.here(%{ended: "c2", got: "c1", lost: false})
      {:refused, {:moved, %{told: "c2", fetched: "c1"}}}
      iex> Starts.here(%{ended: "c2", got: "c1", lost: true})
      {:refused, {:lost, "c2"}}
      iex> Starts.here(%{ended: "c2", got: "c2", lost: false})
      :ok
  """
  @spec here(row | map) :: :ok | {:refused, not_here}
  def here(%{ended: nil}), do: {:refused, :not_told}
  def here(%{ended: commit, got: commit}), do: :ok
  def here(%{ended: commit, lost: true}), do: {:refused, {:lost, commit}}
  def here(%{ended: commit, got: nil}), do: {:refused, {:not_fetched, commit}}
  def here(%{ended: told, got: got}), do: {:refused, {:moved, %{told: told, fetched: got}}}

  @doc """
  Whether `name` is a plain branch name: one that git takes, and that is never read as an option
  or a revision. The rule of `Sessions.Worktree.branch/1`, whose app will use this one.

      iex> alias CodingAgentFramework.HostGit.Starts
      iex> Enum.map(["fix/1", "-x", "a..b", "a/.b", "a.lock"], &Starts.branch?/1)
      [true, false, false, false, false]
  """
  @spec branch?(term) :: boolean
  def branch?(name) do
    is_binary(name) and name =~ ~r/\A[A-Za-z0-9][A-Za-z0-9._\/-]{0,199}\z/ and
      not String.contains?(name, "..") and
      Enum.all?(String.split(name, "/"), fn part ->
        part != "" and not String.starts_with?(part, ".") and
          not String.ends_with?(part, [".", ".lock"])
      end)
  end

  # The later starts on the branch that were not given up: the refusal that names them, or none.
  defp later(db, row) do
    where = "project = ?1 AND branch = ?2 AND id > ?3 AND given = 0 ORDER BY id"

    case select(db, where, [row.project, row.branch, row.id]) do
      [] -> []
      rows -> {:refused, {:later, Enum.map(rows, & &1.id)}}
    end
  end

  # Reads row `id`, asks `fun` what to set, and sets it, in one transaction.
  defp change(db, id, fun),
    do: Store.transaction(db, fn -> change_within(db, id, fun) end, named_by: fun)

  # The same in a transaction that the caller holds.
  defp change_within(db, id, fun) do
    with %{} = row <- get(db, id) || {:refused, {:no_start, id}},
         {:ok, fields} <- fun.(row) do
      if fields != [], do: Store.update(db, "host_starts", id, fields)
      {:ok, get(db, id)}
    end
  end

  defp select(db, where, args) do
    for row <- Store.select(db, "host_starts", @columns, where, args),
        do: Enum.reduce(@flags, row, fn flag, row -> Map.update!(row, flag, &(&1 == 1)) end)
  end

  defp good?(:branch, value), do: branch?(value)
  defp good?(:base, value), do: is_binary(value) and value =~ @commit
  defp good?(:host, value), do: is_binary(value) and value =~ @host and branch?("h/" <> value)
  defp good?(_name, value), do: is_binary(value) and value =~ @name

  defp bad(field), do: {:refused, {:bad, field}}
end
