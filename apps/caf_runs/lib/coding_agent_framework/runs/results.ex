defmodule CodingAgentFramework.Runs.Results do
  @moduledoc """
  Has the app write the results of each run whose script a move cut (F-888,
  `model/tla/ScriptCut.tla`'s `Call`). That script would have written them once its `caf-run`
  ended. One process with no name, started by the embedding app after `Runs.Follow`.

  `Runs.Follow` writes on the run's row that its results are owed, and until when. This part reads
  those rows at its start, at each cue `runs` and each `:interval`. For each one a process of its
  own copies the job's whole log to a file, calls `:results` and ends with its answer. This part
  removes the file and hands the answer to the row (`Runs.Follow.results/3`):

  | `:results` answers | The row's `results` |
  |---|---|
  | `:ok` | `written` |
  | `{:ok, text}` | `written`, with `text` for the agent's wake: one line, 500 bytes at most |
  | `{:unknown, why}`, anything else, a raise, or nothing by the deadline | `unwritten`, with why |

  An answered call is not made again. A restart of the framework in the middle of one makes it again,
  until the same deadline. So the app must allow that its function runs twice for a run.
  """
  use GenServer

  alias CodingAgentFramework.Runs.{Follow, Table}

  @interval 30_000
  @log_max 256 * 1024 * 1024

  @typedoc """
  A run, as the app's function is given it. `exit` is the command's exit code, `:timeout`, or
  `{:unknown, why}` in the words of the run's end. `fetched` are the `--fetch` paths, when they
  came. `data` is the `--data` text. `log` is a file with the job's whole log, or why there is none:
  `:too_large` past `:log_max`, or why it could not be read.
  """
  @type run :: %{
          id: String.t(),
          exit: non_neg_integer | :timeout | {:unknown, String.t()},
          fetched: [String.t()],
          data: String.t(),
          log: {:ok, String.t()} | {:unknown, term}
        }

  @doc """
  Starts the part. Options: `:follow`, the instance's `Runs.Follow`; `:dir`, a directory of its own
  for the logs, emptied at the start; `:log`, a function of a job's id and an offset that answers as
  `Jobs.log/4`; `:results`, the app's function of a `t:run/0`, or nil for an app with none, which
  leaves each owed result unwritten; `:interval` (ms between its reads, #{@interval}); and
  `:log_max` (bytes of a log it copies at most, 256 MiB), so a log without end does not fill the disk.
  """
  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc "What it reads, for `Cues`: the topic `runs`."
  @spec reads() :: %{topics: [String.t()], cue: (GenServer.server(), map -> :ok)}
  def reads, do: %{topics: ["runs"], cue: &cue/2}

  @doc "Reads the owed rows now, without waiting for it."
  @spec cue(GenServer.server(), map) :: :ok
  def cue(results, _cue), do: GenServer.cast(results, :look)

  @doc """
  The run that the app's function is given, but for its `log`, from a row of `Runs.Table`.

      iex> row = %{id: "run-7", line: "ended exit 2 fetch done", data: "suite 7",
      ...>   spec: CodingAgentFramework.Runs.Table.spec_text(%{opts: [fetch: ["out.json"]]})}
      iex> CodingAgentFramework.Runs.Results.run(row)
      %{id: "run-7", exit: 2, fetched: ["out.json"], data: "suite 7"}
      iex> CodingAgentFramework.Runs.Results.run(%{row | line: "ended timeout 60 fetch none"})
      %{id: "run-7", exit: :timeout, fetched: [], data: "suite 7"}
      iex> CodingAgentFramework.Runs.Results.run(%{row | line: "ended unknown lost"})
      %{id: "run-7", exit: {:unknown, "unknown lost"}, fetched: [], data: "suite 7"}
  """
  @spec run(map) :: map
  def run(row) do
    words = String.split(row.line)
    came? = ["fetch", "done"] in Enum.chunk_every(words, 2, 1, :discard)

    fetched =
      if came? and row.spec, do: Keyword.get(Table.spec(row.spec).opts, :fetch, []), else: []

    %{id: row.id, exit: exit_of(words), fetched: fetched, data: row.data}
  end

  defp exit_of(["ended", "exit", code | _]), do: String.to_integer(code)
  defp exit_of(["ended", "timeout" | _]), do: :timeout
  defp exit_of(["ended" | why]), do: {:unknown, Enum.join(why, " ")}
  defp exit_of(words), do: {:unknown, Enum.join(words, " ")}

  @impl true
  def init(opts) do
    # Its calls are linked, so none outlives it and runs beside the one its restart makes.
    Process.flag(:trap_exit, true)
    dir = Keyword.fetch!(opts, :dir)

    with {:ok, _} <- File.rm_rf(dir),
         :ok <- File.mkdir_p(dir) do
      s = %{
        follow: Keyword.fetch!(opts, :follow),
        dir: dir,
        log: Keyword.fetch!(opts, :log),
        results: Keyword.get(opts, :results),
        interval: Keyword.get(opts, :interval, @interval),
        log_max: Keyword.get(opts, :log_max, @log_max),
        # By run id: the call's `{ref, timer}`, or `{:said, says}` until the row has it.
        going: %{}
      }

      {:ok, s, {:continue, :look}}
    else
      {:error, reason, _file} -> {:stop, {:unknown, reason}}
      {:error, reason} -> {:stop, {:unknown, reason}}
    end
  end

  @impl true
  def handle_continue(:look, s) do
    Process.send_after(self(), :tick, s.interval)
    {:noreply, look(s)}
  end

  @impl true
  def handle_cast(:look, s), do: {:noreply, look(s)}

  @impl true
  def handle_info(:tick, s) do
    Process.send_after(self(), :tick, s.interval)
    {:noreply, look(s)}
  end

  def handle_info({:DOWN, ref, :process, _pid, why}, s) do
    case Enum.find(s.going, &match?({_id, {^ref, _timer}}, &1)) do
      {id, {_ref, timer}} ->
        :timer.cancel(timer)
        _ = File.rm(file(s, id))
        {:noreply, settle(s, id, says(why))}

      nil ->
        {:noreply, s}
    end
  end

  # A call's own exit, which its `DOWN` says too.
  def handle_info({:EXIT, _pid, _why}, s), do: {:noreply, s}

  # A read with no answer is made again at the next tick. So is a write (`settle/3`).
  defp look(s) do
    s = Enum.reduce(for({id, {:said, says}} <- s.going, do: {id, says}), s, &said_again/2)

    case Follow.owed(s.follow) do
      {:ok, rows} -> rows |> Enum.reject(&is_map_key(s.going, &1.id)) |> Enum.reduce(s, &call/2)
      {:unknown, _why} -> s
    end
  end

  defp said_again({id, says}, s), do: settle(s, id, says)

  defp call(row, %{results: nil} = s), do: settle(s, row.id, {:unwritten, "no_callback"})

  defp call(row, s) do
    case row.results_by - System.os_time(:millisecond) do
      left when left > 0 ->
        {log, results, file, max} = {s.log, s.results, file(s, row.id), s.log_max}

        work = fn ->
          exit({:said, results.(Map.put(run(row), :log, copy(log, row.job, file, max)))})
        end

        {pid, ref} = :erlang.spawn_opt(work, [:link, :monitor])
        {:ok, timer} = :timer.kill_after(left, pid)
        put_in(s.going[row.id], {ref, timer})

      _passed ->
        settle(s, row.id, {:unwritten, "timeout"})
    end
  end

  defp settle(s, id, says) do
    case Follow.results(s.follow, id, says) do
      {:unknown, _why} -> put_in(s.going[id], {:said, says})
      _stored -> %{s | going: Map.delete(s.going, id)}
    end
  end

  defp says({:said, :ok}), do: {:written, nil}
  defp says({:said, {:ok, text}}) when is_binary(text), do: {:written, text}
  defp says({:said, {:unknown, why}}), do: {:unwritten, word(why)}
  defp says({:said, _other}), do: {:unwritten, "bad_answer"}
  defp says(:killed), do: {:unwritten, "timeout"}
  defp says(_raised), do: {:unwritten, "raised"}

  # The agent's wake says it, so it is text.
  defp word(why) when is_binary(why) do
    if String.valid?(why),
      do: why |> String.split() |> Enum.join(" ") |> String.slice(0, 200),
      else: "not_text"
  end

  defp word(why), do: CodingAgentFramework.Runs.Plug.word(why)

  # A run's id is a file's name: `Runs.ask/1` takes no other.
  defp file(s, id), do: Path.join(s.dir, id <> ".log")

  defp copy(_log, nil, _file, _max), do: {:unknown, :no_job}

  # A part of a log is no log, so its file goes before the app is called.
  defp copy(log, job, file, max) do
    case File.open(file, [:write, :raw, :binary], &pull(&1, log, job, 0, max)) do
      {:ok, :ok} ->
        {:ok, file}

      {_opened, why} ->
        _ = File.rm(file)
        with why when not is_tuple(why) <- why, do: {:unknown, why}
    end
  end

  defp pull(io, log, job, offset, left) do
    case log.(job, offset) do
      {:ok, %{text: ""}} ->
        :ok

      {:ok, %{text: text}} when byte_size(text) > left ->
        {:unknown, :too_large}

      {:ok, %{text: text, next: next}} ->
        with(:ok <- write(io, text), do: pull(io, log, job, next, left - byte_size(text)))

      {_refused_or_unknown, why} ->
        {:unknown, why}
    end
  end

  defp write(io, text), do: with({:error, why} <- :file.write(io, text), do: {:unknown, why})
end
