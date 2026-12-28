defmodule CodingAgentFramework.Grants do
  @moduledoc """
  Who may act on whom, by the tree's edges (`docs/design.md`, "Agents working together";
  `model/tla/Team.tla`: `Edge`, `MayFix`, `MayFixService` and `MayHand`). A pure module: it
  starts no process.

  **The tree** is read from what holds it at each check, never kept past the request that asked
  (`read/1`): `tree` is a function the
  embedding app hands `new/1`, of no arguments, that answers one map per agent the framework
  holds, `%{name: String.t(), project: String.t(), parent: String.t() | nil}`: `Sessions`'
  tree, one function of its agent rows (`Sessions.Agents.read_edges/1`), which the `Tracker`
  folds by the same rule. Main sessions are the entries with no parent (`parent: nil`, a
  root): every main session is an agent row of kind `main`. The checks read only `name` and
  `parent`; a name the tree does not hold, a parent with no entry of its own among them, is
  `{:refused, {:unknown_agent, name}}`.

  A name with two parents has no edge: a check that names it is
  `{:refused, {:two_parents, name}}`, and all other checks go on as if it were not there.

  An agent on another host (F-891) has the same edges as one here. Its entry has `on_host:`, the
  host's name, which `on_host/2` answers. Its rows are read with the others in one statement
  (`HostSeats.edges/2`).

  **The operator** (`docs/design.md`, "Concepts"): a person or the app acting on agents from
  outside the tree, under a name the embedding app gives `new/2` (`operator:`). It is a parent
  of every main session and so of every agent: it messages, reads and fixes any agent, and fixes
  any service, through the same checks and claims as a parent. It owns nothing: it starts no
  service and is handed none, and no agent messages it. Its name is reserved: a tree that names
  an agent with it refuses every check with `{:refused, {:reserved, name}}`.

  **The checks** answer `:ok` or `{:refused, reason}`, the reason naming the rule:

  | Check | Rule | Reason |
  |---|---|---|
  | `may_message?/3` | the operator to any agent; a main session to its delegates and the other main sessions; a delegate to its parent | `:along_edges` |
  | `may_read?/3` (`look`, `transcript`) | the target itself, its parent, its children, for a main session the other main sessions, and the operator | `:close_read_along_edges` |
  | `may_fix?/4` | a parent on its own child; the operator on any agent; a heal (`:move`, `:resume`) by the agent itself or any main session | `:no_self_fix`, `:main_fixed_by_operator_only`, `:only_parent_fixes` |
  | `may_start_delegate?/3` | a main session, for itself; the operator, for any main session | `:main_session_only`, `:parent_or_operator` |
  | `may_start_main?/2` | a main session, or the operator | `:main_session_only` |
  | `main_project/2` (`merge`) | a main session alone, not the operator; answers its project | `:not_main` |
  | `may_use?/2` | any agent the tree holds, and the operator | `{:unknown_agent, name}` |
  | `may_call?/3` (an app's tool) | an agent whose role and project its scope holds, and the operator | `:out_of_scope` |
  | `may_start_service?/2` | any agent the tree holds | `{:unknown_agent, name}`, `:operator_owns_nothing` |
  | `may_fix_service?/3` | the service's owner, the owner's parent, or the operator | `:service_fixed_by_owner_or_parent` |
  | `project_mains/2` | the main sessions of a project, for a service with no owner | none |
  | `may_hand?/4` | the owner, to its parent or a child | `:handed_by_owner`, `:handed_along_edge` |

  A fix's claim, the other half of its job, is a row in `CodingAgentFramework.Acts`.

      iex> tree = fn -> [%{name: "app-main", project: "app", parent: nil},
      ...>   %{name: "app-fix", project: "app", parent: "app-main"}] end
      iex> grants = CodingAgentFramework.Grants.new(tree)
      iex> CodingAgentFramework.Grants.may_message?(grants, "app-fix", "app-main")
      :ok
      iex> CodingAgentFramework.Grants.may_fix?(grants, "app-fix", "app-main")
      {:refused, :main_fixed_by_operator_only}
  """

  @enforce_keys [:tree]
  defstruct [:tree, :operator, :held]

  @type t :: %__MODULE__{tree: (-> [map]), operator: String.t() | nil, held: map | nil}
  @type answer :: :ok | {:refused, term}

  # `Mailbox`'s sender of a notice; the operator is not the framework.
  @framework "framework"

  # The acts that put an agent back to work and end nothing (`Team.tla`'s Heals, F-685).
  @heals [:move, :resume]

  @doc """
  The `Grants` that reads `tree` at each check. Option `operator:`, the operator's name, a
  non-empty string other than `"framework"`; with none, there is no operator.

      iex> grants = CodingAgentFramework.Grants.new(fn -> [] end, operator: "operator")
      iex> CodingAgentFramework.Grants.operator(grants)
      "operator"
  """
  @spec new((-> [map]), keyword) :: t
  def new(tree, opts \\ []) when is_function(tree, 0) do
    operator = Keyword.get(opts, :operator)

    unless is_nil(operator) or (is_binary(operator) and operator not in ["", @framework]),
      do:
        raise(
          ArgumentError,
          "operator: a name other than #{@framework}, got #{inspect(operator)}"
        )

    %__MODULE__{tree: tree, operator: operator}
  end

  @doc """
  `grants` with the tree read now, for a request that makes more than one check: each check of
  the answer asks that one reading. Keep it no longer than the request, since a later change of
  the tree is not in it. Reading it again answers it as it is.

      iex> tree = fn ->
      ...>   send(self(), :read)
      ...>   [%{name: "app-main", project: "app", parent: nil}]
      ...> end
      iex> grants = CodingAgentFramework.Grants.read(CodingAgentFramework.Grants.new(tree))
      iex> CodingAgentFramework.Grants.main_project(grants, "app-main")
      {:ok, "app"}
      iex> CodingAgentFramework.Grants.may_use?(grants, "app-main")
      :ok
      iex> Process.info(self(), :message_queue_len)
      {:message_queue_len, 1}
  """
  @spec read(t) :: t
  def read(%__MODULE__{held: nil} = grants), do: %{grants | held: fold(grants)}
  def read(%__MODULE__{} = grants), do: grants

  @doc """
  The other host that agent `name` is on, or nil for an agent of this host and for a name that the tree does
  not hold. It checks nothing: ask after the check, with the same reading (`read/1`).

      iex> tree = fn -> [%{name: "app-main", project: "app", parent: nil},
      ...>   %{name: "app-fix", project: "app", parent: "app-main", on_host: "box"}] end
      iex> grants = CodingAgentFramework.Grants.new(tree)
      iex> CodingAgentFramework.Grants.on_host(grants, "app-fix")
      "box"
      iex> CodingAgentFramework.Grants.on_host(grants, "app-main")
      nil
  """
  @spec on_host(t, String.t()) :: String.t() | nil
  def on_host(grants, name), do: read(grants).held.agents[name][:on_host]

  @doc "The operator's name, or nil when there is none."
  @spec operator(t) :: String.t() | nil
  def operator(%__MODULE__{operator: operator}), do: operator

  @doc "May `caller` message `target`? Along an edge of the tree only (`Team.tla`, `Edge`)."
  @spec may_message?(t, String.t(), String.t()) :: answer
  def may_message?(grants, caller, target) do
    check(grants, [caller, target], fn tree ->
      if edge?(tree, caller, target), do: :ok, else: {:refused, :along_edges}
    end)
  end

  @doc "May `caller` read `target` closely (`look`, `transcript`)? Along an edge, as a message."
  @spec may_read?(t, String.t(), String.t()) :: answer
  def may_read?(grants, caller, target) do
    check(grants, [caller, target], fn tree ->
      if caller == target or edge?(tree, caller, target),
        do: :ok,
        else: {:refused, :close_read_along_edges}
    end)
  end

  @doc """
  May `caller` take fix `act` on `target` (`:interrupt`, `{:answer, …}`, `:resume`, `:end`,
  `:move`, …)? As its parent, or as the operator, which is a parent of every main session
  (`Team.tla`, `MayFix`). A heal (`:move` or `:resume`, F-685) puts an agent back to work and
  ends nothing, so the system heals itself: any agent heals itself, and a main session heals
  any agent, another main session and that one's delegates included (`MayHeal`). Every other
  act keeps the parent's rule. The default act is one that is no heal.

      iex> tree = fn -> [%{name: "app-main", project: "app", parent: nil},
      ...>   %{name: "web-main", project: "web", parent: nil}] end
      iex> grants = CodingAgentFramework.Grants.new(tree)
      iex> CodingAgentFramework.Grants.may_fix?(grants, "web-main", "app-main", :move)
      :ok
      iex> CodingAgentFramework.Grants.may_fix?(grants, "web-main", "app-main", :interrupt)
      {:refused, :main_fixed_by_operator_only}
  """
  @spec may_fix?(t, String.t(), String.t(), term) :: answer
  def may_fix?(grants, caller, target, act \\ :fix) do
    check(grants, [caller, target], fn tree ->
      cond do
        act in @heals and (caller == target or main?(tree, caller)) -> :ok
        caller == target -> {:refused, :no_self_fix}
        operator?(tree, caller) -> :ok
        main?(tree, target) -> {:refused, :main_fixed_by_operator_only}
        child?(tree, target, caller) -> :ok
        true -> {:refused, :only_parent_fixes}
      end
    end)
  end

  @doc """
  May `caller` start a delegate of `parent` (`start_delegate`, `run_delegate`)? `parent` must be
  a main session: an entry with no parent, or a parent the tree names. A main session starts its
  own; the operator starts one under any main session.

      iex> grants = CodingAgentFramework.Grants.new(fn -> [%{name: "app-main", project: "app", parent: nil}] end, operator: "op")
      iex> CodingAgentFramework.Grants.may_start_delegate?(grants, "app-main")
      :ok
      iex> CodingAgentFramework.Grants.may_start_delegate?(grants, "op", "app-main")
      :ok
  """
  @spec may_start_delegate?(t, String.t(), String.t()) :: answer
  def may_start_delegate?(grants, caller, parent \\ nil) do
    parent = parent || caller

    check(grants, [caller, parent], fn tree ->
      cond do
        not main?(tree, parent) -> {:refused, :main_session_only}
        caller == parent or operator?(tree, caller) -> :ok
        true -> {:refused, :parent_or_operator}
      end
    end)
  end

  @doc """
  The project of main session `caller`, for an act only a main session takes on its own
  project (`merge`, F-481): `{:ok, project}`, or `{:refused, :not_main}` for a delegate and for
  the operator, which has no project.

      iex> tree = fn -> [%{name: "app-main", project: "app", parent: nil},
      ...>   %{name: "app-fix", project: "app", parent: "app-main"}] end
      iex> grants = CodingAgentFramework.Grants.new(tree, operator: "op")
      iex> for a <- ~w(app-main app-fix op), do: CodingAgentFramework.Grants.main_project(grants, a)
      [{:ok, "app"}, {:refused, :not_main}, {:refused, :not_main}]
  """
  @spec main_project(t, String.t()) :: {:ok, String.t()} | {:refused, term}
  def main_project(grants, caller) do
    check(grants, [caller], fn tree ->
      if main?(tree, caller),
        do: {:ok, tree.agents[caller][:project]},
        else: {:refused, :not_main}
    end)
  end

  @doc """
  May `caller` start a main session (`start_main`)? A main session or the operator; never a
  delegate, which works on its parent's work only.

      iex> grants = CodingAgentFramework.Grants.new(fn -> [%{name: "app-main", project: "app", parent: nil},
      ...>   %{name: "app-fix", project: "app", parent: "app-main"}] end, operator: "op")
      iex> CodingAgentFramework.Grants.may_start_main?(grants, "op")
      :ok
      iex> CodingAgentFramework.Grants.may_start_main?(grants, "app-fix")
      {:refused, :main_session_only}
  """
  @spec may_start_main?(t, String.t()) :: answer
  def may_start_main?(grants, caller) do
    check(grants, [caller], fn tree ->
      if main?(tree, caller) or operator?(tree, caller),
        do: :ok,
        else: {:refused, :main_session_only}
    end)
  end

  @doc """
  May `caller` start a service? Any agent the tree holds, a main session or a delegate; never
  the operator, which has no worktree for it to run in and owns nothing.
  """
  @spec may_start_service?(t, String.t()) :: answer
  def may_start_service?(grants, caller) do
    check(grants, [caller], fn tree ->
      if operator?(tree, caller), do: {:refused, :operator_owns_nothing}, else: :ok
    end)
  end

  @doc """
  May `caller` use a tool open to every agent the tree holds (`run`, `reload_tools`, `agents`, …)?
  The operator may too.

      iex> grants = CodingAgentFramework.Grants.new(fn -> [] end)
      iex> CodingAgentFramework.Grants.may_use?(grants, "nobody")
      {:refused, {:unknown_agent, "nobody"}}
  """
  @spec may_use?(t, String.t()) :: answer
  def may_use?(grants, caller), do: check(grants, [caller], fn _ -> :ok end)

  @doc """
  May `caller` see and call an app's tool of `scope` (`CodingAgentFramework.Extension`, F-154)?
  An agent whose role (`:main` for a main session, `:delegate` otherwise) and project the scope
  holds, else `{:refused, :out_of_scope}`; the operator always.

      iex> tree = fn -> [%{name: "app-main", project: "app", parent: nil},
      ...>   %{name: "app-fix", project: "app", parent: "app-main"}] end
      iex> grants = CodingAgentFramework.Grants.new(tree)
      iex> scope = %{roles: [:main], projects: :all}
      iex> {CodingAgentFramework.Grants.may_call?(grants, "app-main", scope),
      ...>  CodingAgentFramework.Grants.may_call?(grants, "app-fix", scope)}
      {:ok, {:refused, :out_of_scope}}
  """
  @spec may_call?(t, String.t(), %{roles: [atom], projects: :all | [String.t()]}) :: answer
  def may_call?(grants, caller, %{roles: roles, projects: projects}) do
    check(grants, [caller], fn tree ->
      role = if main?(tree, caller), do: :main, else: :delegate

      cond do
        operator?(tree, caller) -> :ok
        role in roles and (projects == :all or tree.agents[caller][:project] in projects) -> :ok
        true -> {:refused, :out_of_scope}
      end
    end)
  end

  @doc """
  The parent of `name`, to whom a kept service goes when its owner ends: `{:ok, parent}` for a
  delegate, `{:refused, :main_has_no_parent}` for a main session.
  """
  @spec parent(t, String.t()) :: {:ok, String.t()} | {:refused, term}
  def parent(grants, name) do
    check(grants, [name], fn tree ->
      case tree.agents[name] do
        %{parent: parent} when is_binary(parent) -> {:ok, parent}
        _ -> {:refused, :main_has_no_parent}
      end
    end)
  end

  @doc """
  The main session at the root of agent `name`'s tree, with that main session's project (the
  agent's own when the root has no entry): `{:ok, %{main: main, project: project}}`. A main
  session is its own root. The operator is no agent, `{:refused, {:not_an_agent, name}}`, and a
  tree whose parents loop is `{:refused, {:cycle, name}}`.

      iex> tree = fn -> [%{name: "app-main", project: "app", parent: nil},
      ...>   %{name: "app-fix", project: "app", parent: "app-main"},
      ...>   %{name: "app-fix-sub", project: "app", parent: "app-fix"}] end
      iex> grants = CodingAgentFramework.Grants.new(tree)
      iex> CodingAgentFramework.Grants.main_of(grants, "app-fix-sub")
      {:ok, %{main: "app-main", project: "app"}}
      iex> CodingAgentFramework.Grants.main_of(grants, "app-main")
      {:ok, %{main: "app-main", project: "app"}}
  """
  @spec main_of(t, String.t()) :: {:ok, %{main: String.t(), project: term}} | {:refused, term}
  def main_of(grants, name) do
    check(grants, [name], fn tree ->
      if operator?(tree, name),
        do: {:refused, {:not_an_agent, name}},
        else: root(tree, name, name, map_size(tree.agents))
    end)
  end

  # Each step goes one edge up; more steps than entries means the parents loop.
  defp root(_tree, name, _at, steps) when steps < 0, do: {:refused, {:cycle, name}}

  defp root(tree, name, at, steps) do
    parent = tree.agents[at][:parent]

    cond do
      # Its own edges are dropped, so the climb would end there as at a root.
      two_parents?(tree, at) ->
        {:refused, {:two_parents, at}}

      is_binary(parent) ->
        root(tree, name, parent, steps - 1)

      true ->
        {:ok, %{main: at, project: tree.agents[at][:project] || tree.agents[name][:project]}}
    end
  end

  @doc """
  May `caller` restart, stop or send to a service `owner` owns? As the owner, its parent, or the
  operator. A service with no owner (`nil`) is fixed by the operator alone.
  """
  @spec may_fix_service?(t, String.t(), String.t() | nil) :: answer
  def may_fix_service?(grants, caller, owner) do
    check(grants, [caller, owner], fn tree ->
      if caller == owner or child?(tree, owner, caller) or operator?(tree, caller),
        do: :ok,
        else: {:refused, :service_fixed_by_owner_or_parent}
    end)
  end

  @doc "May `caller` hand a service `owner` owns to `to`? Only the owner, to its parent or a child."
  @spec may_hand?(t, String.t(), String.t(), String.t()) :: answer
  def may_hand?(grants, caller, owner, to) do
    check(grants, [caller, owner, to], fn tree ->
      cond do
        caller != owner -> {:refused, :handed_by_owner}
        child?(tree, to, owner) or child?(tree, owner, to) -> :ok
        true -> {:refused, :handed_along_edge}
      end
    end)
  end

  @doc """
  The main sessions of `project`, in name order: the roots of the tree whose project it is.
  `Services` gives a service that has no owner to its project's main session (F-752).

      iex> grants = CodingAgentFramework.Grants.new(fn -> [%{name: "app-main", project: "app", parent: nil},
      ...>   %{name: "app-fix", project: "app", parent: "app-main"}] end)
      iex> CodingAgentFramework.Grants.project_mains(grants, "app")
      {:ok, ["app-main"]}
  """
  @spec project_mains(t, String.t()) :: {:ok, [String.t()]} | {:refused, term}
  def project_mains(grants, project) do
    check(grants, [], fn tree ->
      {:ok, Enum.sort(for {n, %{parent: nil} = a} <- tree.agents, a[:project] == project, do: n)}
    end)
  end

  # The tree as each delegate's parent, read now.
  defp fold(grants) do
    entries = grants.tree.()
    # One map, since this runs at each call of a tool.
    agents = Map.new(entries, &{&1.name, &1})
    # Nobody knows which of its parents is right, so neither may act on it, nor it on them.
    two = if map_size(agents) == length(entries), do: [], else: two(entries, agents)
    %{agents: Map.drop(agents, two), two: two, operator: grants.operator}
  end

  defp two(entries, agents),
    do: Enum.uniq(for %{name: n, parent: p} <- entries, agents[n].parent != p, do: n)

  defp check(grants, names, rule) do
    %{held: tree} = read(grants)
    op = grants.operator

    cond do
      op && (Map.has_key?(tree.agents, op) or op in tree.two) -> {:refused, {:reserved, op}}
      two = Enum.find(names, &two_parents?(tree, &1)) -> {:refused, {:two_parents, two}}
      unknown = Enum.find(names, &(not known?(tree, &1))) -> {:refused, {:unknown_agent, unknown}}
      true -> rule.(tree)
    end
  end

  defp two_parents?(tree, name), do: name in tree.two

  defp known?(tree, name), do: Map.has_key?(tree.agents, name) or operator?(tree, name)

  # A root is a main session, and only a root is.
  defp main?(tree, name), do: match?(%{parent: nil}, tree.agents[name])
  defp operator?(tree, name), do: tree.operator != nil and name == tree.operator
  defp child?(tree, child, parent), do: tree.agents[child][:parent] == parent

  # The operator reaches every agent; no agent reaches it.
  defp edge?(tree, a, b) do
    (operator?(tree, a) and a != b) or (main?(tree, a) and main?(tree, b) and a != b) or
      child?(tree, a, b) or child?(tree, b, a)
  end
end
