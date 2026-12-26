defmodule CodingAgentFramework.Backgrounds.Cuts do
  @moduledoc """
  Which background commands only wait, so a move may end them (F-888, `model/tla/ScriptCut.tla`).

  Until one is known to wait, it is work and holds the move. Two rules can say that it waits:

  - **The framework's own.** It wrote the whole command: its rewrite of a heavy command gives the
    run the call's own `tool_use_id` as id. So the command does nothing after the run.
  - **The app's.** Its config names a module, `cuts: {App.Cuts, opts}`, that implements this
    behavior. The app answers for all that its command does after the wait, such as an `&& more`
    of the shell above it. No trap of a cut script runs, so a lock that it holds stays.

        defmodule App.Cuts do
          @behaviour CodingAgentFramework.Backgrounds.Cuts

          @impl true
          def cut(%{processes: processes, runs: [%{id: id, state: "sent"}]}, _opts) do
            if Enum.any?(processes, &(&1.args =~ ~r{/bin/suite( |$)})),
              do: {:waits, %{"run" => id}},
              else: :works
          end

          def cut(_command, _opts), do: :works

          @impl true
          def results(%{data: suite, exit: exit, log: log}, _opts),
            do: App.Suites.write(suite, exit, log)
        end

  **The results.** A script often writes what its run gave, once its `caf-run` ended. A cut script
  writes nothing, so the app does it in its place: `results/2`, for a run whose `caf-run` had
  `--data`. The agent's wake waits for it, and says whether they were written.

  **What the framework checks itself**, whatever the app says (`check/3`): a wait for a run needs
  that run to be sent, and its `caf-run` client to be the only one of the command. A client with no
  sent run has checks to do, waits for a place, or runs its command on this host. A run whose job was
  lost reads `queued` again while it waits for its next host. Any other wait needs a command with no
  client at all.
  """

  alias CodingAgentFramework.Backgrounds.{Bounded, Processes, Stop, Tree}

  # How long the app has for one command.
  @cut 5_000

  @typedoc "A background command, as the app is given it."
  @type command :: %{
          task: String.t(),
          processes: [
            %{pid: pos_integer, ppid: non_neg_integer, start: String.t(), args: String.t()}
          ],
          runs: [%{id: String.t(), state: String.t(), data: String.t() | nil}]
        }
  @typedoc """
  A cut run that ended, as the app is given it. `exit` is the command's exit code, `:timeout`, or
  `{:unknown, why}` in the words of the run's end. `fetched` are the `--fetch` paths, when they came.
  `data` is its `--data` text. `log` is a file with the job's whole log, or why it could not be read:
  the file goes once `results/2` answers.
  """
  @type run :: %{
          id: String.t(),
          exit: non_neg_integer | :timeout | {:unknown, String.t()},
          fetched: [String.t()],
          data: String.t(),
          log: {:ok, String.t()} | {:unknown, term}
        }
  @typedoc "What it waits for, as `hold_wait` takes it, or why it works."
  @type says :: {:waits, on :: map} | {:works, term} | {:unknown, term}

  @doc """
  Whether `command` only waits, and for what. `on` is a map as `hold_wait` takes it: `%{"run" =>
  id}`, or `%{"line" => pattern, "file" => path}`.

  `processes` are all of the command's, a parent before its children, with their arguments as `ps`
  gives them. `runs` are the runs on other hosts whose `caf-run` client is one of them. It runs in a
  process of its own, #{@cut} ms at most. One that hangs, raises or answers anything else says
  nothing, and the command holds the move.
  """
  @callback cut(command, opts :: term) :: {:waits, on :: map} | :works | {:unknown, term}

  @doc """
  Writes the results of a run whose script a move cut, as that script would have. It has 5 minutes
  from the run's end. `text` is one line of 500 bytes at most, which the agent reads as it wakes.

  The script wrote no result before its `caf-run` client exited: the app promises that. What it wrote
  earlier, such as a part of the log, `results/2` puts right. A restart of the framework may run it a
  second time for one run. An app that has no such results leaves it out.
  """
  @callback results(run, opts :: term) :: :ok | {:ok, text :: String.t()} | {:unknown, term}
  @optional_callbacks results: 2

  @doc """
  Why `module` cannot say which commands wait, or nil.

      iex> CodingAgentFramework.Backgrounds.Cuts.problem(Enum)
      {:not_cuts, Enum}
  """
  @spec problem(module) :: nil | term
  def problem(module) when is_atom(module) do
    if not (Code.ensure_loaded?(module) and function_exported?(module, :cut, 2)),
      do: {:not_cuts, module}
  end

  @doc """
  The config's `cuts` as the function of a cut run that writes its results, or nil when its module
  has no `results/2`.

      iex> CodingAgentFramework.Backgrounds.Cuts.results(nil)
      nil
  """
  @spec results({module, term} | nil) :: (run -> term) | nil
  def results(nil), do: nil

  def results({module, opts}) do
    if Code.ensure_loaded?(module) and function_exported?(module, :results, 2),
      do: &module.results(&1, opts)
  end

  @doc """
  The framework's own check of `on`: `callers` are the command's clients, `"<pid> <start>"` each,
  and `runs` what `Runs.Follow.called/2` says of them.

      iex> alias CodingAgentFramework.Backgrounds.Cuts
      iex> run = %{id: "run-7", caller: "42 t", state: "sent", said: :open}
      iex> Cuts.check(%{"run" => "run-7"}, ["42 t"], [run])
      {:waits, %{"run" => "run-7"}}
      iex> Cuts.check(%{"run" => "run-7"}, ["42 t"], [%{run | state: "queued"}])
      {:works, {:run, "queued"}}
      iex> Cuts.check(%{"run" => "run-7"}, ["42 t", "43 t"], [run])
      {:works, :clients}
      iex> Cuts.check(%{"line" => "done", "file" => "/tmp/log"}, ["42 t"], [run])
      {:works, :clients}
      iex> Cuts.check(%{"line" => "done", "file" => "/tmp/log"}, [], [])
      {:waits, %{"line" => "done", "file" => "/tmp/log"}}
  """
  @spec check(term, [String.t()], [map]) :: says
  def check(%{"run" => id} = on, [caller], runs) do
    case Enum.find(runs, &(&1.id == id and &1.caller == caller)) do
      %{state: "sent", said: :open} -> {:waits, on}
      %{said: :canceled} -> {:works, {:run, "canceled"}}
      %{state: state} -> {:works, {:run, state}}
      nil -> {:works, {:not_its_run, id}}
    end
  end

  def check(%{"run" => _id}, _callers, _runs), do: {:works, :clients}

  def check(%{} = on, callers, _runs) when not is_struct(on) and on != %{},
    do: if(callers == [], do: {:waits, on}, else: {:works, :clients})

  def check(other, _callers, _runs), do: {:unknown, {:cut, {:bad, other}}}

  @doc """
  What each of `commands` does, as one read of the host shows it: `{:ok, %{task => says}}`, within
  `ms`. `c` has `procs`, `files`, `runs` and `cuts`; each command its `task`, `tool_use_id`,
  `known`, `boot` and `guards`. `Backgrounds.waiting/4` calls it, and says more.
  """
  @spec waiting(map, [map], non_neg_integer) :: {:ok, %{String.t() => says}} | {:unknown, term}
  def waiting(c, commands, ms) do
    until = now() + ms

    with {:ok, {:ok, facts}} <- Bounded.run(fn -> facts(c, commands) end, ms) do
      {asked, said} = Enum.split_with(facts, &(&1.says == :ask))
      asks = for f <- asked, do: fn -> ask(c.cuts, f) end
      answers = Bounded.all(asks, min(@cut, max(until - now(), 0)))
      app = for {f, answer} <- Enum.zip(asked, answers), do: {f.task, app(answer, f)}
      {:ok, Map.new(app ++ for(f <- said, do: {f.task, f.says}))}
    else
      {:ok, {:unknown, why}} -> {:unknown, why}
      {:unknown, why} -> {:unknown, why}
    end
  end

  defp facts(c, commands) do
    with {:ok, read} <- Processes.read(c.procs, [], c.files),
         found = for(k <- commands, do: {k, Tree.find(read, k.known, k.boot, k.guards)}),
         {:ok, runs} <- runs(c, for({_, tree} <- found, caller <- Stop.callers(tree), do: caller)),
         {:ok, args} <- args(c, for({_, tree} <- found, held <- tree.down, do: held)) do
      {:ok, for({command, tree} <- found, do: fact(c, command, tree, read, runs, args))}
    end
  end

  defp runs(_c, []), do: {:ok, []}

  defp runs(c, callers) do
    with {:unknown, why} <- c.runs.(callers), do: {:unknown, {:runs, why}}
  end

  # Only the app is given them.
  defp args(%{cuts: nil}, _held), do: {:ok, %{}}
  defp args(_c, []), do: {:ok, %{}}
  defp args(c, held), do: Processes.args(c.procs, held)

  defp fact(c, command, tree, read, runs, args) do
    callers = Stop.callers(tree)
    runs = for run <- runs, run.caller in callers, do: run

    # One with no arguments ended between the two reads.
    processes =
      for %{pid: pid, start: start} <- tree.down,
          text = args[pid],
          do: %{pid: pid, ppid: read.procs[pid].ppid, start: start, args: text}

    fact = %{task: command.task, callers: callers, runs: runs, processes: processes}
    Map.put(fact, :says, own(c, command, tree, fact))
  end

  # The framework's own rule, or `:ask` for the app's.
  defp own(c, command, tree, fact) do
    id = command.tool_use_id && "run-" <> command.tool_use_id

    cond do
      tree.spared != [] -> {:works, {:protected, tree.spared}}
      tree.down == [] -> {:unknown, :ended}
      Enum.any?(fact.runs, &(&1.id == id)) -> check(%{"run" => id}, fact.callers, fact.runs)
      c.cuts == nil -> {:works, :undeclared}
      true -> :ask
    end
  end

  defp ask({module, opts}, fact) do
    runs = for run <- fact.runs, do: Map.take(run, [:id, :state, :data])
    module.cut(%{task: fact.task, processes: fact.processes, runs: runs}, opts)
  end

  defp app({:ok, {:waits, on}}, fact), do: check(on, fact.callers, fact.runs)
  defp app({:ok, :works}, _fact), do: {:works, :declared}
  defp app({:ok, {:unknown, why}}, _fact), do: {:unknown, {:cut, why}}
  defp app({:ok, other}, _fact), do: {:unknown, {:cut, {:bad, other}}}
  defp app({:unknown, why}, _fact), do: {:unknown, {:cut, why}}

  defp now, do: System.monotonic_time(:millisecond)
end
