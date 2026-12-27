defmodule CodingAgentFramework.HomeMoveEncodedTest do
  # The home move's encoded values (F-815): each declared column written by its owner's own
  # writer, in the file `Store.Places` names, and read back by its owner after the move. A home
  # with only databases, so each test moves one tree, as this VM's own user, with no chown.
  use ExUnit.Case, async: true

  alias CodingAgentFramework.{
    Accounts,
    Delegates,
    Handover,
    HomeMove,
    Mailbox,
    Sessions,
    Settings
  }

  alias CodingAgentFramework.{Store, Stream, Transcripts}
  alias CodingAgentFramework.Copies.Table, as: Copies
  alias CodingAgentFramework.HomeMove.{Encoded, Files, Journal}
  alias CodingAgentFramework.JobQueue.Table, as: JobQueue
  alias CodingAgentFramework.Jobs.Table, as: Jobs
  alias CodingAgentFramework.Mains.Starts
  alias CodingAgentFramework.Runs.Table, as: Runs
  alias CodingAgentFramework.Services.Table, as: Services
  alias CodingAgentFramework.Store.Places
  alias Exqlite.Sqlite3

  import CodingAgentFramework.TestHost, only: [program!: 1, test_dir: 0, user: 0]

  setup do
    root = test_dir()
    old = Path.join(root, "old/home")
    new = Path.join(root, "new/home")
    File.mkdir_p!(old)
    File.mkdir_p!(Path.dirname(new))
    # The drain reads the agents table in `caf.db`, made here by its owner.
    with_db(Sessions.Table.open(Path.join(old, Places.caf_db())), fn _ -> :ok end)
    {group, 0} = System.cmd(program!(:id), ["-gn"])

    {:ok, move} =
      HomeMove.new(
        home: {old, new},
        trees: [],
        renames: [],
        user: user(),
        group: String.trim(group),
        host: "h",
        programs: programs(),
        chown: false
      )

    %{root: root, old: old, new: new, move: move, w: Path.join(old, "worktrees/w")}
  end

  # Both calls of a move (F-911): the first through the seal under the hold, then the second
  # with `after: true`. A run that stops at a step of the first makes the first alone.
  defp both(move, opts \\ []) do
    held = Enum.take_while(HomeMove.steps(move, true), &(&1 != "verify"))

    if opts[:until] in held do
      HomeMove.run(move, opts)
    else
      with {:ok, first} <- HomeMove.run(move, Keyword.drop(opts, [:remove_old, :until])),
           {:ok, second} <- HomeMove.run(move, [after: true] ++ opts),
           do: {:ok, first ++ second}
    end
  end

  defp programs do
    Map.new(~w(git id ps chown sync cp find stat)a, &{&1, program!(&1)})
  end

  # Each declared column, written by its owner into `home`, a path under the old home in it, in
  # rows of `host`. Answers the `{table, column}` each write covers, so the test can compare with
  # the list. The move's own host is "h"; its messages name no host, as `Mailbox` sets one only on
  # a row it hands to another host.
  defp write_all(home, w, host \\ "h") do
    caf = Path.join(home, Places.caf_db())
    tag = if host == "h", do: "", else: "-" <> host

    covered = [
      with_db(Starts.open(caf), fn db ->
        start = %{
          host: host,
          project: "p",
          name: "m",
          deadline: 1,
          start: %{cwd: w, argv: [~c"#{w}/bin"]}
        }

        Starts.update(db, Starts.waiting(db, start).id, status: "refused")
        {"main_starts", "start"}
      end),
      with_db(Delegates.Table.open(caf), fn db ->
        id = Delegates.Table.waiting(db, %{delegate(%{cwd: w}) | host: host})
        Delegates.Table.update(db, id, status: "finished")
        # A finished delegate's place (F-834): an offset into its transcript, and its seam.
        place = %{Transcripts.Fold.place("m") | seen: ["#{w}/x"]}
        place = Map.put(place, :read, %{offset: 200, seam: "#{w}\"}\n"})
        Delegates.Table.update(db, id, place: Transcripts.Fold.place_binary(place))
        [{"delegates", "start"}, {"delegates", "place"}]
      end),
      with_db(Handover.Table.open(caf), fn db ->
        row = %{agent: "m", state: :failed, attempt: 1, act: 3, since: 1, target: %{}}
        Handover.Table.save(db, host, [Map.merge(row, %{reason: {:copy, w}, passed: false})], [])
        {"handover_rows", "data"}
      end),
      (
        at = %{db: caf, host: host}
        {:ok, %{rev: rev}} = Accounts.Declared.start(at, %{}, %{}, 1)
        waits = [{:waits_for_start, [{"idleCompaction", {:symlink, Path.join(w, "s.json")}}]}]
        row = %{account: "a", started_at: 1, rev: rev, answers: waits, live: %{}, judged_at: 1}
        {:ok, ["m"]} = Settings.Table.put(at, rev, ["m"], %{"m" => row})
        {"settings_answers", "answers"}
      ),
      with_db(Stream.Table.open(caf), fn db ->
        fold = %{Stream.Fold.new() | last_result: %{"cwd" => w}}
        Stream.Table.write(db, host, [{"s1", %{socket: "s1", transcript: w, fold: fold}}], nil)
        {"stream_delegates", "fold"}
      end),
      with_db(Transcripts.Table.open(caf), fn db ->
        fold = %{Transcripts.Fold.new() | offset: 100, seam: "{}\n"}
        row = %{path: "#{w}/s1.jsonl", fold: fold, rewrites: 0, problem: nil}
        Transcripts.Table.write(db, host, [{"a", [{"s1", row}]}], 1)
        {"transcripts_sessions", "fold"}
      end),
      with_db(Mailbox.Table.open(caf), fn db ->
        for {uuid, status, from_byte} <- [{"u1", "sending", 812}, {"u2", "delivered", 500}] do
          row = %{from: "a", to: "b", text: w, uuid: uuid <> tag, kind: "msg"}
          id = Mailbox.Table.store(db, row)
          Mailbox.Table.update(db, id, status: status, from_byte: from_byte)
          if host != "h", do: Mailbox.Table.update(db, id, host: host)
        end

        {"messages", "from_byte"}
      end),
      part(home, :jobs, &Jobs.open/1, fn db ->
        job = %{id: "j1" <> tag, host: host, project: "p", name: "j", state: "exited"}
        job = Map.merge(job, %{worktree: w, log: "#{w}/log"})
        Jobs.put(db, Map.put(job, :record, Jobs.record_text(%{paths: [w]})))
        {"jobs", "record"}
      end),
      part(home, :runs, &Runs.open/1, fn db ->
        run = %{
          id: "r1" <> tag,
          host: host,
          first_at: 1,
          deadline_at: 2,
          state: "ended",
          safe: 1,
          reruns: 0
        }

        Runs.put(db, Map.merge(run, %{told: 1, spec: Runs.spec_text(%{worktree: w})}))
        {"runs", "spec"}
      end),
      part(home, :services, &Services.open/1, fn db ->
        Services.put(db, %{
          name: "web" <> tag,
          host: host,
          project: "p",
          copy: "c",
          worktree: w,
          argv: ["#{w}/run"],
          env: [{"HOME", w}],
          prepare: ["#{w}/prepare"],
          source: w,
          keep: false,
          restarts: 0,
          state: "stopped",
          opens: 0
        })

        [{"services", "argv"}, {"services", "env"}, {"services", "prepare"}]
      end)
    ]

    List.flatten(covered)
  end

  # The other tables of a home whose rows name a host and a path, in rows of `host`.
  defp write_more(home, w, host) do
    with_db(Sessions.Table.open(Path.join(home, Places.caf_db())), fn db ->
      agent = %{host: host, name: "a", project: "p", socket: "s", cwd: w}
      Sessions.Table.starting(db, agent)
    end)

    part(home, "parts/copies/copies.db", &Copies.open/1, fn db ->
      trees = JSON.encode!(%{"p" => %{"worktree" => w, "commit" => "c"}})
      Copies.put(db, {host, "p", "p-1"}, %{state: "free", trees: trees})
    end)

    part(home, "parts/queue/queue.db", &JobQueue.open/1, fn db ->
      ask = %{module: "Runs", kind: :heavy, key: host, owner: %{}, where: %{}, units: 1}
      ask = Map.merge(ask, %{repeats: true, timeout: 1, payload: %{worktree: w}})
      {:ok, %{id: id}} = JobQueue.ask(db, ask, 1)
      Store.update(db, "job_queue", id, host: host)
    end)
  end

  # Every row of `host` in the framework's files, as `{file, table, row}` with the row's columns
  # by name.
  defp rows_of(home, host) do
    files = [Places.caf_db() | Path.wildcard(Path.join(home, "parts/*/*.db"))]

    for file <- Enum.map(files, &Path.relative_to(&1, home)),
        [table] <- read(home, file, "SELECT name FROM sqlite_master WHERE type = 'table'"),
        columns = List.flatten(read(home, file, "SELECT name FROM pragma_table_info('#{table}')")),
        "host" in columns,
        row <- read(home, file, "SELECT * FROM #{table} WHERE host = '#{host}' ORDER BY rowid"),
        do: {file, table, Map.new(Enum.zip(columns, row))}
  end

  # The `{table, column}` of each value that differs between two reads of the same rows.
  defp changed(before, later) do
    assert length(before) == length(later)

    for {{file, table, old}, {file, table, new}} <- Enum.zip(before, later),
        {column, value} <- old,
        new[column] != value,
        uniq: true,
        do: {table, column}
  end

  # The tree, as a refused run leaves it: the run's hold makes `home.lock`, and a read of a WAL
  # database leaves SQLite's empty `-wal` and its `-shm` index beside it, neither a change.
  defp digest(root) do
    root
    |> Files.digest()
    |> Map.reject(fn {key, _} ->
      Path.basename(key) == "home.lock" or String.ends_with?(key, ["-wal", "-shm"])
    end)
  end

  defp delegate(start),
    do: %{
      host: "h",
      name: "d",
      branch: "b",
      model: "m",
      brief_uuid: "u",
      deadline: 1,
      start: start
    }

  # A stored start, read as the term it keeps.
  defp start(home, table) do
    [[bytes]] = read(home, Places.caf_db(), "SELECT start FROM #{table}")
    :erlang.binary_to_term(bytes)
  end

  defp with_db({:ok, db}, fun) do
    fun.(db)
  after
    Store.let_go(db)
  end

  defp part(home, name, open, fun) when is_atom(name),
    do: part(home, Places.db(name), open, fun)

  defp part(home, file, open, fun) do
    path = Path.join(home, file)
    File.mkdir_p!(Path.dirname(path))
    with_db(open.(path), fun)
  end

  defp read(home, file, sql) do
    {:ok, db} = Sqlite3.open(Path.join(home, file), mode: :readonly)
    {:ok, stmt} = Sqlite3.prepare(db, sql)
    {:ok, rows} = Sqlite3.fetch_all(db, stmt)
    Sqlite3.close(db)
    rows
  end

  defp exec(path, sql, args) do
    {:ok, db} = Sqlite3.open(path)
    {:ok, stmt} = Sqlite3.prepare(db, sql)
    :ok = Sqlite3.bind(stmt, args)
    :done = Sqlite3.step(db, stmt)
    Sqlite3.release(db, stmt)
    Sqlite3.close(db)
  end

  defp folds(home) do
    {:ok, db} = Transcripts.Table.open(Path.join(home, Places.caf_db()))
    folds = Transcripts.Table.folds(db, "h")
    Store.let_go(db)
    folds
  end

  defp from_bytes(home),
    do: read(home, Places.caf_db(), "SELECT uuid, from_byte FROM messages ORDER BY uuid")

  test "every declared column, written by its owner, is read back by its owner moved", c do
    covered = write_all(c.old, c.w)
    assert Enum.sort(covered) == Enum.sort(Enum.map(Encoded.columns(), &{&1.table, &1.column}))

    assert {:ok, steps} = both(c.move)
    assert {"verify", :passed} in steps
    w = Path.join(c.new, "worktrees/w")
    caf = Path.join(c.new, Places.caf_db())

    assert start(c.new, "main_starts") == %{cwd: w, argv: [~c"#{w}/bin"]}
    assert start(c.new, "delegates") == %{cwd: w}

    # The delegate's place: its paths moved, its offset kept, and its next chunk refolds.
    [[bytes]] = read(c.new, Places.caf_db(), "SELECT place FROM delegates")
    assert {:ok, place} = Transcripts.Fold.place_from_binary(bytes)
    assert {place.seen, place.read} == {["#{w}/x"], %{offset: 200, seam: <<0>>}}

    {:ok, db} = Handover.Table.open(caf)
    assert [%{agent: "m", reason: {:copy, ^w}}] = Handover.Table.rows(db, "h")
    Store.let_go(db)

    {:ok, db} = Stream.Table.open(caf)

    assert %{"s1" => %{transcript: ^w, fold: %{last_result: %{"cwd" => ^w}}}} =
             Stream.Table.delegates(db, "h")

    Store.let_go(db)

    # The owner's function ran: the fold keeps its offset, and its next read refolds.
    path = "#{w}/s1.jsonl"
    assert %{{"a", "s1"} => %{path: ^path, fold: fold}} = folds(c.new)
    assert {fold.offset, fold.seam} == {100, <<0>>}
    assert Transcripts.Fold.take(fold, String.duplicate("{}\n", 40)) == :rewritten

    # The row not settled reads its transcript from the start; the delivered one is as it was.
    assert from_bytes(c.new) == [["u1", 0], ["u2", 500]]

    assert [[record]] = read(c.new, Places.db(:jobs), "SELECT record FROM jobs")
    assert Jobs.record(record) == {:ok, %{paths: [w]}}
    assert [[spec]] = read(c.new, Places.db(:runs), "SELECT spec FROM runs")
    assert Runs.spec(spec) == %{worktree: w}

    {:ok, db} = Services.open(Path.join(c.new, Places.db(:services)))
    assert %{argv: [argv], env: [{"HOME", ^w}], prepare: [prepare]} = Services.get(db, "web")
    assert {argv, prepare} == {"#{w}/run", "#{w}/prepare"}
    Store.let_go(db)

    {"rewrite", rewrite} = List.keyfind(steps, "rewrite", 0)
    assert rewrite.foreign == []
  end

  # F-979: several hosts share one store, and only this one's home moves. What is left is found by
  # the owners' own writers, in every table a row of another host may stand in.
  test "another host's rows keep their paths, but for those that name a place in this home", c do
    File.mkdir_p!(c.w)

    for host <- ["h", "other"] do
      write_all(c.old, c.w, host)
      write_more(c.old, c.w, host)
    end

    # A job no host took is this home's: its row's host is empty.
    part(c.old, :jobs, &Jobs.open/1, fn db ->
      job = %{id: "j0", host: "", project: "p", name: "j", state: "interrupted"}
      Jobs.put(db, Map.put(job, :log, "#{c.w}/log"))
    end)

    {own, others} = {rows_of(c.old, "h"), rows_of(c.old, "other")}
    assert {:ok, %{check: :ok, actions: actions}} = HomeMove.plan(c.move)
    assert {:ok, steps} = both(c.move)
    assert {"verify", :passed} in steps

    here = [
      {"copies", "trees"},
      {"job_queue", "payload"},
      {"jobs", "record"},
      {"jobs", "worktree"},
      {"runs", "spec"},
      {"services", "source"},
      {"services", "worktree"}
    ]

    assert Enum.sort(changed(others, rows_of(c.new, "other"))) == here

    # A place in this home, read back by its owner: the row's host is where its job ran.
    w = Path.join(c.new, "worktrees/w")

    for {_, "jobs", job} <- rows_of(c.new, "other") do
      assert {job["worktree"], job["log"]} == {w, "#{c.w}/log"}
      assert Jobs.record(job["record"]) == {:ok, %{paths: [w]}}
    end

    log = "#{w}/log"
    assert [{_, "jobs", %{"log" => ^log}}] = rows_of(c.new, "")

    assert read(c.new, Places.caf_db(), "SELECT DISTINCT text FROM messages WHERE host IS NULL") ==
             [[w]]

    # Each of the columns left is one the move changed in this host's rows, or nothing is shown by
    # its staying as it was. A message of this host names none, so its rows are not in `own`.
    left = for {:other_host, _, table, column, "other", _} <- actions, do: {table, column}
    assert left != []

    assert Enum.sort((left -- [{"messages", "text"}]) ++ here) --
             changed(own, rows_of(c.new, "h")) == []

    # What is left is listed by table and host: in the dry run, in the step's answer and in the
    # journal.
    caf = Path.join(c.old, Places.caf_db())
    assert {:other_host, caf, "agents", "cwd", "other", 1} in actions
    assert {:other_host, caf, "messages", "text", "other", 2} in actions
    assert {:other_host, Path.join(c.old, Places.db(:jobs)), "jobs", "log", "other", 1} in actions

    {"rewrite", %{other_host: listed}} = List.keyfind(steps, "rewrite", 0)
    moved = Path.join(c.new, Places.caf_db())
    assert {:other_host, moved, "agents", "cwd", "other", 1} in listed

    assert Enum.sort(for {_, _, table, column, _, _} <- listed, do: {table, column}) ==
             Enum.sort(left)

    {:ok, %{entries: entries}} = Journal.read(Journal.path(c.new))
    entry = %{"kind" => "other_host", "path" => moved, "table" => "agents", "column" => "cwd"}
    entry = Map.merge(entry, %{"host" => "other", "n" => 1, "step" => "rewrite"})
    assert entry in entries

    assert Mix.Tasks.Caf.Move.line({:other_host, moved, "agents", "cwd", "other", 1}) =~
             "agents.cwd (1 rows of host other)"
  end

  test "another host's value the move cannot read refuses nothing, and this host's does", c do
    caf = Path.join(c.old, Places.caf_db())
    exec(caf, "CREATE TABLE extra (host TEXT, v)", [])
    zipped = :erlang.term_to_binary(String.duplicate(c.w, 50), [:compressed])
    values = [{:blob, zipped}, {:blob, :erlang.term_to_binary([c.w])}]
    for v <- values, do: exec(caf, "INSERT INTO extra VALUES ('other', ?1)", [v])

    with_db(Starts.open(caf), fn _ -> :ok end)

    sql =
      "INSERT INTO main_starts (host, project, name, account, status, called_at, deadline, " <>
        "created_at, updated_at, start) VALUES (?2, 'p', 'm', '', 'refused', 1, 1, 1, 1, ?1)"

    exec(caf, sql, [{:blob, "not a term " <> c.w}, "other"])
    exec(caf, sql, [nil, "h"])
    assert {:ok, %{check: :ok}} = HomeMove.plan(c.move)

    exec(caf, "UPDATE extra SET host = 'h'", [])
    exec(caf, sql, [{:blob, "not a term " <> c.w}, "h"])
    assert {:ok, %{check: {:refused, {:opaque, opaque}}}} = HomeMove.plan(c.move)

    # The last is named by its row, the third.
    assert Enum.sort(opaque) == [
             {:compressed, caf, "extra", "v", 1},
             {:undeclared, caf, "extra", "v", 1},
             {:undecodable, caf, "main_starts", "start", 3}
           ]
  end

  test "another host's agent whose folder is not on this machine is not reported", c do
    write_more(c.old, c.w, "other")
    assert {:ok, %{actions: actions}} = HomeMove.plan(c.move)
    assert Enum.filter(actions, &match?({:cwd_missing, _, _}, &1)) == []

    write_more(c.old, c.w, "h")
    assert {:ok, %{actions: actions}} = HomeMove.plan(c.move)
    assert {:cwd_missing, "a", c.w} in actions
  end

  # A run cut before F-979 left a journal that names no host.
  test "a move whose journal names no host goes on, and one of another host does not", c do
    write_all(c.old, c.w)
    assert {:ok, _} = both(c.move, until: "move 0")
    journal = Path.join(c.new, Path.basename(Journal.path(c.new)))
    line = File.read!(journal)
    assert line =~ ~s("host":"h")

    assert both(%{c.move | host: "other"}) == {:refused, {:journal_differs, journal}}

    File.write!(journal, String.replace(line, ~r/"host":"h",|,"host":"h"/, ""))
    refute File.read!(journal) =~ ~s("host")
    assert {:ok, steps} = both(c.move)
    assert {"verify", :passed} in steps
  end

  # `HomeMove.tla`'s `NoTrustedShift`: the owner's function runs on every stored offset, whether
  # or not its row still holds the old prefix. A cut after the transcript was rewritten and
  # before its fold's row leaves a row with no old path, and the next run still resets it.
  test "a cut between a transcript's rewrite and its fold's row: the next read refolds", c do
    write_all(c.old, c.w)
    assert {:ok, _} = both(c.move, until: "move 0")

    # The cut run's rewrite: the text files and text columns, no declared value.
    assert {:ok, _} = Files.rewrite([c.new], HomeMove.mapping(c.move), [Journal.path(c.new)])
    assert %{{"a", "s1"} => %{fold: %{seam: "{}\n"}}} = folds(c.new)
    assert from_bytes(c.new) == [["u1", 812], ["u2", 500]]

    assert {:ok, steps} = both(c.move)
    assert {"verify", :passed} in steps
    assert %{{"a", "s1"} => %{fold: %{offset: 100, seam: <<0>>}}} = folds(c.new)
    assert from_bytes(c.new) == [["u1", 0], ["u2", 500]]
  end

  test "a value that does not decode refuses the move before anything changes", c do
    caf = Path.join(c.old, Places.caf_db())
    with_db(Starts.open(caf), fn _ -> :ok end)

    sql =
      "INSERT INTO main_starts (host, project, name, account, status, called_at, deadline, " <>
        "created_at, updated_at, start) VALUES ('h', 'p', 'm', '', 'refused', 1, 1, 1, 1, ?1)"

    exec(caf, sql, [{:blob, "not a term " <> c.w}])
    before = digest(c.root)

    assert {:refused, {:opaque, [{:undecodable, ^caf, "main_starts", "start", 1}]}} =
             both(c.move)

    assert digest(c.root) == before
    assert {:ok, %{check: {:refused, {:opaque, [_]}}}} = HomeMove.plan(c.move)
  end

  test "two map keys the rewrite would make one refuse the move", c do
    new_w = Path.join(c.new, "worktrees/w")
    caf = Path.join(c.old, Places.caf_db())

    with_db(Delegates.Table.open(caf), fn db ->
      id = Delegates.Table.waiting(db, delegate(%{c.w => 1, new_w => 2}))
      Delegates.Table.update(db, id, status: "finished")
    end)

    assert {:refused, {:opaque, [{:key_clash, ^caf, "delegates", "start", 1, ^new_w}]}} =
             both(c.move)
  end

  test "an undeclared column holding an old path encoded, or a compressed term, refuses", c do
    caf = Path.join(c.old, Places.caf_db())
    db = Path.join(c.old, Places.db(:jobs))
    File.mkdir_p!(Path.dirname(db))

    for {path, sql, value} <- [
          {caf, "CREATE TABLE extra (v BLOB)", {:blob, :erlang.term_to_binary([c.w])}},
          {db, "CREATE TABLE extra (v TEXT)", Base.encode64(:erlang.term_to_binary({1, c.w}))}
        ] do
      exec(path, sql, [])
      exec(path, "INSERT INTO extra VALUES (?1)", [value])
    end

    zipped = :erlang.term_to_binary(String.duplicate(c.w, 50), [:compressed])
    exec(caf, "CREATE TABLE zipped (v BLOB)", [])
    exec(caf, "INSERT INTO zipped VALUES (?1)", [{:blob, zipped}])
    before = digest(c.root)

    assert {:refused, {:opaque, opaque}} = both(c.move)

    assert Enum.sort(opaque) == [
             {:compressed, caf, "zipped", "v", 1},
             {:undeclared, caf, "extra", "v", 1},
             {:undeclared, db, "extra", "v", 1}
           ]

    assert digest(c.root) == before
  end

  # Random bytes start as a compressed term does once in 65,536: a token's hash that does is
  # decoded, is no term, and passes. A compressed term with no old path in it passes too.
  test "a BLOB that only starts as a compressed term does, or holds no old path, passes", c do
    mcp = Path.join(c.old, "parts/mcp/mcp.db")
    File.mkdir_p!(Path.dirname(mcp))
    exec(mcp, "CREATE TABLE mcp_tokens (hash BLOB)", [])
    hash = <<131, 80>> <> :crypto.strong_rand_bytes(30)
    assert Encoded.decode(:term, hash) == :error
    exec(mcp, "INSERT INTO mcp_tokens VALUES (?1)", [{:blob, hash}])
    zipped = :erlang.term_to_binary(String.duplicate("/elsewhere", 50), [:compressed])
    exec(mcp, "INSERT INTO mcp_tokens VALUES (?1)", [{:blob, zipped}])

    assert {:ok, %{check: :ok}} = HomeMove.plan(c.move)
    assert {:ok, steps} = both(c.move)
    assert {"verify", :passed} in steps
    assert read(c.new, "parts/mcp/mcp.db", "SELECT hash FROM mcp_tokens") == [[hash], [zipped]]
  end

  # A fold its owner reads as nothing kept (`Transcripts.Table.load_fold/1`), with no old path:
  # the check and the rewrite read the same rows, so the rewrite never refuses it after the
  # trees moved; it leaves it as it is.
  test "a fold that does not decode and holds no old path is left as it is", c do
    caf = Path.join(c.old, Places.caf_db())

    with_db(Transcripts.Table.open(caf), fn db ->
      row = %{
        path: "/elsewhere/s1.jsonl",
        fold: Transcripts.Fold.new(),
        rewrites: 0,
        problem: nil
      }

      Transcripts.Table.write(db, "h", [{"a", [{"s1", row}]}], 1)
    end)

    exec(caf, "UPDATE transcripts_sessions SET fold = ?1", [{:blob, "not a term"}])

    assert {:ok, %{check: :ok}} = HomeMove.plan(c.move)
    assert {:ok, steps} = both(c.move)
    assert {"verify", :passed} in steps

    assert read(c.new, Places.caf_db(), "SELECT fold FROM transcripts_sessions") == [
             ["not a term"]
           ]
  end

  test "a file not the framework's is listed and journaled, not refused", c do
    other = Path.join(c.old, "tools/other.db")
    File.mkdir_p!(Path.dirname(other))
    exec(other, "CREATE TABLE t (v BLOB)", [])
    exec(other, "INSERT INTO t VALUES (?1)", [{:blob, :erlang.term_to_binary(c.w)}])

    assert {:ok, %{check: :ok, actions: actions}} = HomeMove.plan(c.move)
    assert {:foreign, other, "t", "v", 1} in actions

    assert {:ok, steps} = both(c.move)
    assert {"verify", :passed} in steps
    moved = Path.join(c.new, "tools/other.db")
    {"rewrite", %{foreign: [{:foreign, ^moved, "t", "v", 1}]}} = List.keyfind(steps, "rewrite", 0)
    {:ok, %{entries: entries}} = Journal.read(Journal.path(c.new))

    assert %{"kind" => "foreign", "path" => ^moved, "table" => "t", "n" => 1} =
             List.last(for %{"kind" => "foreign"} = e <- entries, do: e)

    assert Mix.Tasks.Caf.Move.line({:foreign, moved, "t", "v", 1}) =~ "not the framework's"
  end

  test "Stream's logs are kept as they are, journaled, and the verify allows them", c do
    log = Stream.log(c.old, "s1")
    File.mkdir_p!(Path.dirname(log))
    content = ~s({"cwd":"#{c.w}"}\n)
    File.write!(log, content)

    assert {:ok, %{actions: actions}} = HomeMove.plan(c.move)
    assert {:kept, log} in actions
    refute Enum.any?(actions, &match?({:text, ^log, _}, &1))

    assert {:ok, steps} = both(c.move)
    assert {"verify", :passed} in steps
    moved = Stream.log(c.new, "s1")
    assert File.read!(moved) == content
    {:ok, %{entries: entries}} = Journal.read(Journal.path(c.new))
    assert %{"kind" => "kept", "path" => moved} in Enum.map(entries, &Map.drop(&1, ["step"]))
  end
end
