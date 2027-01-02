defmodule CodingAgentFramework.StreamTableTest do
  @moduledoc """
  A stored fold an earlier or later build wrote loads without dropping what it can keep
  (`docs/design.md`, "State that never lags or lies", rule 4): the bytes are rewritten in place
  of a row's fold, then the row is read as the reader and as the writer see it.
  """
  use ExUnit.Case, async: true

  alias CodingAgentFramework.Stream.{Fold, Table}
  alias CodingAgentFramework.{Reader, Store, TestHost}
  alias Exqlite.Sqlite3

  @host "laptop"

  setup do
    {:ok, db} = Table.open(Path.join(TestHost.test_dir(), "stream.db"))

    fold = %{
      Fold.new()
      | offset: 42,
        session_id: "s1",
        resumes: 2,
        ending: true,
        messages: %{"u1" => %{state: :delivered, at: 0, result: nil, exited: false}}
    }

    delegate = %{socket: "/tmp/s", transcript: "/tmp/t.jsonl", fold: fold}
    [_id] = Table.write(db, @host, [{"s1", delegate}], 1_000)
    %{db: db, fold: fold}
  end

  # What `Stream` never does: puts other bytes where a fold was.
  defp rewrite(db, bytes) do
    {:ok, stmt} = Sqlite3.prepare(db, "UPDATE stream_delegates SET fold = ?1")
    :ok = Sqlite3.bind(stmt, [{:blob, bytes}])
    :done = Sqlite3.step(db, stmt)
    :ok = Sqlite3.release(db, stmt)
  end

  defp row(db) do
    {:ok, %{rows: [row]}} = Table.rows(db, @host)
    row
  end

  defp writers_fold(db), do: Table.delegates(db, @host)["s1"].fold

  # The `Tracker`'s source is made from `meta/0` (F-120's new-2): the same rows as `rows/2`.
  test "the source the metadata makes reads the rows as rows/2 does", %{db: db} do
    meta = Table.meta()

    assert {:ok, %{read_at: 1_000, rows: rows}} =
             Reader.source_read(meta, db, [host: @host], :all)

    assert rows == [row(db)]
    [%{id: id}] = rows
    assert {:ok, %{rows: [_]}} = Reader.source_read(meta, db, [host: @host], [id])
    assert Reader.source_read(meta, db, [host: "other"], [id]) == :unread

    assert %{topic: "stream:laptop", scope: {@host, "stream"}} =
             Reader.describe(meta, host: @host)
  end

  test "a fold as the writer wrote it loads whole, with no problem", %{db: db, fold: fold} do
    assert %{offset: 42, ending: true, load_problems: []} = row(db)
    assert writers_fold(db) == fold
  end

  test "a fold lacking a field loads with its default and keeps the rest", %{db: db, fold: fold} do
    rewrite(db, :erlang.term_to_binary(Map.delete(fold, :ending)))

    assert %{offset: 42, ending: false, resumes: 2, load_problems: []} = row(db)
    assert %{offset: 42, ending: false, session_id: "s1"} = writers_fold(db)
    assert %{"u1" => %{state: :delivered}} = writers_fold(db).messages
  end

  # F-893: a row a release before `retrying` stored, then followed on by this one.
  test "a fold stored before the retry fields loads whole, and its progress is its offset",
       %{db: db, fold: fold} do
    rewrite(db, :erlang.term_to_binary(Map.drop(fold, [:retrying, :retry_bytes])))

    assert %{offset: 42, retrying: nil, retry_bytes: 0, load_problems: []} = row(db)
    assert writers_fold(db) == fold
    assert Fold.progress(writers_fold(db)) == 42
    line = ~s({"type":"system","subtype":"api_retry","attempt":1}\n)
    assert %{retrying: %{attempt: 1}} = later = Fold.take(writers_fold(db), line)
    assert {later.offset, Fold.progress(later)} == {42 + byte_size(line), 42}
  end

  # F-884: the file a release before `compacting` made, then written by this one.
  test "a file with no compacting column opens, reads none, and takes one", ctx do
    path = Path.join(TestHost.test_dir(), "older.db")
    {:ok, old} = Table.open(path)
    delegate = %{socket: "/tmp/s", transcript: "/tmp/t.jsonl", fold: ctx.fold}
    [_id] = Table.write(old, @host, [{"s1", delegate}], 1_000)
    rewrite(old, :erlang.term_to_binary(Map.delete(ctx.fold, :compacting)))
    :ok = Sqlite3.execute(old, "ALTER TABLE stream_delegates DROP COLUMN compacting")
    Sqlite3.close(old)
    {:ok, db} = Table.open(path)
    assert %{compacting: nil, load_problems: []} = row(db)
    assert Table.compacting(db, @host, "s1") == nil

    running = %{state: :running, since: 5, why: nil}

    delegate = %{
      Table.delegates(db, @host)["s1"]
      | fold: %{writers_fold(db) | compacting: running}
    }

    Table.write(db, @host, [{"s1", delegate}], 2_000)
    assert row(db).compacting == running

    assert JSON.decode!(Table.compacting(db, @host, "s1")) ==
             %{"state" => "running", "since" => 5, "why" => nil}

    assert Table.compacting(db, @host, "s2") == nil
  end

  # F-893: a row a release before `start_errors` stored, then an init this one reads.
  test "a fold stored before the start's errors loads whole, with none", %{db: db, fold: fold} do
    rewrite(db, :erlang.term_to_binary(Map.delete(fold, :start_errors)))

    assert %{offset: 42, start_errors: [], load_problems: []} = row(db)
    assert writers_fold(db) == fold
    servers = [%{"name" => "tools", "status" => "failed"}]
    init = %{"type" => "system", "subtype" => "init", "session_id" => "s1"}
    later = Fold.event(writers_fold(db), Map.put(init, "mcp_servers", servers))
    assert later.start_errors == [%{kind: "mcp", name: "tools", reason: "failed"}]
  end

  # F-978: a row of a later build keeps its offset and messages here, whatever it names anew.
  test "a fold with names this VM never saw keeps its offset, messages and requests", ctx do
    {bytes, name} = TestHost.unseen(Map.put(ctx.fold, :later, %{later: 1}), :later)
    rewrite(ctx.db, bytes)
    assert %{offset: 42, load_problems: [{:unknown_fields, [field]}]} = row(ctx.db)
    assert Atom.to_string(field) == name
    assert writers_fold(ctx.db) == ctx.fold

    fold = ctx.fold
    {bytes, name} = TestHost.unseen(put_in(fold.messages["u1"].state, :later), :later)
    rewrite(ctx.db, bytes)
    assert %{offset: 42, load_problems: []} = row(ctx.db)
    fold = %{writers_fold(ctx.db) | ending: false}
    state = fold.messages["u1"].state
    assert Atom.to_string(state) == name

    refused = {:refused, {:message_state, "u1", state}}
    assert Fold.check(fold, {:message, "u2", "hi"}) == refused
    assert Fold.check(fold, {:end_session, "e1"}) == refused
    assert Fold.check(fold, {:message, "u1", "hi"}) == {:refused, :duplicate_uuid}
  end

  # F-974: gone back to, a release from before the field must still know every name in the row.
  test "a fold is stored with its cuts only once a place in the log was lost", ctx do
    stored = fn ->
      [%{fold: bytes}] = Store.select(ctx.db, "stream_delegates", [:fold], "id > ?1", [0])
      :erlang.binary_to_term(bytes)
    end

    refute is_map_key(stored.(), :cuts)
    assert row(ctx.db).cuts == %{count: 0, offset: nil, open: false}

    lost = Fold.place_gone(ctx.fold)
    delegate = %{socket: "/tmp/s", transcript: "/tmp/t.jsonl", fold: lost}
    [_id] = Table.write(ctx.db, @host, [{"s1", delegate}], 2_000)
    assert stored.().cuts == %{count: 1, offset: 42, open: true}
    assert writers_fold(ctx.db) == lost
  end

  # F-893: a session whose init an earlier release read never reads as one with its hooks off.
  test "a fold stored after its init without the hook's field stays not known", %{db: db} do
    old = Map.drop(%{Fold.new() | session_id: "s1"}, [:start_hook, :first_init])
    rewrite(db, :erlang.term_to_binary(old))

    assert %{start_hook: nil, first_init: nil, load_problems: []} = row(db)
    init = %{"type" => "system", "subtype" => "init", "session_id" => "s1"}
    assert %{start_hook: nil, first_init: nil} = Fold.event(writers_fold(db), init)
  end

  test "a message an earlier build stored takes its result from the last one", %{db: db} do
    old = %{
      Fold.new()
      | messages: %{"u1" => %{state: :delivered, at: 0}, "u2" => %{state: :delivered, at: 0}},
        last_result: %{
          text: "ok",
          subtype: "success",
          is_error: false,
          user_message_uuids: ["u1"]
        }
    }

    rewrite(db, :erlang.term_to_binary(old))

    assert %{load_problems: []} = row(db)

    kept = Map.delete(old.last_result, :user_message_uuids)

    assert Fold.outcome(writers_fold(db), "u1") ==
             {:result, Map.merge(kept, %{error: nil, began: nil})}

    assert %{result: nil, exited: false} = writers_fold(db).messages["u2"]
  end

  # F-857: the writer may start again between a turn's failed line and its result. The line's
  # error is part of the stored fold, so the result still reads as a lost login.
  test "a stored fold keeps the turn's error until its result", %{db: db} do
    line = %{"type" => "assistant", "error" => "authentication_failed"}
    rewrite(db, :erlang.term_to_binary(Fold.event(Fold.new(), line)))

    assert %{load_problems: []} = row(db)
    text = "Login expired · Please run /login"
    ended = Fold.event(writers_fold(db), %{"type" => "result", "result" => text})
    assert Fold.logged_out(ended.last_result) == :expired
    assert ended.error == nil
  end

  test "a fold with an extra field loses it and names it", %{db: db, fold: fold} do
    rewrite(db, :erlang.term_to_binary(Map.put(fold, :extra_field, 1)))

    assert %{offset: 42, ending: true, load_problems: [{:unknown_fields, [:extra_field]}]} =
             row = row(db)

    refute Map.has_key?(row, :extra_field)
    assert writers_fold(db) == fold
  end

  test "a fold lacking one field and holding another is both", %{db: db, fold: fold} do
    rewrite(db, :erlang.term_to_binary(fold |> Map.delete(:ending) |> Map.put(:extra_field, 1)))

    assert %{offset: 42, ending: false, load_problems: [{:unknown_fields, [:extra_field]}]} =
             row(db)
  end

  # F-978: it was read as a new fold, offset 0 and no messages.
  test "bytes that are no term, or no map, are an unreadable row, never a new fold", %{db: db} do
    %{id: id, unreadable: false} = row(db)

    for {bytes, problem} <- [
          {"not a term", :unreadable},
          {:erlang.term_to_binary([1, 2]), :not_a_map}
        ] do
      rewrite(db, bytes)
      assert Table.rows(db, @host) == {:ok, %{read_at: 1_000, rows: [], unreadable: ["s1"]}}
      assert Table.delegates(db, @host) == %{"s1" => :unreadable}
      assert %{unreadable: true, load_problems: [^problem]} = Table.get(db, @host, "s1")
      # What the `Tracker`'s source reads.
      assert [%{session: "s1", unreadable: true}] = Table.rows_by_id(db, @host, [id])
    end
  end

  test "rows_by_id answers the same problems as rows", %{db: db, fold: fold} do
    rewrite(db, :erlang.term_to_binary(Map.put(fold, :extra_field, 1)))

    %{id: id} = row(db)

    assert [%{id: ^id, offset: 42, load_problems: [{:unknown_fields, [:extra_field]}]}] =
             Table.rows_by_id(db, @host, [id])
  end
end
