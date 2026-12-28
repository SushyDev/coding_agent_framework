defmodule CodingAgentFramework.TestPlan do
  @moduledoc """
  The plans of the statements a read runs, caught as it runs them, so a later change to the
  statement or to an index that makes it walk its table fails a test.

  `plans(Store, db, read)` runs `read` in a task and answers one text per call of
  `Store.query/3`, in order: the steps SQLite names for it on `db`, one a line. The store's module
  is given, since the store's own tests use this app.

  It traces `store` in a trace session of its own, so tests of one VM may call it at once, and a
  test that traces another process meanwhile gets no call of `store`'s.
  """

  import ExUnit.Assertions
  import CodingAgentFramework.TestHost, only: [scaled: 1]

  @doc "The plan of each statement `read` runs through `store.query/3`."
  @spec plans(module, term, (-> term)) :: [String.t()]
  def plans(store, db, read) do
    # The read runs in a task that this process traces: a process gets no trace of itself.
    reader = Task.async(fn -> receive(do: (:read -> read.())) end)
    pid = reader.pid
    session = :trace.session_create(:plans, self(), [])
    1 = :trace.function(session, {store, :query, 3}, true, [:local])
    1 = :trace.process(session, pid, true, [:call])
    send(pid, :read)
    Task.await(reader, scaled(5_000))

    # Trace messages arrive on their own time: every one sent is in once this answer is.
    ref = :trace.delivered(session, pid)
    assert_receive {:trace_delivered, ^pid, ^ref}, scaled(5_000)
    :trace.session_destroy(session)

    for {sql, args} <- calls(pid) do
      db
      |> store.query("EXPLAIN QUERY PLAN " <> sql, args)
      |> Enum.map_join("\n", &List.last/1)
    end
  end

  defp calls(pid) do
    receive do
      {:trace, ^pid, :call, {_store, :query, [_db, sql, args]}} -> [{sql, args} | calls(pid)]
    after
      0 -> []
    end
  end
end
