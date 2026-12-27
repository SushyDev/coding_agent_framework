defmodule CodingAgentFramework.Runs.Open do
  @moduledoc """
  Whether a run waits in the queue or its job is not over (F-918; `BackgroundOwner.tla`'s
  `Answer`, `Watchdog.tla`'s `run`). The notices of a background command (`Backgrounds`) and of a
  stalled delegate (`Delegates`) both read it here, so there is one way to say it. A pure module:
  it asks two processes, each once, and starts none.

  A run is **open** while one of these holds it:

    * the `Scheduler`: a queued request of it, or its lease, granted and not released
      (`Scheduler.open_runs/2`). A lease whose host was lost does not count: the run asks again,
      or has its end, and the old lease may stand for as long as that host is away;
    * `Runs.Follow`: a row of a run on another host that has not ended (`Runs.Follow.open_runs/2`).

  **Whose run it is.** `callers/3` takes the pid and start time of `caf-run` processes, which a run
  is asked by. No name is trusted there. `agent/3` takes an agent's name: the agent proven to own
  the run's row, then the open runs of its background commands, and last the name the request was
  asked under. An app's own script may ask under any name, so two agents that ask under the same
  one are mixed up in that last match.
  """

  alias CodingAgentFramework.{Runs, Scheduler}

  @timeout 5_000

  @typedoc """
  The two processes, and for `agent/3` `commands:`, a function of the agent's name and a time in ms
  that answers its open background commands as `Backgrounds.running/3`. For `ends/3`, `waits:` and
  `calls:`.
  """
  @type parts :: %{
          required(:scheduler) => GenServer.server() | nil,
          required(:follow) => GenServer.server() | nil,
          optional(:commands) => (String.t(), pos_integer -> {:ok, [map]} | {atom, term}),
          optional(:waits) => (String.t(), pos_integer -> {:ok, [integer]} | {atom, term}),
          optional(:calls) => (String.t(), pos_integer ->
                                 {:ok, [integer | String.t()]} | {atom, term})
        }

  @doc """
  What is known of the runs that `callers` asked for, each `"<pid> <start>"` as `Runs.ask/1`'s
  holder: `:open`, `:over` for one with no open run, or `:unread` when the `Scheduler` or the
  follow did not answer and the other knows of no open one. With no callers nothing is asked.
  `timeout:` (#{@timeout} ms) bounds each of the two reads.

      Runs.Open.callers(parts, ["4242 Thu Nov 19 01:00:00 2026"])
      #=> %{"4242 Thu Nov 19 01:00:00 2026" => :open}

      iex> CodingAgentFramework.Runs.Open.callers(%{scheduler: nil, follow: nil}, [])
      %{}
      iex> CodingAgentFramework.Runs.Open.callers(%{scheduler: nil, follow: nil}, ["7 now"])
      %{"7 now" => :unread}
  """
  @spec callers(parts, [String.t()], keyword) :: %{String.t() => :open | :over | :unread}
  def callers(parts, callers, opts \\ [])
  def callers(_parts, [], _opts), do: %{}

  def callers(parts, callers, opts) do
    opts = [timeout: Keyword.get(opts, :timeout, @timeout)]

    reads = [
      Scheduler.open_runs(parts.scheduler, opts),
      Runs.Follow.open_runs(parts.follow, opts)
    ]

    open = for {:ok, %{open: runs}} <- reads, run <- runs, into: MapSet.new(), do: run.caller
    none = if Enum.all?(reads, &match?({:ok, _}, &1)), do: :over, else: :unread
    Map.new(callers, &{&1, if(&1 in open, do: :open, else: none)})
  end

  @doc """
  The open runs of agent `name`, and when its last one ended: `{:ok, %{open: ids, ended: ms}}`,
  `ended` nil when none is known to have. A command of its own whose run was last read open is
  named `"command:<task>"`. `{:unknown, reason}` when a part did not answer and no other knows of
  an open one: that is not "it waits". `timeout:` (#{@timeout} ms) bounds all the reads together.

      Runs.Open.agent(parts, "fix-1", timeout: 2_000)
      #=> {:ok, %{open: ["run:toolu_1"], ended: nil}}
  """
  @spec agent(parts, String.t(), keyword) ::
          {:ok, %{open: [String.t()], ended: integer | nil}} | {:unknown, term}
  def agent(parts, name, opts \\ []) do
    ends = now() + Keyword.get(opts, :timeout, @timeout)

    reads = [
      Scheduler.open_runs(parts.scheduler, module: name, timeout: left(ends)),
      own(Runs.Follow.open_runs(parts.follow, timeout: left(ends)), name),
      commands(parts[:commands], name, left(ends))
    ]

    open = for {:ok, %{open: runs}} <- reads, run <- runs, do: run.id
    ended = for {:ok, %{ended: at}} when is_integer(at) <- reads, do: at

    case Enum.find(reads, &(not match?({:ok, _}, &1))) do
      unread when unread != nil and open == [] -> {:unknown, reason(unread)}
      _read -> {:ok, %{open: Enum.uniq(open), ended: Enum.max(ended, fn -> nil end)}}
    end
  end

  @doc """
  What agent `name` is still to be told the end of (F-938, `Owed.tla`'s RunTold): each run of its on
  another host that has ended with its notice not stored yet, each wait the framework holds for it,
  and each tool call of its that was told its outcome comes later (F-983). `{:ok, ids}`, or
  `{:unknown, reason}` when a part did not answer. Read after `agent/3`: a run open there is not
  here, and one that ends between the two reads is in one of them. `waits:` in `parts` is a function
  of the name and a time in ms that answers as `Waits.due/3`, and `calls:` one that answers as
  `MCP.later_calls/3`; without one of them, none of its kind is seen.

      Runs.Open.ends(parts, "fix-1", timeout: 2_000)
      #=> {:ok, ["run-7", "wait:12", "call:42"]}
  """
  @spec ends(parts, String.t(), keyword) :: {:ok, [String.t()]} | {:unknown, term}
  def ends(parts, name, opts \\ []) do
    ends = now() + Keyword.get(opts, :timeout, @timeout)
    none = fn _name, _timeout -> {:ok, []} end
    {waits, calls} = {parts[:waits] || none, parts[:calls] || none}

    with {:ok, runs} <- Runs.Follow.untold_runs(parts.follow, timeout: left(ends)),
         {:ok, held} <- waits.(name, left(ends)),
         {:ok, later} <- calls.(name, left(ends)) do
      own = for r <- runs, own?(r, name), do: r.id
      {:ok, own ++ Enum.map(held, &"wait:#{&1}") ++ Enum.map(later, &"call:#{&1}")}
    else
      unread -> {:unknown, reason(unread)}
    end
  end

  defp own({:ok, %{open: runs}}, name),
    do: {:ok, %{open: Enum.filter(runs, &own?(&1, name)), ended: nil}}

  defp own(unread, _name), do: unread

  # An owner that was proven stands before the name on the wrapper's line.
  defp own?(%{owner: owner, agent: agent}, name),
    do: owner == name or (owner in [nil, "-", "?"] and agent == name)

  defp commands(nil, _name, _timeout), do: {:ok, %{open: [], ended: nil}}

  # A row not read this time says when that began, and counts from there: reads that never answer
  # hold no stall notice back for ever.
  defp commands(read, name, timeout) do
    case read.(name, timeout) do
      {:ok, rows} ->
        open = for %{run: "open"} = row <- rows, do: %{id: "command:#{row.task}"}
        ended = for %{run: run, run_at: at} when run in ["over", "unread"] <- rows, do: at
        {:ok, %{open: open, ended: Enum.max(ended, fn -> nil end)}}

      {:refused, :no_backgrounds} ->
        {:ok, %{open: [], ended: nil}}

      unread ->
        unread
    end
  end

  defp reason({:unknown, reason}), do: reason
  defp reason(other), do: other

  defp left(ends), do: max(ends - now(), 1)
  defp now, do: System.monotonic_time(:millisecond)
end
