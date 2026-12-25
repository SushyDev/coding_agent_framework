defmodule CodingAgentFramework.Store.Held do
  @moduledoc """
  Names a write that held its file's write lock long (F-807), so a part that starves the others
  is found from the log. `CodingAgentFramework.Store` calls it; it starts no process.

  A transaction, or a bare write statement, that held the lock `long:` ms or more (500 by
  default) logs one line: the ms held, how they split between the body and the commit, the rows
  its write statements changed, the bytes they bound, the caller, and the part (the process's
  registered name, or the module it started in). The commit's ms include SQLite's sync of the
  log and any checkpoint the commit runs after it lets the lock go. The time spent waiting for
  the lock is not counted.

  The caller of a transaction is the function its fun was written in, as in
  `Records.write_call/3`. For a bare statement, or a fun written in the store, it is the nearest
  frame on the stack outside the store; a tail call leaves no frame, so that one may be further
  up. A write is a statement that begins with INSERT, UPDATE, DELETE or REPLACE.

      store: a write held the write lock 620 ms (body 580 ms, commit 40 ms), 3 rows changed,
      1048576 bytes bound, by CodingAgentFramework.Transcripts.Table.write/5 in CodingAgentFramework.Transcripts

  Many short writes starve the others as one long one does, so each process also sums the ms
  its writes held any file's lock. Once a window of `every:` ms (60,000) has passed, the next
  write closes it, and logs one line when the sum was at least `share:` percent (25) of it. Both
  are kept in the writing process's own dictionary: nothing global, and one window per process
  however many connections it opens.

  What the measure adds to a write that is not long: three clock reads to a transaction, two to
  a bare write, a count of changed rows per write statement in a transaction, and two reads and
  a write of the process dictionary per write. `CodingAgentFramework.Store.Reads` times a read.
  """

  require Logger

  alias Exqlite.Sqlite3

  @long 500
  @every 60_000
  @share 25

  @doc false
  # A transaction began on `db`: its statements count into it until `transaction/6`.
  def begin(db), do: Process.put({__MODULE__, db}, {0, 0})

  @doc false
  def abort(db), do: Process.delete({__MODULE__, db})

  @doc false
  # What a statement is, known before it runs by its first letter: a write (INSERT, UPDATE,
  # DELETE or REPLACE) in a transaction (counted into it), a bare one (timed on its own), a read
  # (SELECT or WITH, timed by `Reads`), or another, such as a PRAGMA (not timed).
  def kind(db, <<c, rest::binary>>) when c in ~c" \n\t\r", do: kind(db, rest)

  def kind(db, <<c, _::binary>>) when c in ~c"IiUuDdRr",
    do: if(Process.get({__MODULE__, db}), do: :counted, else: :timed)

  def kind(_db, <<c, _::binary>>) when c in ~c"SsWw", do: :read
  def kind(_db, _sql), do: :other

  @doc false
  # A write in a transaction ran: its rows and bytes count into the transaction.
  def count(db, args) do
    {rows, bytes} = Process.get({__MODULE__, db})
    Process.put({__MODULE__, db}, {rows + changes(db), bytes + bytes(args)})
    :ok
  end

  @doc false
  # A bare write held the lock from `at` to `done`.
  def statement(db, args, at, done, opts),
    do: held({at, nil, done}, fn -> {changes(db), bytes(args)} end, nil, opts)

  @doc false
  # A transaction of `fun` took the lock at `at`, ended its body at `body` and its commit at
  # `done`.
  def transaction(db, fun, at, body, done, opts) do
    counts = Process.delete({__MODULE__, db}) || {0, 0}
    held({at, body, done}, fn -> counts end, fun, opts)
  end

  defp held({at, body, done}, counts, fun, opts) do
    ms = done - at

    if ms >= Keyword.get(opts, :long, @long) do
      {rows, bytes} = counts.()

      Logger.warning(
        "store: a write held the write lock #{ms} ms (#{split(at, body, done)}), " <>
          "#{rows} rows changed, #{bytes} bytes bound, by #{caller(fun)} in #{part()}"
      )
    end

    window(ms, done, opts)
  end

  defp split(_at, nil, _done), do: "one statement, its commit inside"
  defp split(at, body, done), do: "body #{body - at} ms, commit #{done - body} ms"

  defp window(ms, done, opts) do
    key = {__MODULE__, :window}
    every = Keyword.get(opts, :every, @every)

    case Process.get(key) do
      nil ->
        Process.put(key, {done - ms, ms, 1, ms})

      {from, sum, n, top} when done - from < every ->
        Process.put(key, {from, sum + ms, n + 1, max(top, ms)})

      {from, sum, n, top} ->
        {sum, n, span} = {sum + ms, n + 1, max(done - from, 1)}

        if sum * 100 >= Keyword.get(opts, :share, @share) * span,
          do:
            Logger.warning(
              "store: #{part()}'s writes held the write lock #{sum} ms of the last #{span} ms " <>
                "(#{div(sum * 100, span)} %), #{n} writes, the longest #{max(top, ms)} ms"
            )

        Process.put(key, {done, 0, 0, 0})
    end
  end

  defp changes(db) do
    {:ok, n} = Sqlite3.changes(db)
    n
  end

  defp bytes(args) do
    Enum.reduce(args, 0, fn
      {:blob, b}, n -> n + byte_size(b)
      b, n when is_binary(b) -> n + byte_size(b)
      _, n -> n
    end)
  end

  # The function a transaction's fun was written in, which a tail call cannot hide. Else the
  # nearest frame on the stack outside the store's own modules, which may be further up.
  defp caller(fun) when is_function(fun) do
    info = Function.info(fun)
    name = Regex.run(~r/^-(.+)-fun-\d+-$/, Atom.to_string(info[:name]), capture: :all_but_first)

    case {own?(info[:module]), name} do
      {false, [name]} -> "#{inspect(info[:module])}.#{name}"
      _ -> caller(nil)
    end
  end

  defp caller(nil) do
    {:current_stacktrace, stack} = Process.info(self(), :current_stacktrace)

    Enum.find_value(stack, "unknown", fn {m, f, a, _} ->
      unless own?(m), do: Exception.format_mfa(m, f, a)
    end)
  end

  @own [
    :erlang,
    Process,
    Enum,
    CodingAgentFramework.Store,
    CodingAgentFramework.Store.Clock,
    __MODULE__,
    CodingAgentFramework.Reader
  ]
  defp own?(m), do: m in @own

  @doc false
  # The part a line names.
  def part do
    case {Process.info(self(), :registered_name), Process.get(:"$initial_call")} do
      {{:registered_name, name}, _} when is_atom(name) -> inspect(name)
      {_, {module, _, _}} -> inspect(module)
      _ -> inspect(self())
    end
  end
end
