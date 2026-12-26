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
  alias CodingAgentFramework.HomeMove.{Encoded, Files, Journal}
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

  # Each declared column, written by its owner into `home`, a path under the old home in it.
  # Answers the `{table, column}` each write covers, so the test can compare with the list.
  defp write_all(home, w) do
    caf = Path.join(home, Places.caf_db())

    covered = [
      with_db(Starts.open(caf), fn db ->
        start = %{
          host: "h",
          project: "p",
          name: "m",
          deadline: 1,
          start: %{cwd: w, argv: [~c"#{w}/bin"]}
        }

        Starts.update(db, Starts.waiting(db, start).id, status: "refused")
        {"main_starts", "start"}
      end),
      with_db(Delegates.Table.open(caf), fn db ->
        id = Delegates.Table.waiting(db, delegate(%{cwd: w}))
        Delegates.Table.update(db, id, status: "finished")
        # A finished delegate's place (F-834): an offset into its transcript, and its seam.
        place = %{Transcripts.Fold.place("m") | seen: ["#{w}/x"]}
        place = Map.put(place, :read, %{offset: 200, seam: "#{w}\"}\n"})
        Delegates.Table.update(db, id, place: Transcripts.Fold.place_binary(place))
        [{"delegates", "start"}, {"delegates", "place"}]
      end),
      with_db(Handover.Table.open(caf), fn db ->
        row = %{agent: "m", state: :failed, attempt: 1, act: 3, since: 1, target: %{}}
        Handover.Table.save(db, "h", [Map.merge(row, %{reason: {:copy, w}, passed: false})], [])
        {"handover_rows", "data"}
      end),
      (
        at = %{db: caf, host: "h"}
        {:ok, %{rev: rev}} = Accounts.Declared.start(at, %{}, %{}, 1)
        waits = [{:waits_for_start, [{"idleCompaction", {:symlink, Path.join(w, "s.json")}}]}]
        row = %{account: "a", started_at: 1, rev: rev, answers: waits, live: %{}, judged_at: 1}
        {:ok, ["m"]} = Settings.Table.put(at, rev, ["m"], %{"m" => row})
        {"settings_answers", "answers"}
      ),
      with_db(Stream.Table.open(caf), fn db ->
        fold = %{Stream.Fold.new() | last_result: %{"cwd" => w}}
        Stream.Table.write(db, "h", [{"s1", %{socket: "s1", transcript: w, fold: fold}}], nil)
        {"stream_delegates", "fold"}
      end),
      with_db(Transcripts.Table.open(caf), fn db ->
        fold = %{Transcripts.Fold.new() | offset: 100, seam: "{}\n"}
        row = %{path: "#{w}/s1.jsonl", fold: fold, rewrites: 0, problem: nil}
        Transcripts.Table.write(db, "h", [{"a", [{"s1", row}]}], 1)
        {"transcripts_sessions", "fold"}
      end),
      with_db(Mailbox.Table.open(caf), fn db ->
        for {uuid, status, from_byte} <- [{"u1", "sending", 812}, {"u2", "delivered", 500}] do
          id = Mailbox.Table.store(db, %{from: "a", to: "b", text: w, uuid: uuid, kind: "msg"})
          Mailbox.Table.update(db, id, status: status, from_byte: from_byte)
        end

        {"messages", "from_byte"}
      end),
      part(home, :jobs, &Jobs.open/1, fn db ->
        job = %{id: "j1", host: "h", project: "p", name: "j", state: "exited"}
        Jobs.put(db, Map.put(job, :record, Jobs.record_text(%{paths: [w]})))
        {"jobs", "record"}
      end),
      part(home, :runs, &Runs.open/1, fn db ->
        run = %{id: "r1", first_at: 1, deadline_at: 2, state: "ended", safe: 1, reruns: 0}
        Runs.put(db, Map.merge(run, %{told: 1, spec: Runs.spec_text(%{worktree: w})}))
        {"runs", "spec"}
      end),
      part(home, :services, &Services.open/1, fn db ->
        Services.put(db, %{
          name: "web",
          host: "h",
          project: "p",
          copy: "c",
          worktree: w,
          argv: ["#{w}/run"],
          env: [{"HOME", w}],
          prepare: ["#{w}/prepare"],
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

  defp part(home, name, open, fun) do
    File.mkdir_p!(Path.join(home, Places.part(name)))
    with_db(open.(Path.join(home, Places.db(name))), fun)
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
