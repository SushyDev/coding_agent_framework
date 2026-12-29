defmodule CodingAgentFramework.Jobs.DatabaseWhenTest do
  # A database only on a granted host with a server.
  # `CodingAgentFramework.Jobs.DatabaseSetup` says what is real and what a stand-in,
  # and how a test is named.
  use ExUnit.Case, async: true

  import CodingAgentFramework.Jobs.DatabaseSetup

  alias CodingAgentFramework.{Jobs, TestPostgres}
  alias CodingAgentFramework.Jobs.Database

  setup {CodingAgentFramework.Jobs.DatabaseSetup, :database_host}

  # F-713: a database only on a granted host with a server (Clone.tla's shape Hosts).

  # The variables a job reaches its database by, each `-` when it is not set.
  @pg ~w(PGHOST PGPORT PGDATABASE PGUSER CAF_DB_PREFIX)

  defp pg_env(c, id) do
    vars = Enum.map_join(@pg, " ", &"${#{&1}--}")
    ~s(echo "#{vars}" > "#{c.dir}/seen-#{id}")
  end

  test "CloneBeforeStart: a conditional database on a host with a server is cloned as any", c do
    db = Map.put(db(c), :when, :host_has_server)
    assert {:ok, %{exit: 0}} = run(c, "w1", db: db)
    assert seen(c, "w1") == job(c, "w1") <> " one"
    assert {:ok, []} = dropped(c, "w1")

    empty = %{template: [], migrate: [], when: :host_has_server}
    assert {:ok, %{exit: 0}} = run(c, "w2", db: empty, script: pg_env(c, "w2"))
    [_dir, _port, name, _user, prefix] = String.split(seen(c, "w2"), " ")
    assert {name, prefix} == {job(c, "w2"), Database.prefix(c.inst, "w2")}
  end

  test "CloneOnlyWithServer: a conditional database on a host without a server makes no clone and gives no variable",
       c do
    # A host whose server's file is not there, as a pool host without the module's server, and
    # one whose entry names no file.
    for {id, host} <- [{"n1", "no_file"}, {"n2", "bare"}] do
      db = Map.put(db(c), :when, :host_has_server)
      assert {:ok, %{exit: 0}} = run(c, id, host: host, db: db, script: pg_env(c, id))
      assert seen(c, id) == "- - - - -"
      assert {:ok, %{state: "exited", clone: nil}} = Jobs.row(c.jobs, id)
    end

    refute File.exists?(Path.join(c.dir, "migrated"))
    assert templates(c) == []
    assert TestPostgres.databases(c.pg, "caf_#{c.inst}_") == []

    # The same database, not conditional, is refused there, as before.
    assert {:refused, {:db, :no_server}} = run(c, "n3", host: "no_file")
  end

  test "a database's when other than host_has_server is refused bad db before any row", c do
    for {id, w} <- [{"v1", :always}, {"v2", "host_has_server"}, {"v3", nil}] do
      assert {:refused, {:bad, :db}} = run(c, id, db: Map.put(db(c), :when, w))
      assert {:refused, {:no_job, ^id}} = Jobs.row(c.jobs, id)
    end
  end
end
