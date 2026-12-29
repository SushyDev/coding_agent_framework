defmodule CodingAgentFramework.BoundsGate do
  @moduledoc """
  Finds the waits in an app's tests whose bound is the same on every host. A host at several times
  its cores answers later than any fixed bound, so such a test fails there with nothing wrong
  (F-955). `mix caf.deps` gathers the files and prints what this returns.

  Refused, by file and line, when the bound is left out, or is a number, bare or under a name:

    * `:sys.get_state`, `:sys.replace_state` and `:sys.get_status`: use `TestHost.state_of/1`, or
      give `TestHost.scaled/1`.
    * `assert_receive`: give `TestHost.scaled/1`. With no bound it has the suite's
      `assert_receive_timeout:`, so it passes when the app's `test_helper.exs` scales that one.
    * `Task.await` and `Task.await_many` (F-987): give `TestHost.scaled/1`. With no bound they
      wait 5 s.
    * `Task.yield` and `Task.yield_many`, when a number is given. `Task.yield(task, 0)` is a look,
      not a wait, and passes.
    * `TestHost.await`, `await_cued`, `await_or_timeout` and `read_when`, when a number is given; with none
      their bound is scaled. In a file that defines its own function of that name, only a call
      that names `TestHost` is judged.

  A bound handed to a test's own helper (`until(row, 10_000)`) is not seen.

  A bound the test is about, one that must be met on every host, is a module attribute whose name
  starts with `subject_` (`@subject_answer 1_000`). Any other attribute is a number under a name,
  and is refused as one. The quoted form holds no comments, so the name says what a comment would.
  `refute_receive` is not checked: a longer wait makes it stricter and slower, not safer.

  `options/1` reads the source of the tests (F-1051). Refused: an option whose name ends in
  `timeout`, `wait`, `bound`, `budget` or `reserve`, with a number from 100 to 60_000 written out
  (`timeout: 10_000`). Give `TestHost.scaled/1`, or, for a bound the test is about, an attribute
  `@subject_…`. A value only stored, or counted on the test's own clock, is such an attribute too.

  `scripts/1` reads the shell text in the tests too (F-984). Refused there:

    * a loop that sleeps and counts to a number written out, and a `read -t` of whole seconds
      written out: the stand-in goes on, and ends, while a loaded host's test still waits;
    * a loop that waits for a file to come and has no other end: once its test is over, the file
      never comes, and the loop runs for ever.

  Use `TestHost.shell_until_file/2` or `shell_while_file/2`, or count to
  `TestHost.stand_in_idle/0`. A count that is interpolated passes, so one the test is about can be
  an attribute here as well.
  """

  # From the loop's word to its sleep, on one line or more, with no end of a loop between; or a
  # read's whole seconds. A part of a second is a poll's step, not a bound.
  @counted ~r/\bwhile\b[^\n]*\s-l[te] \d+ \](?:(?!\bdone\b).)*?sleep|\bread (?:-\w+ )*-t \d+\s/s

  # A loop whose one condition is that a file is not there yet.
  @endless ~r/\b(?:while \[ ! -[a-z]|until \[ -[a-z]) [^\]\n]*\]; do\b/

  # A keyword's name, then a number written out. `\b` keeps `{:timeout, 500}` and `timeouts:` out.
  @option ~r/\b([a-z_]*(?:timeout|wait|bound|budget|reserve)): *(\d[\d_]*)(?![\w.]|\s*\*\s*@)/
  @option_range 100..60_000

  @sys %{get_state: 1, get_status: 1, replace_state: 2}
  @task [:await, :await_many, :yield, :yield_many]
  # How many arguments each has at least before its bound, as `@sys` has.
  @host %{await: 1, await_cued: 3, await_or_timeout: 1, read_when: 2}

  @type problem :: {:fixed_bound, Path.t(), line :: pos_integer(), call :: atom()}

  @doc """
  The problems in one app's test files, each `{path, quoted}`, in the order of the files.

      iex> file = &{&1, Code.string_to_quoted!(&2)}
      iex> helper = file.("test/test_helper.exs", "ExUnit.start(assert_receive_timeout: scaled(5_000))")
      iex> CodingAgentFramework.BoundsGate.check([helper, file.("a_test.exs", "assert_receive :done")])
      []
      iex> CodingAgentFramework.BoundsGate.check([file.("a_test.exs", "assert_receive :done, 5_000")])
      [{:fixed_bound, "a_test.exs", 1, :assert_receive}]
      iex> CodingAgentFramework.BoundsGate.check([file.("a_test.exs", ":sys.get_state(part)")])
      [{:fixed_bound, "a_test.exs", 1, :get_state}]
      iex> CodingAgentFramework.BoundsGate.check([file.("a_test.exs", "Task.await(task)")])
      [{:fixed_bound, "a_test.exs", 1, :await}]
      iex> CodingAgentFramework.BoundsGate.check([file.("a_test.exs", "Task.yield(task, 0)")])
      []
      iex> CodingAgentFramework.BoundsGate.check([file.("a_test.exs", "await(check, 10_000)")])
      [{:fixed_bound, "a_test.exs", 1, :await}]
      iex> CodingAgentFramework.BoundsGate.check([file.("a_test.exs", "await(check, scaled(10_000))")])
      []
  """
  @spec check([{Path.t(), Macro.t()}]) :: [problem()]
  def check(files) do
    scaled? = Enum.any?(files, fn {path, quoted} -> helper?(path) and scales?(quoted) end)

    for {path, quoted} <- files,
        own = own(quoted),
        node <- calls(quoted),
        {line, call} <- fixed(node, scaled?) ++ host(node, own) do
      {:fixed_bound, path, line, call}
    end
  end

  @doc """
  The problems in the shell text of one app's test files, each `{path, source}`.

      iex> loop = &"while [ $i -lt \#{&1} ]; do sleep 0.05; i=$((i+1)); done"
      iex> CodingAgentFramework.BoundsGate.scripts([{"a_test.exs", "\\n" <> loop.(600)}])
      [{:fixed_bound, "a_test.exs", 2, :script}]
      iex> CodingAgentFramework.BoundsGate.scripts([{"a_test.exs", loop.("$most")}])
      []
      iex> endless = "while [ ! -e " <> ~s("$1" ]; do sleep 0.05; done)
      iex> CodingAgentFramework.BoundsGate.scripts([{"a_test.exs", endless}])
      [{:fixed_bound, "a_test.exs", 1, :script}]
  """
  @spec scripts([{Path.t(), String.t()}]) :: [problem()]
  def scripts(files) do
    for {path, source} <- files,
        wait <- [@counted, @endless],
        [{at, _}] <- Regex.scan(wait, source, return: :index) do
      line = source |> binary_part(0, at) |> String.split("\n") |> length()
      {:fixed_bound, path, line, :script}
    end
  end

  @doc """
  The options with a fixed bound in the source of one app's test files, each `{path, source}`.

      iex> CodingAgentFramework.BoundsGate.options([{"a_test.exs", "run(timeout: 10_000)"}])
      [{:fixed_option, "a_test.exs", 1, :timeout}]
      iex> CodingAgentFramework.BoundsGate.options([{"a_test.exs", "run(timeout: scaled(10_000))"}])
      []
  """
  @spec options([{Path.t(), String.t()}]) :: [{:fixed_option, Path.t(), pos_integer(), atom()}]
  def options(files) do
    for {path, source} <- files,
        [{at, _}, {kat, klen}, {nat, nlen}] <- Regex.scan(@option, source, return: :index),
        number =
          source |> binary_part(nat, nlen) |> String.replace("_", "") |> String.to_integer(),
        number in @option_range do
      line = source |> binary_part(0, at) |> String.split("\n") |> length()
      {:fixed_option, path, line, source |> binary_part(kat, klen) |> String.to_atom()}
    end
  end

  defp helper?(path), do: Path.basename(path) == "test_helper.exs"

  defp scales?(quoted) do
    quoted
    |> Macro.prewalker()
    |> Enum.any?(fn
      {:assert_receive_timeout, bound} -> not number?(bound)
      _ -> false
    end)
  end

  # A piped call has its first argument on the pipe's left, so it is put back first.
  defp calls(quoted) do
    quoted
    |> Macro.prewalk(fn
      {:|>, _, [left, {{:., _, [:sys, _]}, _, _} = call]} ->
        Macro.pipe(left, call, 0)

      {:|>, _, [left, {{:., _, [{:__aliases__, _, _}, name]}, _, _} = call]}
      when name in @task or is_map_key(@host, name) ->
        Macro.pipe(left, call, 0)

      {:|>, _, [left, {name, _, args} = call]} when is_map_key(@host, name) and is_list(args) ->
        Macro.pipe(left, call, 0)

      node ->
        node
    end)
    |> Macro.prewalker()
  end

  # The waits of `TestHost` whose name the file gives to a function of its own.
  defp own(quoted) do
    for {kind, _, [head | _]} when kind in [:def, :defp] <- Macro.prewalker(quoted),
        {name, _, _} <- [with({:when, _, [head | _]} <- head, do: head)],
        is_map_key(@host, name),
        uniq: true,
        do: name
  end

  defp host({{:., _, [{:__aliases__, _, mods}, name]}, meta, args}, _own)
       when is_map_key(@host, name),
       do: if(List.last(mods) == :TestHost, do: given(name, meta, args), else: [])

  defp host({name, meta, [_ | _] = args}, own) when is_map_key(@host, name),
    do: if(name in own, do: [], else: given(name, meta, args))

  defp host(_, _), do: []

  # A bound is always the last argument.
  defp given(name, meta, args) do
    bound = args |> Enum.drop(Map.get(@host, name, 1)) |> List.last()
    if number?(bound), do: [{meta[:line], name}], else: []
  end

  defp fixed({{:., _, [:sys, call]}, meta, args}, _scaled?) when is_map_key(@sys, call) do
    case Enum.drop(args, @sys[call]) do
      [bound] -> if number?(bound), do: [{meta[:line], call}], else: []
      _ -> [{meta[:line], call}]
    end
  end

  defp fixed({{:., _, [{:__aliases__, _, [:Task]}, call]}, meta, args}, _scaled?)
       when call in @task do
    case args do
      [_, 0] when call in [:yield, :yield_many] -> []
      [_, _ | _] -> given(call, meta, args)
      _ -> if call in [:await, :await_many], do: [{meta[:line], call}], else: []
    end
  end

  defp fixed({:assert_receive, meta, [_ | bound]}, scaled?) do
    fixed? = if bound == [], do: not scaled?, else: number?(hd(bound))
    if fixed?, do: [{meta[:line], :assert_receive}], else: []
  end

  defp fixed(_, _), do: []

  # A number, an attribute not named as a subject, or a sum or product of them.
  defp number?({:@, _, [{name, _, _}]}), do: not String.starts_with?("#{name}", "subject_")
  defp number?({op, _, [_, _] = args}) when op in [:+, :-, :*], do: Enum.all?(args, &number?/1)
  defp number?(bound), do: is_number(bound)
end
