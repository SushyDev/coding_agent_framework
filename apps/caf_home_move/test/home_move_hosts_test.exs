defmodule CodingAgentFramework.HomeMoveHostsTest do
  # Whose rows the home move reads (F-979): several hosts share one store, and one host's home
  # moves. The rewrite's half, with each owner's own writer, is in `home_move_encoded_test.exs`.
  use ExUnit.Case, async: true

  alias CodingAgentFramework.{Delegates, HomeMove, Sessions, Store}
  alias CodingAgentFramework.HomeMove.{Drain, Encoded}
  alias CodingAgentFramework.Jobs.Table, as: Jobs
  alias CodingAgentFramework.Mains.Starts
  alias CodingAgentFramework.Services.Table, as: Services
  alias CodingAgentFramework.Store.Places

  import CodingAgentFramework.TestHost, only: [program!: 1, disk_dir: 0]

  setup do
    home = Path.join(disk_dir(), "home")
    File.mkdir_p!(home)
    with_db(home, Places.caf_db(), &Sessions.Table.open/1, fn _ -> :ok end)
    {out, 0} = System.cmd(program!(:ps), ["-o", "lstart=", "-p", System.pid()], env: utc())
    %{home: home, ps: program!(:ps), pid: String.to_integer(System.pid()), started: out}
  end

  defp utc, do: [{"LC_ALL", "C"}, {"TZ", "UTC"}]

  defp with_db(home, file, open, fun) do
    path = Path.join(home, file)
    File.mkdir_p!(Path.dirname(path))
    {:ok, db} = open.(path)

    try do
      fun.(db)
    after
      Store.let_go(db)
    end
  end

  # An agent of `host` that runs, as this test's own process, and has a move not ended.
  defp agent(c, host) do
    with_db(c.home, Places.caf_db(), &Sessions.Table.open/1, fn db ->
      start = %{host: host, name: "a-#{host}", project: "p", socket: "s"}
      id = Sessions.Table.starting(db, start)
      Store.update(db, "agents", id, pid: c.pid, proc_start: c.started, move: "draining")
    end)
  end

  # A main's start and a delegate's, neither settled.
  defp starts(c, host) do
    with_db(c.home, Places.caf_db(), &Starts.open/1, fn db ->
      start = %{host: host, project: "p", name: "m-#{host}", deadline: 1, start: %{}}
      Starts.waiting(db, start)
    end)

    delegate(c, host)
  end

  defp delegate(c, host) do
    with_db(c.home, Places.caf_db(), &Delegates.Table.open/1, fn db ->
      row = %{host: host, name: "d-#{host}", branch: "b", model: "m", brief_uuid: "u"}
      Delegates.Table.waiting(db, Map.merge(row, %{deadline: 1, start: %{}}))
    end)
  end

  defp service(c, host) do
    with_db(c.home, Places.db(:services), &Services.open/1, fn db ->
      row = %{name: "web-#{host}", host: host, project: "p", copy: "c", worktree: "/w"}
      row = Map.merge(row, %{argv: [], env: [], keep: false, restarts: 0, opens: 0})
      Services.put(db, Map.merge(row, %{state: "running", pid: c.pid, started: c.started}))
    end)
  end

  defp running(c, host) do
    case Drain.check(c.home, c.ps, host) do
      :ok -> []
      {:refused, {:not_drained, running}} -> Enum.map(running, &named/1)
    end
  end

  defp named({:start, kind, _id, name, _status}), do: {kind, name}
  defp named({kind, name, _}), do: {kind, name}
  defp named({:job, id, _, _}), do: {:job, id}

  test "the drain waits for its own host's agents, moves, starts and services alone", c do
    for host <- ["laptop", "other"] do
      agent(c, host)
      starts(c, host)
      service(c, host)
    end

    for host <- ["laptop", "other"] do
      assert Enum.sort(running(c, host)) ==
               Enum.sort(
                 agent: "a-#{host}",
                 move: "a-#{host}",
                 main: "m-#{host}",
                 delegate: "d-#{host}",
                 service: "web-#{host}"
               )
    end
  end

  test "a home where only another host's agents run is drained", c do
    agent(c, "other")
    starts(c, "other")
    service(c, "other")

    with_db(c.home, Places.caf_db(), &Sessions.Table.open/1, fn db ->
      Sessions.Table.starting(db, %{host: "laptop", name: "a", project: "p", socket: "s"})
    end)

    assert Drain.check(c.home, c.ps, "laptop") == :ok
  end

  # A job is this home's own work wherever it runs: its sync and its fetch are programs of this
  # machine, in a worktree of this home.
  test "the drain waits for an open job on any host", c do
    with_db(c.home, Places.db(:jobs), &Jobs.open/1, fn db ->
      for host <- ["laptop", "other"] do
        Jobs.put(db, %{id: host, host: host, project: "p", name: "j", state: "running"})
      end
    end)

    assert running(c, "laptop") == [job: "laptop", job: "other"]
  end

  test "a name no row has is refused, with the hosts found, whichever table has rows", c do
    assert Drain.check(c.home, c.ps, "lap") == :ok

    delegate(c, "laptop")
    refused = {:refused, {:not_a_host, "lap", ["laptop"]}}
    assert Drain.check(c.home, c.ps, "lap") == refused

    agent(c, "other")
    refused = {:refused, {:not_a_host, "lap", ["laptop", "other"]}}
    assert Drain.check(c.home, c.ps, "lap") == refused

    assert [line] = Mix.Tasks.Caf.Move.not_drained(refused)
    assert line =~ "--host"
    assert line =~ "laptop, other"
  end

  test "a move names its host" do
    fields = [home: {"/a", "/b"}, trees: [], renames: [], user: "caf", group: "caf"]
    programs = Map.new(~w(git id ps chown sync cp find stat)a, &{&1, "/p"})
    fields = [programs: programs] ++ fields

    assert HomeMove.new(fields) == {:refused, {:missing, :host}}
    assert HomeMove.new([host: ""] ++ fields) == {:refused, {:bad_host, ""}}
    assert HomeMove.new([host: :laptop] ++ fields) == {:refused, {:bad_host, :laptop}}
  end

  # A new table with a `host` column is a decision: whose row it is, or where its work runs. It
  # reads the sources, as no one test opens every part's file.
  test "each table with a host column is in one of the two lists, and no other is" do
    lib = Path.expand("../../*/lib/**/*.ex", __DIR__)
    found = for path <- Path.wildcard(lib), table <- hosted(File.read!(path)), do: {table, path}
    tables = found |> Enum.map(&elem(&1, 0)) |> Enum.uniq() |> Enum.sort()

    unnamed = for {nil, path} <- found, do: path
    assert unnamed == [], "a `host` column whose table this test cannot tell"

    # `Delegates.Table.rebuild/1` makes this one and renames it in the same transaction.
    assert tables -- ["delegates_f129"] == Enum.sort(Encoded.whose() ++ Encoded.elsewhere())
  end

  test "the scan names the table of a host column in each form the sources write one" do
    # In a table's body, also after a table with none, and through an attribute.
    one = "CREATE TABLE IF NOT EXISTS one (id INTEGER CHECK (id = 1), host TEXT NOT NULL);"
    assert hosted("CREATE TABLE a (id INTEGER)" <> one) == ["one"]
    create = ~s|@create """\n(id INTEGER, host TEXT)\n"""\n|
    assert hosted(create <> ~S|"CREATE TABLE two #{@create};"|) == ["two"]

    # In a list of the columns a later build added.
    added = ~s|@added ["x TEXT", "host TEXT"]\n|
    assert hosted(added <> "Store.open(path, @schema, added: [three: @added])") == ["three"]
    lists = ~s|@added_to [three: @added, other: ["x TEXT"]]|
    assert hosted(added <> lists) == ["three"]
    assert hosted(~s|@added [four: ["x TEXT", "host TEXT"]]|) == ["four"]

    # A form it does not know is told, not passed over; a doctest's table is no part's.
    assert hosted("CREATE TABLE a (id INTEGER); ALTER TABLE a ADD COLUMN host TEXT") == [nil]
    assert hosted(added) == [nil]
    assert hosted("CREATE TABLE a (id INTEGER, ghost TEXT);\n   iex> " <> one) == []
  end

  # The tables of `source` that have a `host` column, nil for a column whose table is not told.
  defp hosted(source) do
    source = Regex.replace(~r/^\s*(iex|\.\.\.)>.*$/m, source, "")

    source =
      Regex.scan(~r/@(\w+) """\n(.*?)"""/s, source)
      |> Enum.filter(fn [_, name, _] -> String.contains?(source, "\#{@#{name}}") end)
      |> Enum.reduce(source, fn [whole, name, body], source ->
        source |> String.replace(whole, "") |> String.replace("\#{@#{name}}", body)
      end)

    for [{at, _}] <- Regex.scan(~r/\bhost TEXT/, source, return: :index) do
      before = binary_part(source, 0, at)
      body_of(before) || added_to(before, source)
    end
  end

  # The last table made in `before` whose body is still open at its end.
  defp body_of(before) do
    case List.last(Regex.split(~r/CREATE TABLE (IF NOT EXISTS )?(?=\w)/, before)) do
      ^before ->
        nil

      rest ->
        [name, body] = Regex.run(~r/\A(\w+)(.*)\z/s, rest, capture: :all_but_first)
        count = &length(String.split(body, &1))
        if count.("(") > count.(")"), do: name
    end
  end

  # The table of a column in a list of added ones, `[table: ["host TEXT"]]` or `@added`.
  defp added_to(before, source) do
    with true <- String.ends_with?(before, "\""),
         [_, name] <-
           Regex.run(~r/(\w+): \[[^\[\]]*\z/, before) ||
             Regex.run(~r/\[(\w+): @added[,\]]/, source) do
      name
    else
      _ -> nil
    end
  end
end
