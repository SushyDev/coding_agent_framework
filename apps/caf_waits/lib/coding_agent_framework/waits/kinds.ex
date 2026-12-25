defmodule CodingAgentFramework.Waits.Kinds do
  @moduledoc """
  The framework's own kinds of wait, for `Waits`' `kinds:` (F-888). Each kind but `line` reads
  through a function it is given, so this app uses no part that keeps runs, jobs or processes.

  | `on` | Ends when | Refused at the ask |
  |---|---|---|
  | `%{"run" => id}` | The run's row holds an end | `{:no_run, id}`. A run on this host has no row |
  | `%{"job" => id}` | The job's row holds a reason | `{:no_job, id}` |
  | `%{"pid" => n}` | No process has that pid with the start time read at the ask | `{:no_process, n}` |
  | `%{"line" => pattern, "file" => path, "from" => "start" \| "now"}` | A whole line of the file matches (`Waits.Lines`) | `{:bad_pattern, pattern}`, or `{reason, path}` of a file that cannot be read |

  A wait on a pid signals nothing, so it may be any process of the host. Its exit code is not
  known: only its parent can read that.
  """

  alias CodingAgentFramework.Waits.Lines

  @cues %{"run" => ["runs"], "job" => ["jobs"], "pid" => [], "line" => []}

  @type fetch :: (String.t() -> {:ok, map} | {:refused, term} | {:unknown, term})
  @type proc :: {pos_integer, String.t()}

  @doc """
  The kinds, by name. `readers` has `run:` (`Runs.Follow.row/2` of an id), `job:` (`Jobs.read/2`
  of an id), `started:` (`Holder.Process.started/3` of a pid), `running:`
  (`Holder.Process.running/3` of a list of `{pid, start}`, so many waits cost one `ps`) and
  `lines:`, the ms one file may take in a read of `line`.

      iex> kinds = CodingAgentFramework.Waits.Kinds.new(%{
      ...>   run: fn "run-7" -> {:ok, %{state: "ended", line: "ended exit 0"}} end,
      ...>   job: fn id -> {:refused, {:no_job, id}} end,
      ...>   started: fn 42 -> {:ok, "Sat Nov 14 09:00:00 2026"} end,
      ...>   running: fn procs -> Map.new(procs, &{&1, :live}) end,
      ...>   lines: 4_000})
      iex> kinds["run"].take.(%{"run" => "run-7"})
      {:ended, "Its end: ended exit 0."}
      iex> kinds["job"].take.(%{"job" => "job-1"})
      {:refused, {:no_job, "job-1"}}
      iex> kinds["pid"].take.(%{"pid" => 42})
      {:ok, "42 Sat Nov 14 09:00:00 2026"}
      iex> kinds["pid"].read.(%{"42 Sat Nov 14 09:00:00 2026" => nil})
      %{"42 Sat Nov 14 09:00:00 2026" => :open}
  """
  @spec new(%{
          run: fetch,
          job: fetch,
          started: (pos_integer -> {:ok, String.t()} | :gone | :unknown),
          running: ([proc] -> %{proc => :live | :replaced | :gone | :unknown}),
          lines: pos_integer
        }) :: map
  def new(%{run: run, job: job, started: started, running: running, lines: lines}) do
    %{
      "line" => Lines.kind(lines),
      "run" => row("run", :no_run, run, &run/1),
      "job" => row("job", :no_job, job, &job/1),
      "pid" => %{
        cues: @cues["pid"],
        take: &take_pid(&1, started),
        read: &read_pids(Map.keys(&1), running)
      }
    }
  end

  @doc """
  The topics after whose cues a kind is read, for a caller that has no readers yet.

      iex> CodingAgentFramework.Waits.Kinds.topics()
      ["jobs", "runs"]
  """
  @spec topics() :: [String.t()]
  def topics, do: @cues |> Map.values() |> Enum.concat() |> Enum.sort()

  @doc """
  The names of the framework's kinds, which no kind of an app may take.

      iex> CodingAgentFramework.Waits.Kinds.names()
      ["job", "line", "pid", "run"]
  """
  @spec names() :: [String.t()]
  def names, do: @cues |> Map.keys() |> Enum.sort()

  # A thing with a row of its own, named by its id. A row there at the ask and not later is gone.
  defp row(name, none, fetch, says) do
    look = fn id -> with {:ok, row} <- fetch.(id), do: says.(row) end

    %{
      cues: @cues[name],
      take: fn on ->
        case on[name] do
          id when is_binary(id) and id != "" -> with :open <- look.(id), do: {:ok, id}
          _ -> {:refused, {:bad, name}}
        end
      end,
      read: fn marks ->
        Map.new(marks, fn {id, _mark} ->
          {id, with({:refused, {^none, _}} <- look.(id), do: :gone)}
        end)
      end
    }
  end

  defp run(%{state: state}) when state in ~w(queued sent), do: :open
  defp run(%{state: state} = row), do: {:ended, "Its end: #{row[:line] || state}."}

  defp job(%{reason: nil}), do: :open

  defp job(%{reason: reason} = row) do
    exit = if row[:exit], do: ", exit #{row.exit}", else: ""
    log = if row[:log], do: " Its log on #{row[:host]}: #{row.log}", else: ""
    {:ended, "Its end: #{reason}#{exit}.#{log}"}
  end

  defp take_pid(%{"pid" => pid}, started) when is_integer(pid) and pid > 1 do
    case started.(pid) do
      {:ok, start} -> {:ok, "#{pid} #{start}"}
      :gone -> {:refused, {:no_process, pid}}
      :unknown -> {:unknown, :ps}
    end
  end

  defp take_pid(_on, _started), do: {:refused, {:bad, "pid"}}

  defp read_pids(keys, running) do
    procs = Map.new(keys, &{&1, proc(&1)})
    read = procs |> Map.values() |> running.()

    Map.new(procs, fn {key, proc} ->
      case read[proc] do
        :live -> {key, :open}
        # Another program has the pid now, so the one waited on has ended.
        gone when gone in [:gone, :replaced] -> {key, {:ended, "Its exit code is not known."}}
        _ -> {key, {:unknown, :ps}}
      end
    end)
  end

  defp proc(key) do
    [pid, start] = String.split(key, " ", parts: 2)
    {String.to_integer(pid), start}
  end
end
