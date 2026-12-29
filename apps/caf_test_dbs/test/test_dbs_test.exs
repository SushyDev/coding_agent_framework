defmodule CodingAgentFramework.TestDbsTest do
  # An agent's own test databases (F-699) on a PostgreSQL server of this test's own
  # (TestPostgres). Each test is named for the rule it checks.
  use ExUnit.Case, async: true

  doctest CodingAgentFramework.TestDbs
  doctest CodingAgentFramework.TestDbs.Projects

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{TestDbs, TestPostgres}

  @inst "0a1b2c3d"

  setup do
    pg = TestPostgres.start(Path.join(test_dir(), "pg"))

    {:ok, t} =
      TestDbs.new(
        host: host(),
        socket: pg.run,
        port: pg.port,
        psql: program!(:psql),
        instance: @inst,
        timeout: scaled(30_000)
      )

    %{pg: pg, t: t, own: TestDbs.prefix(@inst, "app-fix"), other: TestDbs.prefix(@inst, "app-b")}
  end

  defp create(pg, name), do: {:ok, _} = TestPostgres.query(pg, ~s(CREATE DATABASE "#{name}"))

  defp table?(pg, db) do
    {:ok, out} =
      TestPostgres.query(pg, "SELECT count(*) FROM pg_tables WHERE tablename = 'one'", db)

    String.trim(out) == "1"
  end

  test "an own database is dropped and made again empty", %{pg: pg, t: t, own: own} do
    name = own <> "app_test"
    create(pg, name)
    {:ok, _} = TestPostgres.query(pg, "CREATE TABLE one (n int)", name)
    assert table?(pg, name)

    assert TestDbs.reset(t, "app-fix", name) == {:ok, %{prefix: own, reset: [name]}}
    refute table?(pg, name)
  end

  test "all_own resets each own database and no other", %{pg: pg, t: t, own: own, other: other} do
    mine = [own <> "app_test1", own <> "app_test2"]
    theirs = other <> "app_test1"
    for n <- [theirs | mine], do: create(pg, n)
    {:ok, _} = TestPostgres.query(pg, "CREATE TABLE one (n int)", theirs)

    assert TestDbs.reset(t, "app-fix", :all_own) == {:ok, %{prefix: own, reset: mine}}
    assert table?(pg, theirs)
  end

  test "another agent's prefix and a name of no prefix are refused", %{pg: pg, t: t, other: other} do
    theirs = other <> "app_test"
    create(pg, theirs)
    {:ok, _} = TestPostgres.query(pg, "CREATE TABLE one (n int)", theirs)

    assert TestDbs.reset(t, "app-fix", theirs) == {:refused, {:not_own, theirs}}
    assert TestDbs.reset(t, "app-fix", "postgres") == {:refused, {:not_own, "postgres"}}
    assert table?(pg, theirs)
  end

  test "a role command cannot be expressed", %{pg: pg, t: t, own: own} do
    me = System.get_env("USER") || "x"
    sneak = ~s(#{own}x"; ALTER ROLE "#{me}" NOSUPERUSER; --)

    assert TestDbs.reset(t, "app-fix", sneak) == {:refused, {:not_own, sneak}}
    assert TestDbs.reset(t, "app-fix", own <> "a b") == {:refused, {:not_own, own <> "a b"}}
    assert TestDbs.reset(t, "app-fix", own) == {:refused, {:not_own, own}}
    long = own <> String.duplicate("a", 41)
    assert TestDbs.reset(t, "app-fix", long) == {:refused, {:not_own, long}}

    {:ok, out} =
      TestPostgres.query(pg, "SELECT rolsuper FROM pg_roles WHERE rolname = current_user")

    assert String.trim(out) == "t"
  end

  test "an own name the server does not have is refused", %{t: t, own: own} do
    assert TestDbs.reset(t, "app-fix", own <> "none") == {:refused, {:no_database, own <> "none"}}
  end

  test "a database another session is on is refused and kept", %{pg: pg, t: t, own: own} do
    name = own <> "app_test"
    create(pg, name)
    {:ok, _} = TestPostgres.query(pg, "CREATE TABLE one (n int)", name)

    # A session that holds the database while the reset runs; the server's stop at the exit ends it.
    psql = program!(:psql)
    args = ["-X", "-q", "-h", pg.run, "-p", pg.port, "-d", name, "-c", "SELECT pg_sleep(60)"]
    Port.open({:spawn_executable, psql}, [:binary, :stderr_to_stdout, args: args])

    sql = "SELECT count(*) FROM pg_stat_activity WHERE datname = '#{name}'"

    {:ok, _} = await(fn -> TestPostgres.query(pg, sql) end, &(&1 == "1\n"), scaled(10_000))

    assert TestDbs.reset(t, "app-fix", name) == {:refused, {:in_use, 1}}
    assert table?(pg, name)
  end

  test "an instance's options are checked" do
    assert TestDbs.new(
             host: host(),
             socket: "/s",
             port: "1",
             psql: "/p",
             instance: "x",
             timeout: 1
           ) ==
             {:refused, {:bad, :instance}}
  end
end
