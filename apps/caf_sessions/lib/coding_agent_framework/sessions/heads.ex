defmodule CodingAgentFramework.Sessions.Heads do
  @moduledoc """
  When a node reads the commit that a run left its branch at, and tells it: the `head` fact (F-891;
  `model/tla/HostGit.tla`, rule 8). Pure. `Sessions.Node` asks the host, and stores what comes of it
  in the agent's `told` row.

  A process that a run started may outlive the run, and commit. So the branch is read only once no
  process is left in the group of any run in that worktree, those of earlier runs too. `gone` does not
  wait for that: a process left behind holds up no resume. A process that left its group is not seen
  here.

  The body has the `run`, the key of the order that began it, and one of:

  - `commit`, with `branches`, the checkout's other branches as `[name, commit]`, and `more`, how many
    of them are not listed;
  - `reason`, with `final: true`: the branch or its worktree is not there, so no commit will come;
  - `held`, the processes that are left, or `reason`, and `since`, wall-clock ms: the commit did not
    come for a minute. It is told once. The node goes on asking, once a minute from then on, and tells
    the commit after all.

  It keeps in `told`: `run`, the last run whose process may have worked in the worktree; `groups`, the
  process groups of the runs there; `late`, since when the commit is awaited; and `head`, the run whose
  commit was told.

      iex> alias CodingAgentFramework.Sessions.Heads
      iex> order = %{fence: 1, body: %{"start_id" => 7, "project" => "app", "branch" => "fix"}}
      iex> told = Heads.began(%{}, order, "5f:1:1", "boot-1")
      iex> read = %{commit: "c0ffee", branches: [], more: 0}
      iex> {[fact], told} = Heads.answered(told, "app-fix", {:ok, read}, 0)
      iex> {fact.kind, fact.body["commit"], Heads.owed(told)}
      {"head", "c0ffee", nil}
  """

  alias CodingAgentFramework.Sessions.Facts
  alias CodingAgentFramework.Store

  # A build that ends with its agent takes less, so an end that goes well tells one fact.
  @late 60_000

  @type run :: %{optional(String.t()) => term}
  @typedoc "What the host answered: the branch, the processes left, or why neither."
  @type answer ::
          {:ok, %{commit: String.t(), branches: [{String.t(), String.t()}], more: integer}}
          | {:ok, [map]}
          | {:refused | :unknown, term}

  @doc """
  A start was settled whose process ran, or may have. `key` is `Orders.key/2` and `boot` the boot it
  began under. The groups of the runs before it stay when the worktree is the same.
  """
  @spec began(Facts.told(), map, String.t(), String.t()) :: Facts.told()
  def began(told, order, key, boot) do
    run =
      order.body
      |> Map.take(~w(start_id project branch))
      |> Map.merge(%{"key" => key, "fence" => order.fence, "boot" => boot})

    same? = told["run"] != nil and told["run"]["start_id"] == run["start_id"]
    told = if same?, do: told, else: Map.delete(told, "groups")
    told |> Map.delete("late") |> Map.put("run", run)
  end

  @doc """
  Notes the group of the run that `now`'s row holds, once it is over. The next start writes over the
  row, so it is noted before that start's mark. `now` is as in `Facts.due/2`.
  """
  @spec ended(Facts.told(), map) :: Facts.told()
  def ended(
        %{"run" => %{"key" => key} = run} = told,
        %{row: %{start_order: key, pid: pid} = row} = now
      )
      when pid != nil do
    group = [pid, row.proc_start, run["boot"]]
    groups = told["groups"] || []

    if Facts.over?(now) and told["head"] != key and group not in groups,
      do: Map.put(told, "groups", groups ++ [group]),
      else: told
  end

  def ended(told, _now), do: told

  @doc "The run whose commit is still to be told, or nil."
  @spec owed(Facts.told()) :: run | nil
  def owed(%{"run" => %{"key" => key}, "head" => key}), do: nil
  def owed(told), do: told["run"]

  @doc "The run whose commit can be read now: nothing of the agent runs, and no order was begun."
  @spec due(Facts.told(), map) :: run | nil
  def due(told, now), do: if(not now.open? and Facts.over?(now), do: owed(told))

  @doc """
  Whether it is too early to ask again for a run whose `last` ask was at `at`: before `again` ms, and
  before a minute once it was told what holds the commit up. A build's daemon may stay in the group for
  good, and each ask lists every process of the host. A new run has a key of its own, so it is asked for
  at once.

      iex> alias CodingAgentFramework.Sessions.Heads
      iex> told = %{"run" => %{"key" => "5f:1:1"}, "late" => 0}
      iex> last = %{key: "5f:1:1", at: 70_000}
      iex> for told <- [told, %{told | "late" => [0]}], do: Heads.early?(told, last, 75_000, 5_000)
      [false, true]
      iex> Heads.early?(%{told | "late" => [0]}, last, 130_000, 5_000)
      false
  """
  @spec early?(Facts.told(), map | nil, integer, pos_integer) :: boolean
  def early?(%{"run" => %{"key" => key}} = told, %{key: key, at: at}, now, again) do
    wait = if is_list(told["late"]), do: @late, else: again
    # A clock that was set back makes nobody wait longer.
    now >= at and now - at < wait
  end

  def early?(_told, _last, _now, _again), do: false

  @doc "The groups to look for under this boot, each its leader's pid and start time."
  @spec groups(Facts.told(), String.t()) :: [{pos_integer, String.t()}]
  def groups(told, boot), do: for([pid, start, ^boot] <- told["groups"] || [], do: {pid, start})

  @doc "The facts that an answer makes due, and what is told once they are stored."
  @spec answered(Facts.told(), String.t(), answer, integer) :: {[Facts.fact()], Facts.told()}
  def answered(told, agent, answer, now) do
    case owed(told) do
      # A write whose own answer was lost stored it.
      nil -> {[], told}
      run -> answered(told, fact(agent, run), run, answer, now)
    end
  end

  defp answered(told, fact, run, {:ok, %{commit: commit} = read}, _now) do
    branches = for {name, at} <- read.branches, do: [name, at]
    {[fact.(%{"commit" => commit, "branches" => branches, "more" => read.more})], over(told, run)}
  end

  defp answered(told, fact, run, {:refused, reason}, now) do
    if final?(reason),
      do: {[fact.(%{"reason" => Store.text(reason), "final" => true})], over(told, run)},
      else: wait(told, fact, %{"reason" => Store.text(reason)}, now)
  end

  defp answered(told, fact, _run, {:unknown, reason}, now),
    do: wait(told, fact, %{"reason" => Store.text(reason)}, now)

  defp answered(told, fact, _run, {:ok, left}, now) when is_list(left) do
    held = for p <- Enum.take(left, 10), do: %{"pid" => p.pid, "name" => p.name}
    wait(told, fact, %{"held" => held}, now)
  end

  defp final?(reason) when reason in [:gone, :not_made], do: true
  defp final?({why, _}) when why in [:no_branch, :lost], do: true
  defp final?(_reason), do: false

  defp over(told, run),
    do: told |> Map.drop(["groups", "late"]) |> Map.put("head", run["key"])

  # `late` is the time of the first answer, then `[time]` once it was told.
  defp wait(told, fact, why, now) do
    case told["late"] do
      nil -> {[], Map.put(told, "late", now)}
      [_] -> {[], told}
      since when now - since < @late -> {[], told}
      since -> {[fact.(Map.put(why, "since", since))], Map.put(told, "late", [since])}
    end
  end

  defp fact(agent, run) do
    fn body ->
      %{agent: agent, kind: "head", fence: run["fence"], body: Map.put(body, "run", run["key"])}
    end
  end
end
