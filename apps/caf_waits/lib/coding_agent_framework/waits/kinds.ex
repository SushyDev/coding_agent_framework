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
  | `%{"service" => name, "until" => %{"line" => pattern}}`, or an `until` of `%{"port" => n}` or `"exit"` | As `service_wait`: a log line matches, the port listens, or the service exits. The exit of the start that ran at the ask ends each of them | `{:no_service, name}` |

  A wait on a pid signals nothing, so it may be any process of the host. Its exit code is not
  known: only its parent can read that.
  """

  alias CodingAgentFramework.Waits.{Kind, Lines}

  @cues %{
    "run" => ["runs"],
    "job" => ["jobs"],
    "pid" => [],
    "line" => [],
    "service" => ["services"]
  }

  @type fetch :: (String.t() -> {:ok, map} | {:refused, term} | {:unknown, term})
  @type proc :: {pos_integer, String.t()}

  @doc """
  The kinds, by name. `readers` has `run:` (`Runs.Follow.row/2` of an id), `job:` (`Jobs.read/2`
  of an id), `started:` (`Holder.Process.started/3` of a pid), `running:`
  (`Holder.Process.running/3` of a list of `{pid, start}`, so many waits cost one `ps`),
  `service:` (`Services.look/5` of a name, an `until` and a `since`) and `each:`, the ms that one
  file or one service may take in a read.

      iex> kinds = CodingAgentFramework.Waits.Kinds.new(%{
      ...>   run: fn "run-7" -> {:ok, %{state: "ended", line: "ended exit 0"}} end,
      ...>   job: fn id -> {:refused, {:no_job, id}} end,
      ...>   started: fn 42 -> {:ok, "Sat Nov 14 09:00:00 2026"} end,
      ...>   running: fn procs -> Map.new(procs, &{&1, :live}) end,
      ...>   service: fn "db", {:port, 5432}, nil -> {:ok, {:port, 5432}} end,
      ...>   each: 4_000})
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
          service: (String.t(), term, map | nil -> {:ok | :open | :refused | :unknown, term}),
          each: pos_integer
        }) :: map
  def new(%{run: run, job: job, started: started, running: running} = readers) do
    %{service: look, each: each} = readers

    %{
      "line" => Lines.kind(each),
      "service" => %{
        cues: @cues["service"],
        needs: ["until"],
        take: &take_service(&1, look),
        read: &Kind.each(&1, each, fn key, mark -> read_service(key, mark, look) end)
      },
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
      ["jobs", "runs", "services"]
  """
  @spec topics() :: [String.t()]
  def topics, do: @cues |> Map.values() |> Enum.concat() |> Enum.sort()

  @doc """
  The names of the framework's kinds, which no kind of an app may take.

      iex> CodingAgentFramework.Waits.Kinds.names()
      ["job", "line", "pid", "run", "service"]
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
  # `ScriptCut.tla`'s `Wake`: not before the app wrote what the cut script would have (F-888).
  defp run(%{results: "owed"}), do: :open
  defp run(%{state: state} = row), do: {:ended, "Its end: #{row[:line] || state}." <> cut(row)}

  # A run whose script a move cut: nothing else tells its agent what became of the results.
  defp cut(%{cut_at: at} = row) when is_integer(at), do: results(row)
  defp cut(_row), do: ""

  defp results(%{results: "written", results_text: text}) when is_binary(text),
    do: " Its results were written: #{text}"

  defp results(%{results: "written", results_why: why}) when is_binary(why),
    do: " Its results were written. The app's line about them is left out: #{why}."

  defp results(%{results: "written"}), do: " Its results were written."

  defp results(%{results: "unwritten"} = row),
    do: " Its results were not written: #{row.results_why}." <> where(row)

  defp results(row), do: " A move ended the command that waited for it." <> where(row)

  defp where(%{job: nil}), do: ""
  defp where(%{host: nil} = row), do: " Its job: #{row.job}."
  defp where(row), do: " Its job: #{row.job} on #{row.host}."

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

  # The key names the start that runs at the ask, so a restart between two reads is its exit.
  defp take_service(%{"service" => name, "until" => asked}, look) when is_binary(name) do
    with {:ok, until} <- until(asked) do
      case look.(name, until, nil) do
        {:open, s} -> {:ok, JSON.encode!([name, asked, s.pid, s.started, s.log_from])}
        met -> service(met)
      end
    end
  end

  defp take_service(_on, _look), do: {:refused, {:bad, "service"}}

  defp read_service(key, mark, look) do
    [name, asked, pid, started, log_from] = JSON.decode!(key)
    {:ok, until} = until(asked)
    from = mark && String.to_integer(mark)

    case look.(name, until, %{pid: pid, started: started, log_from: log_from, from: from}) do
      {:open, %{from: from}} when is_integer(from) -> {:open, Integer.to_string(from)}
      {:open, _since} -> :open
      {:refused, {:no_service, _}} -> :gone
      met -> service(met)
    end
  end

  defp until(%{"line" => pattern} = u) when map_size(u) == 1 and is_binary(pattern),
    do: {:ok, {:line, pattern}}

  defp until(%{"port" => port} = u) when map_size(u) == 1, do: {:ok, {:port, port}}
  defp until("exit"), do: {:ok, :exit}
  defp until(_other), do: {:refused, {:bad, "until"}}

  defp service({:ok, {:line, line, _next}}), do: Lines.ended(line)
  defp service({:ok, {:port, port}}), do: {:ended, "Port #{port} listens."}
  defp service({:ok, :exited}), do: {:ended, "The service exited."}
  defp service(refused_or_unknown), do: refused_or_unknown

  defp proc(key) do
    [pid, start] = String.split(key, " ", parts: 2)
    {String.to_integer(pid), start}
  end
end
