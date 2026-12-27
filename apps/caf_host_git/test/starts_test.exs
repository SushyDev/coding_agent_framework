defmodule CodingAgentFramework.HostGit.StartsTest do
  # Each test is named for the HostGit.tla invariant, or the rule of its header, that it checks.
  use ExUnit.Case, async: true

  doctest CodingAgentFramework.HostGit.Starts

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.HostGit.Starts
  alias CodingAgentFramework.Store

  setup do
    path = Path.join(test_dir(), "starts.db")
    {:ok, db} = Starts.open(path)
    %{db: db, path: path}
  end

  defp commit(letter), do: String.duplicate(letter, 40)

  defp ask(db, fields \\ %{}) do
    given = %{project: "p", agent: "p-one", branch: "fix/1", host: "box", base: commit("a")}
    Starts.ask(db, Map.merge(given, fields))
  end

  # `told/3` writes in its caller's transaction.
  defp tell(db, id, commit), do: Store.transaction(db, fn -> Starts.told(db, id, commit) end)

  defp ended(db, id, commit) do
    {:ok, _} = tell(db, id, commit)
    {:ok, _} = Starts.fetched(db, id, commit)
  end

  test "OneHolder: two starts of one branch on two hosts, and the second is refused by name", c do
    assert {:ok, %{id: id, holds: true, ended: nil, got: nil}} = ask(c.db)

    assert {:refused, {:held, %{id: ^id, host: "box", agent: "p-one"}}} =
             ask(c.db, %{host: "laptop", agent: "p-two"})

    # Another branch, and the same name in another project, are free.
    assert {:ok, _} = ask(c.db, %{branch: "fix/2"})
    assert {:ok, _} = ask(c.db, %{project: "q"})
    assert %{id: ^id} = Starts.holder(c.db, "p", "fix/1")
  end

  test "OneHolder: of many starts asked at once over connections of their own, one holds", c do
    asked =
      1..8
      |> Task.async_stream(
        fn n ->
          {:ok, db} = Starts.open(c.path)
          ask(db, %{agent: "p-#{n}", host: "host#{n}"})
        end,
        max_concurrency: 8,
        timeout: scaled(20_000)
      )
      |> Enum.map(fn {:ok, answer} -> answer end)

    assert [{:ok, %{id: id}}] = Enum.filter(asked, &match?({:ok, _}, &1))
    assert 7 == Enum.count(asked, &match?({:refused, {:held, %{id: ^id}}}, &1))
  end

  test "rule 5: a branch is released only once the end was told and its commit is here", c do
    {:ok, %{id: id}} = ask(c.db)
    assert {:refused, :not_told} = Starts.release(c.db, id)
    # The commits may come before the report, or after it.
    assert {:ok, _} = Starts.fetched(c.db, id, commit("b"))
    assert {:refused, :not_told} = Starts.release(c.db, id)
    assert {:ok, _} = tell(c.db, id, commit("c"))
    {told, fetched} = {commit("c"), commit("b")}
    assert {:refused, {:moved, %{told: ^told, fetched: ^fetched}}} = Starts.release(c.db, id)
    assert {:ok, _} = Starts.fetched(c.db, id, commit("c"))
    assert {:ok, %{holds: false}} = Starts.release(c.db, id)
    assert {:refused, :not_held} = Starts.release(c.db, id)
    assert {:ok, %{id: next}} = ask(c.db, %{base: commit("c"), host: "laptop"})
    assert next > id
  end

  test "an end is told once: the same word again is well, another commit is refused", c do
    {:ok, %{id: id}} = ask(c.db)
    first = commit("b")
    assert {:ok, %{ended: ^first}} = tell(c.db, id, first)
    assert {:ok, %{ended: ^first}} = tell(c.db, id, first)
    assert {:refused, {:told, ^first}} = tell(c.db, id, commit("c"))
    assert {:refused, {:no_start, 99}} = tell(c.db, 99, first)
    assert {:refused, {:bad, :commit}} = Starts.fetched(c.db, id, "HEAD")
  end

  test "an end is told in one commit with the caller's other write, and undone with it", c do
    {:ok, %{id: id}} = ask(c.db)
    first = commit("b")
    Store.query(c.db, "CREATE TABLE cursors (at INTEGER)", [])
    # A connection of its own sees only what was committed.
    {:ok, other} = Starts.open(c.path)

    kept = fn ->
      {Starts.get(other, id).ended, Store.query(other, "SELECT at FROM cursors", [])}
    end

    tell = fn at, last ->
      Store.transaction(c.db, fn ->
        Store.query(c.db, "INSERT INTO cursors VALUES (?1)", [at])
        assert {:ok, %{ended: ^first}} = Starts.told(c.db, id, first)
        assert {nil, []} = kept.()
        last.()
      end)
    end

    assert_raise RuntimeError, "cut", fn -> tell.(1, fn -> raise "cut" end) end
    assert {nil, []} = kept.()
    assert %{ended: nil} = Starts.get(c.db, id)

    assert :ok = tell.(2, fn -> :ok end)
    assert {^first, [[2]]} = kept.()
  end

  test "LandedWhole: what the end named must be here, and a lost commit says so", c do
    {:ok, %{id: id}} = ask(c.db)
    told = commit("b")
    assert {:refused, :not_told} = Starts.land(c.db, id)
    {:ok, _} = tell(c.db, id, told)
    assert {:refused, {:not_fetched, ^told}} = Starts.land(c.db, id)
    {:ok, _} = Starts.fetched(c.db, id, :lost)
    assert {:refused, {:lost, ^told}} = Starts.land(c.db, id)
    {:ok, _} = Starts.fetched(c.db, id, told)
    assert {:ok, %{landing: true, ended: ^told}} = Starts.land(c.db, id)
    assert {:ok, %{landed: true, landing: false, holds: false}} = Starts.landed(c.db, id)
    assert {:ok, _} = Starts.landed(c.db, id)
    assert {:refused, :landed} = Starts.land(c.db, id)
  end

  test "LandsInOrder: a start that a later one took over lands only once that is given up", c do
    {:ok, %{id: first}} = ask(c.db)
    ended(c.db, first, commit("b"))
    {:ok, _} = Starts.release(c.db, first)
    {:ok, %{id: second}} = ask(c.db, %{base: commit("b"), host: "laptop"})
    assert {:refused, {:later, [^second]}} = Starts.land(c.db, first)

    # Also after the later one was released.
    ended(c.db, second, commit("c"))
    {:ok, _} = Starts.release(c.db, second)
    {:ok, %{id: third}} = ask(c.db, %{base: commit("c")})
    assert {:refused, {:later, [^second, ^third]}} = Starts.land(c.db, first)
    {:ok, _} = Starts.give_up(c.db, third)
    assert {:refused, {:later, [^second]}} = Starts.land(c.db, first)
    assert {:ok, %{id: ^second}} = Starts.land(c.db, second)
  end

  test "LandsInOrder: the older start lands once each later one was given up", c do
    {:ok, %{id: first}} = ask(c.db)
    ended(c.db, first, commit("b"))
    {:ok, _} = Starts.release(c.db, first)
    {:ok, %{id: second}} = ask(c.db, %{host: "laptop"})
    {:ok, %{holds: false}} = Starts.give_up(c.db, second)
    assert {:ok, %{holds: true}} = Starts.land(c.db, first)
    # No start is asked in the middle of a merge, though the branch had been released.
    assert {:refused, {:held, %{id: ^first, landing: true}}} = ask(c.db)
    assert {:ok, _} = Starts.landed(c.db, first)
    assert {:ok, _} = ask(c.db)
  end

  test "a landing cut by a restart is listed, and only the one who landed ends it", c do
    {:ok, %{id: id}} = ask(c.db)
    ended(c.db, id, commit("b"))
    assert {:refused, :not_landing} = Starts.landed(c.db, id)
    assert {:refused, :not_landing} = Starts.not_landed(c.db, id)
    assert [] = Starts.landing(c.db)
    {:ok, _} = Starts.land(c.db, id)

    # A connection of its own, as after a restart.
    {:ok, db} = Starts.open(c.path)
    assert [%{id: ^id}] = Starts.landing(db)
    assert {:refused, {:landing, ^id}} = Starts.release(db, id)
    assert {:refused, {:landing, ^id}} = Starts.land(db, id)
    assert {:ok, %{landing: false, holds: true}} = Starts.not_landed(db, id)
    assert [] = Starts.landing(db)
    assert {:ok, %{holds: false}} = Starts.release(db, id)
  end

  test "rule 4: a start that was given up frees the branch, and its late work never lands", c do
    {:ok, %{id: first}} = ask(c.db)
    assert {:ok, %{given: true, holds: false}} = Starts.give_up(c.db, first)
    assert {:ok, _} = Starts.give_up(c.db, first)
    {:ok, %{id: second}} = ask(c.db, %{host: "laptop"})

    # Its host answers again: the end and the commits are kept, on its own row.
    ended(c.db, first, commit("b"))
    assert {:refused, :given_up} = Starts.land(c.db, first)
    assert {:refused, :not_held} = Starts.release(c.db, first)
    assert %{id: ^second, got: nil} = Starts.holder(c.db, "p", "fix/1")

    ended(c.db, second, commit("c"))
    assert {:refused, :told} = Starts.give_up(c.db, second)
  end

  defp goes_on(db, id), do: Store.transaction(db, fn -> Starts.goes_on(db, id) end)

  defp ran(db, id), do: Store.transaction(db, fn -> Starts.ran(db, id) end)

  defp told_start(c) do
    {:ok, %{id: id}} = ask(c.db)
    ended(c.db, id, commit("b"))
    id
  end

  test "a start goes on only once its host marked the use, and its end counts until then", c do
    id = told_start(c)
    end_of_one = commit("b")
    assert {:ok, %{use: 1}} = Starts.release(c.db, id)
    assert {:ok, %{use: 2, again: "asked", holds: true}} = Starts.again(c.db, id)
    assert {:ok, %{use: 2}} = Starts.again(c.db, id)

    for call <- [&Starts.land/2, &Starts.release/2, &Starts.removing/2],
        do: assert({:refused, :again} = call.(c.db, id))

    assert {:refused, :not_marked} = goes_on(c.db, id)
    assert {:refused, :not_again} = Starts.marked(c.db, id, {1, :marked})
    assert {:ok, %{ended: ^end_of_one}} = Starts.marked(c.db, id, {2, :marked})
    assert {:ok, %{ended: ^end_of_one, again: "ordered"}} = goes_on(c.db, id)
    assert {:refused, :again} = Starts.land(c.db, id)
    assert {:refused, :ordered} = Starts.again(c.db, id)
    assert {:ok, %{ended: nil, again: nil, got: ^end_of_one}} = ran(c.db, id)
    assert {:ok, %{use: 2}} = ran(c.db, id)
    # The head of the new run.
    assert {:ok, _} = tell(c.db, id, commit("c"))
  end

  test "a start that was stopped before it went on keeps its end, and its next use is a new one",
       c do
    id = told_start(c)
    {:ok, _} = Starts.again(c.db, id)
    {:ok, _} = Starts.marked(c.db, id, {2, :marked})
    assert {:ok, %{again: nil}} = Store.transaction(c.db, fn -> Starts.stays(c.db, id) end)
    assert {:refused, :not_again} = Starts.marked(c.db, id, {2, :marked})
    assert Starts.here(Starts.get(c.db, id)) == :ok
    assert {:ok, %{use: 3}} = Starts.again(c.db, id)
  end

  test "a start that is ordered to go on can be given up, though an earlier run told an end", c do
    id = told_start(c)
    {:ok, _} = Starts.again(c.db, id)
    {:ok, _} = Starts.marked(c.db, id, {2, :marked})
    {:ok, _} = goes_on(c.db, id)
    assert {:ok, %{given: true, holds: false}} = Starts.give_up(c.db, id)
    assert {:ok, %{ended: nil}} = ran(c.db, id)
  end

  defp choose(db, id, choice), do: Store.transaction(db, fn -> Starts.choose(db, id, choice) end)

  test "ChoiceStays: a run that goes on after a choice has an end and a fetch of its own", c do
    [told, tip] = [commit("b"), commit("c")]
    {:ok, %{id: id}} = ask(c.db)
    ended(c.db, id, told)
    {:ok, _} = Starts.fetched(c.db, id, tip)
    choice = %{told: told, fetched: tip, take: told}
    assert {:refused, {:not_offered, _}} = choose(c.db, id, %{choice | take: commit("d")})
    assert {:refused, :changed} = choose(c.db, id, %{choice | fetched: commit("d")})
    assert {:ok, %{ended: ^told, got: ^told, tip: ^tip}} = choose(c.db, id, choice)
    # A fetch that brings the same leaves the choice.
    assert {:ok, %{got: ^told}} = Starts.fetched(c.db, id, tip)

    {:ok, %{use: use}} = Starts.again(c.db, id)
    {:ok, _} = Starts.marked(c.db, id, {use, :marked})
    {:ok, _} = goes_on(c.db, id)
    assert {:refused, :again} = choose(c.db, id, choice)
    assert {:ok, %{ended: nil, tip: nil}} = ran(c.db, id)
    # The new run ends at the commit that was not chosen.
    ended(c.db, id, tip)
    assert %{ended: ^tip, got: ^tip} = row = Starts.get(c.db, id)
    assert Starts.here(row) == :ok
  end

  defp by_word(db, id), do: Store.transaction(db, fn -> Starts.by_word(db, id) end)

  test "EarlyFetch: only a fetch that began after a person's word gives the end", c do
    {:ok, %{id: id} = early} = ask(c.db)
    assert {:ok, %{awaits: true}} = by_word(c.db, id)
    assert {:ok, %{ended: nil, awaits: true}} = Starts.fetched(c.db, id, commit("b"), early)
    assert {:ok, %{ended: nil}} = Starts.fetched(c.db, id, commit("b"))
    assert {:refused, :awaits} = Starts.again(c.db, id)

    # A second word, and the fetch that began after the first one.
    first = Starts.get(c.db, id)
    {:ok, _} = by_word(c.db, id)
    assert {:ok, %{ended: nil}} = Starts.fetched(c.db, id, commit("b"), first)

    # A restart, with the word on the row.
    {:ok, db} = Starts.open(c.path)
    began = Starts.get(db, id)
    # The branch is not there. That is the start's loss, and the word stays.
    assert {:ok, %{lost: true, ended: nil, awaits: true}} = Starts.fetched(db, id, :lost, began)
    end_of_it = commit("c")
    assert {:ok, %{ended: ^end_of_it, awaits: false}} = Starts.fetched(db, id, end_of_it, began)
    assert Starts.here(Starts.get(db, id)) == :ok
  end

  test "a head after a person's word is the end until the fetch gave one", c do
    {:ok, %{id: id}} = ask(c.db)
    {:ok, began} = by_word(c.db, id)
    head = commit("b")
    assert {:ok, %{ended: ^head, awaits: false}} = tell(c.db, id, head)
    assert {:ok, %{ended: ^head}} = Starts.fetched(c.db, id, commit("c"), began)
    # A word on a start that has an end changes nothing.
    assert {:ok, %{ended: ^head, awaits: false}} = by_word(c.db, id)

    {:ok, %{id: id}} = ask(c.db, %{branch: "fix/2"})
    {:ok, began} = by_word(c.db, id)
    {:ok, _} = Starts.fetched(c.db, id, head, began)
    assert {:refused, {:told, ^head}} = tell(c.db, id, commit("c"))
    assert %{ended: ^head} = Starts.get(c.db, id)
  end

  test "a start that was given up gets its end by a word too, and never lands", c do
    {:ok, %{id: id}} = ask(c.db)
    {:ok, _} = Starts.give_up(c.db, id)
    {:ok, began} = by_word(c.db, id)
    {:ok, %{ended: ended, got: ended}} = Starts.fetched(c.db, id, commit("b"), began)
    assert ended == commit("b")
    assert {:refused, :given_up} = Starts.land(c.db, id)
    assert {:ok, %{removal: "asked"}} = Starts.removing(c.db, id)
  end

  test "rule 9: a start whose removal was asked goes on only after it was refused", c do
    id = told_start(c)
    assert {:refused, :not_asked} = Starts.removed(c.db, id, :gone)
    {:ok, _} = Starts.removing(c.db, id)
    assert {:refused, {:removal, "asked"}} = Starts.again(c.db, id)
    {:ok, _} = Starts.removed(c.db, id, :refused)
    assert {:ok, %{use: 2}} = Starts.again(c.db, id)
    # A removal that was given up ran before the mark.
    assert {:ok, %{again: nil, removal: "gone", ended: ended}} =
             Starts.marked(c.db, id, {2, :gone})

    assert ended == commit("b")
    assert {:refused, {:removal, "gone"}} = Starts.again(c.db, id)
    assert {:ok, _} = Starts.land(c.db, id)
  end

  test "a start does not go on over another that has its branch, or once it is given up", c do
    id = told_start(c)
    {:ok, _} = Starts.release(c.db, id)
    {:ok, %{id: second}} = ask(c.db, %{agent: "p-two"})
    assert {:refused, {:held, %{id: ^second}}} = Starts.again(c.db, id)
    ended(c.db, second, commit("c"))
    {:ok, _} = Starts.release(c.db, second)
    assert {:refused, {:later, [^second]}} = Starts.again(c.db, id)
    {:ok, _} = Starts.again(c.db, second)
    {:ok, third} = ask(c.db, %{branch: "fix/3"})
    {:ok, _} = Starts.again(c.db, third.id)
    assert {:ok, %{again: nil, holds: false}} = Starts.give_up(c.db, third.id)
    assert {:refused, :given_up} = Starts.again(c.db, third.id)
    assert {:ok, %{removal: "asked"}} = Starts.removing(c.db, third.id)
  end

  test "a value that no path or ref can hold is refused by its name", c do
    for {field, value} <- [
          project: "a/b",
          agent: "..",
          agent: "",
          branch: "-x",
          branch: "a b",
          host: "a/b",
          host: "a..b",
          host: "x.lock",
          base: "main",
          base: String.duplicate("a", 39)
        ] do
      assert {:refused, {:bad, ^field}} = ask(c.db, %{field => value})
    end

    assert {:ok, _} = ask(c.db, %{host: "box.example"})
  end
end
