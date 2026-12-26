defmodule CodingAgentFramework.Jobs.Work do
  @moduledoc """
  Whether a job's work has ended, as its owner answers the `Scheduler` about the lease that
  admitted it (`model/tla/Schedule.tla`'s `work`). The lease names the job's row in `Jobs`'
  table, written `asked` before the lease is asked for, as `{"job", id}`. A pure module over a
  connection of its own to that table, so the `Scheduler` never waits on `Jobs`' process, and
  a run waiting for its lease never waits on the `Scheduler`'s.

  The work is `:live` while its row is `asked`, `starting` or `running`: it may still start, or
  runs on its host. It has `:ended` once the row holds the end `Jobs` read from the host
  (`exited`, `timedout`, `canceled`, `lost`, by `Holder.Process`'s record), or says nothing ran (`refused`,
  `interrupted`). After a restart a row `starting` or `running` stays live until `Jobs` settles
  it from its host. A row that does not exist never runs anything: ended.

      iex> dir = CodingAgentFramework.TestHost.test_dir()
      iex> {:ok, work} = CodingAgentFramework.Jobs.Work.open(dir)
      iex> CodingAgentFramework.Jobs.Work.states(work, ["j1"])
      %{"j1" => :ended}
  """

  alias CodingAgentFramework.Jobs.{History, Table}
  alias CodingAgentFramework.Store
  alias CodingAgentFramework.Store.Places

  @enforce_keys [:db]
  defstruct [:db]

  @type t :: %__MODULE__{}

  @live ~w(asked starting running)

  @doc "Opens its own connection to the table in `Jobs`' directory `dir` (`Jobs`' `:dir`)."
  @spec open(String.t()) :: {:ok, t} | {:refused, term}
  def open(dir) do
    with :ok <- mkdir(dir),
         {:ok, db} <- Table.open(Path.join(dir, Places.file(:jobs))),
         do: {:ok, %__MODULE__{db: db}}
  end

  @doc """
  Whether the work of each job in `ids` is `:live` or has `:ended`, by its id, in one read;
  `{:unknown, reason}` for all of them when it failed. A busy store raises `Store.Busy`, as every
  owner's does: it says nothing about the work, so the `Scheduler` skips the kind and counts
  nothing (F-957).
  """
  @spec states(t, [String.t()]) :: %{String.t() => :live | :ended} | {:unknown, term}
  def states(%__MODULE__{db: db}, ids) do
    rows = Store.in_parts(ids, &Store.rows_by_id(db, "jobs", [:id, :state], &1))
    live = for %{id: id, state: state} <- rows, state in @live, into: MapSet.new(), do: id
    Map.new(ids, &{&1, if(&1 in live, do: :live, else: :ended)})
  rescue
    busy in Store.Busy -> reraise busy, __STACKTRACE__
    e -> {:unknown, {:read, Exception.message(e)}}
  end

  @doc """
  The `run_history` rows of heavy entry `key` (`Jobs.History.of/2`), read on this connection,
  so the `Scheduler`'s pool grant (F-370) never waits on `Jobs`' process; `{:unknown, reason}`
  when the file cannot be read.

      iex> {:ok, work} = CodingAgentFramework.Jobs.Work.open(CodingAgentFramework.TestHost.test_dir())
      iex> CodingAgentFramework.Jobs.Work.history(work, "^mix test")
      []
  """
  @spec history(t, String.t()) :: [map] | {:unknown, term}
  def history(%__MODULE__{db: db}, key) do
    History.of(db, key)
  rescue
    e -> {:unknown, {:read, Exception.message(e)}}
  end

  defp mkdir(dir) do
    case File.mkdir_p(dir) do
      :ok -> :ok
      {:error, reason} -> {:refused, {:dir, reason}}
    end
  end
end
