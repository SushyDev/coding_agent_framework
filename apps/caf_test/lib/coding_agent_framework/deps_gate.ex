defmodule CodingAgentFramework.DepsGate do
  @moduledoc """
  Checks that each umbrella app declares, directly, every umbrella app it uses, and uses every
  umbrella app it declares, and that every app's code and tests can share one VM.
  `mix caf.deps` gathers the facts and prints what this returns.

  Elixir accepts a module from any app in the dependency tree, so a use that only reaches an app
  through another declared app still compiles. This check closes that gap.

  Each app is a map:

    * `:app`: its name.
    * `:deps`: the umbrella apps it declares, each `{app, :code}`, or `{app, :test}` for an
      `only: :test` entry.
    * `:modules`: the modules it defines.
    * `:code`: the modules its code names (from xref).
    * `:tests`: the modules its tests name (from `names_in/1`).
    * `:defined`: optional, each `{module, file}` its test files define (from `defined_in/1`).
    * `:resolved`: optional, the namespaces its code builds names in (from `concat_bases/1`).

  A module no app defines (a test module, a Hex package's) has no owner to declare.

  An umbrella `mix test` loads every app's code and tests into one VM. A module defined in two
  places is then one module, and load order decides which one is lost. A test module defined in
  a namespace that code resolves by name at run time (`Screen.Reading.V9_9_9`) exists only in
  the VMs that load that test file, so another app's test passes alone and fails in the full
  suite. Such a module goes in `test/support/` of the app that owns the namespace: every test VM
  that loads the app has it.
  """

  @type kind :: :code | :test
  @type app :: %{
          app: atom(),
          deps: [{atom(), kind()}],
          modules: [module()],
          code: [module()],
          tests: [module()]
        }
  @type problem ::
          {:undeclared, app :: atom(), kind(), module(), owner :: atom()}
          | {:unused, app :: atom(), dep :: atom(), kind()}
          | {:twice, module(), [atom() | Path.t()]}
          | {:resolved_by_name, Path.t(), module(), namespace :: module()}

  @doc """
  Returns every problem, sorted. An empty list means every app declares what it uses.

  Code may name only an app it declares for code. Tests may name an app it declares either way.
  A code dep must be named by the code, and an `only: :test` dep by the tests. A dep that only
  the tests name is declared for code when one of the app's code deps declares it for code:
  Mix then needs it in every env, and refuses `only: :test` for it when the app is built alone.

      iex> shell = %{app: :shell, deps: [], modules: [Shell], code: [], tests: []}
      iex> holder = %{app: :holder, deps: [{:shell, :code}], modules: [Holder], code: [Shell], tests: []}
      iex> runs = %{app: :runs, deps: [{:holder, :code}, {:shell, :code}], modules: [Runs], code: [Holder], tests: [Shell]}
      iex> CodingAgentFramework.DepsGate.check([shell, holder, runs])
      []

      iex> shell = %{app: :shell, deps: [], modules: [Shell], code: [], tests: []}
      iex> holder = %{app: :holder, deps: [{:shell, :code}], modules: [Holder], code: [Shell], tests: []}
      iex> stream = %{app: :stream, deps: [{:holder, :code}], modules: [Stream], code: [Holder, Shell], tests: []}
      iex> CodingAgentFramework.DepsGate.check([shell, holder, stream])
      [{:undeclared, :stream, :code, Shell, :shell}]

      iex> cli = %{app: :cli, deps: [{:shell, :test}], modules: [CLI], code: [], tests: []}
      iex> shell = %{app: :shell, deps: [], modules: [Shell], code: [], tests: []}
      iex> CodingAgentFramework.DepsGate.check([cli, shell])
      [{:unused, :cli, :shell, :test}]

      iex> screen = %{app: :screen, deps: [], modules: [Reading], code: [], tests: [], resolved: [Reading]}
      iex> defined = [{Reading.V9, "inlet/test/t.exs"}, {Reading, "inlet/test/t.exs"}]
      iex> inlet = %{app: :inlet, deps: [], modules: [], code: [], tests: [], defined: defined}
      iex> CodingAgentFramework.DepsGate.check([screen, inlet])
      [{:resolved_by_name, "inlet/test/t.exs", Reading.V9, Reading}, {:twice, Reading, [:screen, "inlet/test/t.exs"]}]
  """
  @spec check([app()]) :: [problem()]
  def check(apps) do
    owners = for a <- apps, m <- a.modules, into: %{}, do: {m, a.app}
    code_deps = for a <- apps, into: %{}, do: {a.app, for({d, :code} <- a.deps, do: d)}

    apps
    |> Enum.flat_map(&problems(&1, owners, code_deps))
    |> Enum.concat(shared_vm(apps))
    |> Enum.uniq()
    |> Enum.sort()
  end

  # What breaks when every app's code and tests load into one VM.
  defp shared_vm(apps) do
    defined = Enum.flat_map(apps, &Map.get(&1, :defined, []))
    resolved = apps |> Enum.flat_map(&Map.get(&1, :resolved, [])) |> Enum.uniq()
    places = for(a <- apps, m <- a.modules, do: {m, a.app}) ++ defined

    twice =
      for {m, [_, _ | _] = where} <- Enum.group_by(places, &elem(&1, 0), &elem(&1, 1)),
          do: {:twice, m, where}

    by_name =
      for {m, file} <- defined,
          ns <- resolved,
          m != ns and List.starts_with?(Module.split(m), Module.split(ns)),
          do: {:resolved_by_name, file, m, ns}

    twice ++ by_name
  end

  defp problems(a, owners, all_code_deps) do
    code_deps = for {d, :code} <- a.deps, do: d
    # The apps one of its code deps declares for code: Mix needs them in every env.
    needed = Enum.flat_map(code_deps, &Map.get(all_code_deps, &1, []))
    all_deps = Enum.map(a.deps, &elem(&1, 0))
    used = fn mods -> for m <- mods, o = owners[m], o != nil, o != a.app, do: {m, o} end
    code_used = used.(a.code)
    tests_used = used.(a.tests)

    undeclared =
      for({m, o} <- code_used, o not in code_deps, do: {:undeclared, a.app, :code, m, o}) ++
        for {m, o} <- tests_used, o not in all_deps, do: {:undeclared, a.app, :test, m, o}

    named_by_code = Enum.map(code_used, &elem(&1, 1))
    named_by_tests = Enum.map(tests_used, &elem(&1, 1))

    unused =
      for {d, kind} <- a.deps,
          d not in if(kind == :code, do: named_by_code, else: named_by_tests),
          not (kind == :code and d in needed and d in named_by_tests),
          do: {:unused, a.app, d, kind}

    undeclared ++ unused
  end

  @doc """
  Returns the modules a test file names, given its quoted form.

  An `alias` names each module it aliases, and the names after it expand through it. An alias
  inside a nested module counts to the end of the file, not of that module: a test file aliases
  at its top. A name built on `__MODULE__`, built at run time (`Module.concat/1`) or written as
  an atom is left out.

      iex> quoted = Code.string_to_quoted!(\"""
      ...> alias CodingAgentFramework.{Holder, Tmux}
      ...> alias Tmux.CLI, as: TmuxCLI
      ...> Holder.args(TmuxCLI)
      ...> Enum.map([], & &1)
      ...> \""")
      iex> CodingAgentFramework.DepsGate.names_in(quoted)
      [CodingAgentFramework.Holder, CodingAgentFramework.Tmux, CodingAgentFramework.Tmux.CLI, Enum]
  """
  @spec names_in(Macro.t()) :: [module()]
  def names_in(quoted), do: quoted |> scan() |> elem(0)

  @doc """
  Returns the namespaces a source file builds module names in at run time: each alias given
  first to `Module.concat/1,2`, expanded as `names_in/1` expands it.

      iex> quoted = Code.string_to_quoted!(\"""
      ...> alias CodingAgentFramework.Screen.Reading
      ...> Module.concat(Reading, "V" <> release)
      ...> Module.concat([Other, name])
      ...> Module.concat(parts)
      ...> \""")
      iex> CodingAgentFramework.DepsGate.concat_bases(quoted)
      [CodingAgentFramework.Screen.Reading, Other]
  """
  @spec concat_bases(Macro.t()) :: [module()]
  def concat_bases(quoted), do: quoted |> scan() |> elem(1)

  @doc """
  Returns the modules a source file defines, each nested one by its full name.

      iex> quoted = Code.string_to_quoted!(\"""
      ...> defmodule A.Test do
      ...>   defmodule Helper, do: nil
      ...> end
      ...> defmodule B, do: nil
      ...> \""")
      iex> CodingAgentFramework.DepsGate.defined_in(quoted)
      [A.Test, A.Test.Helper, B]
  """
  @spec defined_in(Macro.t()) :: [module()]
  def defined_in(quoted), do: quoted |> defined([]) |> Enum.sort()

  defp defined({:defmodule, _, [{:__aliases__, _, parts}, [do: body]]}, outer),
    do: [Module.concat(outer ++ parts) | defined(body, outer ++ parts)]

  defp defined({_, _, args}, outer) when is_list(args), do: defined(args, outer)
  defp defined({a, b}, outer), do: defined(a, outer) ++ defined(b, outer)
  defp defined(list, outer) when is_list(list), do: Enum.flat_map(list, &defined(&1, outer))
  defp defined(_leaf, _outer), do: []

  defp scan(quoted) do
    {_, {_aliases, names, bases}} = Macro.prewalk(quoted, {%{}, [], []}, &name/2)
    {names |> Enum.uniq() |> Enum.sort(), bases |> Enum.uniq() |> Enum.sort()}
  end

  # An alias form is not walked into: its base (`CodingAgentFramework` in
  # `alias CodingAgentFramework.{A, B}`) is not a use.
  defp name({:alias, _, _} = node, {aliases, names, bases}) do
    {aliases, names} =
      Enum.reduce(alias_targets(node), {aliases, names}, fn {parts, as}, {aliases, names} ->
        module = expand(parts, aliases)
        {Map.put(aliases, as, Module.split(module)), [module | names]}
      end)

    {nil, {aliases, names, bases}}
  end

  defp name({:__aliases__, _, [first | _] = parts}, {aliases, names, bases}) when is_atom(first),
    do: {nil, {aliases, [expand(parts, aliases) | names], bases}}

  # `Module.concat(Base, x)` and `Module.concat([Base, x])`: the node is walked on, so `Base` is
  # also a name.
  defp name({{:., _, [{:__aliases__, _, [:Module]}, :concat]}, _, [base | _]} = node, acc) do
    case {base, acc} do
      {{:__aliases__, _, [f | _] = parts}, {aliases, names, bases}} when is_atom(f) ->
        {node, {aliases, names, [expand(parts, aliases) | bases]}}

      {[{:__aliases__, _, [f | _] = parts} | _], {aliases, names, bases}} when is_atom(f) ->
        {node, {aliases, names, [expand(parts, aliases) | bases]}}

      _other ->
        {node, acc}
    end
  end

  defp name(node, acc), do: {node, acc}

  # Each {parts, as} an alias form sets up, with the parts as written.
  defp alias_targets({:alias, _, [{:__aliases__, _, [first | _] = parts} | rest]})
       when is_atom(first) do
    case rest do
      [opts] when is_list(opts) -> [{parts, as(opts[:as], parts)}]
      _ -> [{parts, List.last(parts)}]
    end
  end

  defp alias_targets(
         {:alias, _, [{{:., _, [{:__aliases__, _, [first | _] = base}, :{}]}, _, children} | _]}
       )
       when is_atom(first),
       do: for({:__aliases__, _, parts} <- children, do: {base ++ parts, List.last(parts)})

  defp alias_targets(_), do: []

  defp as({:__aliases__, _, [as]}, _parts), do: as
  defp as(_, parts), do: List.last(parts)

  defp expand([first | rest], aliases) do
    case aliases do
      %{^first => target} -> Module.concat(target ++ rest)
      _ -> Module.concat([first | rest])
    end
  end
end
