defmodule CodingAgentFramework.HostSeats.Moves do
  @moduledoc """
  The process of an instance that moves the rows of `CodingAgentFramework.HostSeats` (F-891, unit 7e;
  `model/tla/HostSeat.tla` and `model/tla/HostGit.tla`). It takes a start that waits up to its order: it
  sends trunk and the start's base to the host, makes the worktree there, and writes the order. It fetches
  what the agent committed, and after its end releases the branch and removes the worktree.

  Each host has a pass of its own, in a task with its own connection to the store, and at most one at a
  time. So a host that is off or slow holds up its own starts alone, and never one on this machine. A pass
  takes the starts of its host one by one, the oldest first. One that can't go on says why in its row
  (`HostSeats.waits/3`), and the pass goes on with the next, which may then take the free seat.

  A start whose process is gone waits for its one resume, in the seat it has. It goes on in the worktree that is
  there. So in place of the push and the worktree, the tree's new use gets its number here
  (`Starts.again/2`), and the host marks it (`HostGit.use_again/3`). When the host answers that the tree is
  gone, nothing is left to go on in, and the start is over (`HostSeats.tree_gone/2`).

  Before anything goes to the host, the pass asks whether the start could be ordered now. So one that
  waits for a seat, for the node's build or for the end of quiet hours has nothing there.

  After the starts that wait, the pass does the steps of git that others are due (`HostSeats.due/2`): the fetch
  after a turn, after an end and after a person's word, then the release and the removal. They go on in quiet
  hours, and whatever commit the node runs. What holds one up is `stuck` in its row. A host that has lost the
  commit, or refuses a removal, is not asked again by itself: that waits for a person.

  A pass begins when the process starts, at `look/2`, and every `every:` ms for each host with a start that
  waits or is due a step. That is also how a step that failed is tried again. Each step does nothing when it was
  done before.

  Every `every:` ms it also writes what a person has to see to the `Watch` (`HostSeats.Symptoms`), in a task of
  its own.

  A store that is busy, or can't be opened, ends neither this process nor a pass. One line is logged. The step
  stays owed, and is tried again after `every:`. This process itself never opens the store, so its start
  waits for nothing. Any other raise is a fault and ends the pass with its report. The starts behind that
  one get their turn in no pass until it is fixed, or until that start is stopped.

  Options:

    * `path:`, the instance's store file, and `commit:`, the app's build;
    * `runs_with:`, the app's own, compared with the one that a node told (`HostSeats.order/3`);
    * `every:`, in ms;
    * `watch:`, the instance's `Watch`;
    * `host:`, `fun.(name)`, what is known of a host now. It runs in the pass, twice for each start: first,
      and again right before the order. It answers `{:ok, t:host/0}`, or a refusal or an unknown, which the
      start then waits for;
    * `closed:`, `fun.(name)`, why the host takes no new work now (`t:closed/0`), or nil. It is asked before each
      `host:` for a start, so nothing goes to a host that is off or sleeps. The start waits with that reason. The
      steps after a turn or an end do not ask it;
    * `first:`, `fun.(row)`, the message a resume begins with, as `%{"uuid" => …, "text" => …}`. It runs in the
      pass, and is the framework's own word to go on. It should hold nothing that a log may not;
    * `notify:`, `fun.(cue)`, gets `host_agents:<host>` for each start whose row changed. It gets
      one with no ids for each host at the start of this process, and for the host of a pass that ended early: the
      cue of a row that was written then may never have gone out. Do not call `look/2` at a cue from here: a pass
      that always ends early would begin again at once;
    * `timeout:`, in ms, the bound of each step of git.

  The brief of a start stays in the store: the order is built in the link's process. So neither
  this process nor a pass holds it, and a crash of either can't print it.
  """
  use GenServer

  require Logger

  alias CodingAgentFramework.{HostGit, HostSeats, Link, Store}
  alias CodingAgentFramework.HostGit.Starts
  alias CodingAgentFramework.HostSeats.Symptoms

  # The characters kept of each text in a reason.
  @words 500

  @typedoc """
  A host as it is now: its `cap`, the commit its `node` runs or nil when it is not heard, the `runs_with` that
  the node told, if any, its `link`, and each project's place there, by the project's name.
  """
  @type host :: %{
          cap: pos_integer,
          node: String.t() | nil,
          runs_with: String.t() | nil,
          link: GenServer.server(),
          projects: %{String.t() => HostGit.at()}
        }

  @typedoc "Why a host takes no new work now: a person holds it, its quiet hours until a time in ms, or neither was read."
  @type closed :: {:held, term} | {:quiet, integer | nil} | {:unknown, term}

  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc """
  Something about `host` changed: a start was asked, its node was heard, a seat is free, a turn ended, an end was
  told, a person gave their word. A pass begins, or
  one more after the one that runs.
  """
  @spec look(GenServer.server(), String.t()) :: :ok
  def look(server, host), do: GenServer.cast(server, {:look, host})

  @doc """
  Where `project` is on `host`, as `CodingAgentFramework.HostGit` takes it, and the bound of one git step there: what
  `HostSeats.Acts.choose/5` needs. The host is asked in the caller's process.
  """
  @spec place(GenServer.server(), String.t(), String.t()) ::
          {:ok, HostGit.at(), pos_integer} | {:refused, term} | {:unknown, term}
  def place(server, host, project) do
    {now, timeout} = GenServer.call(server, :place)

    with {:ok, %{projects: projects}} <- now.(host) do
      case projects do
        %{^project => at} -> {:ok, at, timeout}
        _ -> {:refused, {:no_project, project}}
      end
    end
  catch
    :exit, _ -> {:unknown, :no_answer}
  end

  @doc """
  What it reads, for `Cues`: a host that a person holds or releases, and a quiet window lifted or resumed.
  """
  @spec reads() :: %{topics: [String.t()], cue: (pid, map -> :ok)}
  def reads, do: %{topics: ["scheduler"], cue: &GenServer.cast(&1, {:scheduler, &2})}

  @impl true
  def init(opts) do
    every = Keyword.fetch!(opts, :every)
    keys = [:path, :commit, :runs_with, :closed, :host, :first, :notify, :timeout, :watch]
    given = for key <- keys, into: %{}, do: {key, Keyword.fetch!(opts, key)}
    {:ok, tasks} = Task.Supervisor.start_link()
    # `list` is the task that reads which hosts have a start that waits or is due a step.
    # `signs` is the one that writes the symptoms.
    s = %{given: given, tasks: tasks, every: every, first: true, list: nil, signs: nil, busy: %{}}
    {:ok, s, {:continue, :all}}
  end

  @impl true
  def handle_continue(:all, s), do: {:noreply, all(s)}

  @impl true
  def handle_call(:place, _from, %{given: given} = s),
    do: {:reply, {given.host, given.timeout}, s}

  @impl true
  def handle_cast({:look, host}, s), do: {:noreply, pass(s, host)}
  def handle_cast({:scheduler, %{host: host}}, s), do: {:noreply, pass(s, host)}
  # A lease or the pressure changed.
  def handle_cast({:scheduler, _cue}, s), do: {:noreply, s}

  @impl true
  def handle_info(:all, s), do: {:noreply, all(s)}

  def handle_info({ref, :passed}, s) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, ended(s, ref)}
  end

  def handle_info({ref, {:hosts, hosts}}, %{list: ref} = s) do
    Process.demonitor(ref, [:flush])
    {:noreply, Enum.reduce(hosts, %{s | list: nil}, &pass(&2, &1))}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{list: ref} = s) do
    Logger.error("host seats: the starts that wait were not read")
    {:noreply, %{s | list: nil}}
  end

  def handle_info({ref, :signs}, %{signs: ref} = s) do
    Process.demonitor(ref, [:flush])
    {:noreply, %{s | signs: nil}}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{signs: ref} = s) do
    Logger.error("host seats: the symptoms were not written")
    {:noreply, %{s | signs: nil}}
  end

  # The reason is in the task's own crash report.
  def handle_info({:DOWN, ref, :process, _pid, _reason}, s) do
    for {host, %{ref: ^ref}} <- s.busy do
      Logger.error("host seats: the pass of #{host} ended early")
      s.given.notify.(all_of(host))
    end

    {:noreply, ended(s, ref)}
  end

  defp all(s) do
    Process.send_after(self(), :all, s.every)
    s = if s.list, do: s, else: %{s | list: list(s), first: false}
    if s.signs, do: s, else: %{s | signs: signs(s)}
  end

  defp signs(%{tasks: tasks, given: %{path: path, watch: watch}}) do
    task =
      Task.Supervisor.async_nolink(tasks, fn ->
        stored(path, "the symptoms", fn db ->
          with {_, why} <- Symptoms.write(db, watch), do: later("the symptoms", inspect(why))
        end)

        :signs
      end)

    task.ref
  end

  defp all_of(host), do: %{topic: "host_agents:#{host}"}

  defp list(%{tasks: tasks, first: first?, given: %{path: path, notify: notify}}) do
    task =
      Task.Supervisor.async_nolink(tasks, fn ->
        read = fn db ->
          if first?, do: Enum.each(HostSeats.hosts(db), &notify.(all_of(&1)))

          for row <- HostSeats.waiting(db) ++ HostSeats.due(db), uniq: true, do: row.host
        end

        {:hosts, stored(path, "the starts that wait", read) || []}
      end)

    task.ref
  end

  # Runs `fun` on a connection of the task's own, which is closed with the task.
  defp stored(path, what, fun) do
    not_now(what, fn ->
      case HostSeats.open(path) do
        {:ok, db} -> fun.(db)
        {_, why} -> later(what, inspect(why))
      end
    end)
  end

  defp not_now(what, fun) do
    fun.()
  rescue
    busy in Store.Busy -> later(what, Exception.message(busy))
  end

  defp later(what, why) do
    Logger.warning("host seats: #{what}: not now, and tried again: #{why}")
    nil
  end

  # `again`: something changed while the pass ran, perhaps behind the rows it had read.
  defp pass(s, host) when is_map_key(s.busy, host), do: put_in(s.busy[host].again, true)

  defp pass(s, host) do
    given = s.given
    task = Task.Supervisor.async_nolink(s.tasks, fn -> starts(given, host) end)
    put_in(s.busy[host], %{ref: task.ref, again: false})
  end

  defp ended(s, ref) do
    case Enum.find(s.busy, fn {_host, busy} -> busy.ref == ref end) do
      {host, %{again: true}} -> pass(%{s | busy: Map.delete(s.busy, host)}, host)
      {host, _} -> %{s | busy: Map.delete(s.busy, host)}
      nil -> s
    end
  end

  # In the task.
  defp starts(given, host) do
    stored(given.path, "the starts for #{host}", fn db ->
      s = Map.put(given, :db, db)

      for %{host: ^host} = row <- HostSeats.waiting(db),
          do: not_now("the start of #{row.agent} on #{host}", fn -> start(s, row) end)

      for %{host: ^host} = row <- HostSeats.due(db),
          do: not_now("the work of #{row.agent} on #{host}", fn -> work(s, row) end)
    end)

    :passed
  end

  # One step after the other, each by the row as it is then.
  defp work(s, row) do
    case HostSeats.due(s.db, row.id) do
      nil ->
        :ok

      {:release, start} ->
        # Refused when its landing began meanwhile, which frees the branch itself.
        with {:ok, _} <- Starts.release(s.db, start.id), do: went(s, row)

      due ->
        with {:ok, host} <- step(:host, s.host.(row.host)),
             {:ok, place} <- place(host, row),
             :ok <- git(s, place, due) do
          went(s, row)
        else
          {:refused, {:waits, why}} -> stuck(s, row, why)
        end
    end
  end

  defp went(s, row) do
    cue(s, row)
    work(s, row)
  end

  defp stuck(s, row, why) do
    {:ok, now} = HostSeats.stuck(s.db, row.id, why)
    unless HostSeats.same_wait?(row.stuck, now.stuck), do: cue(s, row)
  end

  # `start` was read before the fetch began, so a word that came after it gets a fetch of its own.
  defp git(s, place, {:fetch, start, asked}) do
    case HostGit.fetch(place, start, timeout: s.timeout) do
      {:ok, commit} ->
        {:ok, now} = Starts.fetched(s.db, start.id, commit, start)
        fetched(s, start, asked, moved(now))

      {:refused, why} when why in [:gone, :not_made] or elem(why, 0) in [:lost, :no_branch] ->
        {:ok, _} = Starts.fetched(s.db, start.id, :lost)
        fetched(s, start, asked, {:lost, why})

      other ->
        step(:fetch, other)
    end
  end

  defp git(s, place, {:remove, start}) do
    case Starts.removing(s.db, start.id) do
      {:ok, start} -> removed(s, start, HostGit.remove(place, start, timeout: s.timeout))
      # It is to go on, or has no end any more.
      refused -> step(:remove, refused)
    end
  end

  defp fetched(s, start, asked, stuck) do
    {:ok, _} = HostSeats.fetched(s.db, start.id, asked, stuck)
    :ok
  end

  defp moved(start) do
    case Starts.here(start) do
      {:refused, {:moved, %{told: told, fetched: got}}} -> {:moved, told, got}
      _here_or_no_end -> nil
    end
  end

  defp removed(s, start, {:ok, _ignored}), do: removed(s, start, :gone, nil)

  # The host looked and left all as it is. After any other answer the removal stays asked.
  defp removed(s, start, {:refused, why})
       when why in [:detached, :live] or
              elem(why, 0) in [:dirty, :moved, :on, :used, :no_branch, :path],
       do: removed(s, start, :refused, {:kept, why})

  defp removed(_s, _start, other), do: step(:remove, other)

  defp removed(s, start, answer, stuck) do
    {:ok, _} = Starts.removed(s.db, start.id, answer)
    {:ok, _} = HostSeats.stuck(s.db, start.id, stuck)
    :ok
  end

  defp start(s, row) do
    case up(s, row) do
      {:ok, _numbers} ->
        cue(s, row)

      {:refused, {:waits, why}} ->
        waits(s, row, why)

      {:refused, :tree_gone} ->
        with {:ok, _} <- HostSeats.tree_gone(s.db, row.id), do: cue(s, row)

      # It was stopped or given up meanwhile.
      {:refused, {:state, _}} ->
        :ok
    end
  end

  defp waits(s, row, why) do
    case HostSeats.waits(s.db, row.id, why) do
      {:ok, now} -> unless HostSeats.same_wait?(row.reason, now.reason), do: cue(s, row)
      # The link's answer was lost, and the order is written all the same.
      {:refused, {:state, "ordered"}} -> cue(s, row)
      {:refused, _} -> :ok
    end
  end

  defp cue(s, row), do: s.notify.(%{topic: "host_agents:#{row.host}", ids: [row.agent]})

  defp up(s, %{id: id} = row) do
    with {:ok, host} <- host(s, row),
         :ok <- HostSeats.ready(s.db, id, at(s, host)),
         {:ok, place} <- place(host, row),
         {:ok, _} <- HostSeats.prepare(s.db, id),
         :ok <- tree(s, place, row),
         # The git may have taken minutes.
         {:ok, host} <- host(s, row) do
      at = if row.resumed, do: Map.put(at(s, host), :first, s.first.(row)), else: at(s, host)
      written = Link.write(host.link, &HostSeats.order(&1, id, at))

      # A link takes its calls in turn. Once it answers this one, the write was done or never will be.
      if match?({:unknown, _}, written), do: Link.status(host.link)
      step(:order, written)
    end
  end

  defp host(s, row) do
    case s.closed.(row.host) do
      nil -> step(:host, s.host.(row.host))
      {:unknown, _} = unread -> step(:open, unread)
      why -> {:refused, {:waits, why}}
    end
  end

  defp at(s, host) do
    at = %{cap: host.cap, node: host.node, commit: s.commit}
    if host.runs_with, do: Map.put(at, :runs_with, {host.runs_with, s.runs_with}), else: at
  end

  defp place(%{projects: projects}, %{project: name}) do
    with :error <- Map.fetch(projects, name), do: {:refused, {:waits, {:no_project, name}}}
  end

  defp tree(s, place, %{id: id, resumed: false}), do: made(s, place, Starts.get(s.db, id))

  defp tree(s, place, %{id: id}) do
    case Starts.again(s.db, id) do
      {:ok, %{again: "marked"}} -> :ok
      {:ok, start} -> marked(s, place, start)
      # The host said so before, and the store was busy when the start was to be over.
      {:refused, {:removal, "gone"}} -> {:refused, :tree_gone}
      {:refused, {:held, other}} -> step(:again, {:refused, {:held, other.id}})
      refused -> step(:again, refused)
    end
  end

  defp marked(s, place, start) do
    case HostGit.use_again(place, start, timeout: s.timeout) do
      :ok -> answered(s, start, :marked)
      {:refused, :gone} -> with :ok <- answered(s, start, :gone), do: {:refused, :tree_gone}
      other -> step(:mark, other)
    end
  end

  defp answered(s, start, answer) do
    case Starts.marked(s.db, start.id, {start.use, answer}) do
      {:ok, _} -> :ok
      # It was stopped while the host answered.
      {:refused, :not_again} -> {:refused, {:state, "over"}}
    end
  end

  defp made(s, place, start) do
    opts = [timeout: s.timeout]

    with {:ok, _} <- step(:checkout, HostGit.checkout(place, opts)),
         {:ok, _} <- step(:push_trunk, trunk(place, opts)),
         {:ok, _} <- step(:push_base, HostGit.push_base(place, start, opts)),
         {:ok, _} <- step(:make, HostGit.make(place, start, opts)),
         do: :ok
  end

  # The host has a newer trunk already, from another push.
  defp trunk(place, opts) do
    with {:refused, {:rejected, _}} <- HostGit.push_trunk(place, opts), do: {:ok, :newer}
  end

  defp step(_name, {:ok, _} = ok), do: ok
  defp step(_name, {:refused, {:waits, _}} = waits), do: waits
  defp step(:order, {:refused, {:state, _}} = over), do: over
  defp step(name, {kind, reason}), do: {:refused, {:waits, {name, kind, short(reason)}}}

  # What a process ended with may hold its last call's arguments, an order's body too. Its own report says it.
  defp short({:exit, _reason}), do: :exit

  # What a program printed, for a row that a person reads: its end, where the error is.
  defp short(reason) when is_tuple(reason),
    do: reason |> Tuple.to_list() |> Enum.map(&short/1) |> List.to_tuple()

  defp short(text) when is_binary(text) do
    text = String.replace_invalid(text)
    if String.length(text) > @words, do: String.slice(text, -@words, @words), else: text
  end

  defp short(other), do: other
end
