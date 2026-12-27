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

  A bound the test is about, one that must be met on every host, is a module attribute whose name
  starts with `subject_` (`@subject_answer 1_000`). Any other attribute is a number under a name,
  and is refused as one. The quoted form holds no comments, so the name says what a comment would.
  `refute_receive` is not checked: a longer wait makes it stricter and slower, not safer.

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

  @sys %{get_state: 1, get_status: 1, replace_state: 2}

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
  """
  @spec check([{Path.t(), Macro.t()}]) :: [problem()]
  def check(files) do
    scaled? = Enum.any?(files, fn {path, quoted} -> helper?(path) and scales?(quoted) end)

    for {path, quoted} <- files, node <- calls(quoted), {line, call} <- fixed(node, scaled?) do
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
      {:|>, _, [left, {{:., _, [:sys, _]}, _, _} = call]} -> Macro.pipe(left, call, 0)
      node -> node
    end)
    |> Macro.prewalker()
  end

  defp fixed({{:., _, [:sys, call]}, meta, args}, _scaled?) when is_map_key(@sys, call) do
    case Enum.drop(args, @sys[call]) do
      [bound] -> if number?(bound), do: [{meta[:line], call}], else: []
      _ -> [{meta[:line], call}]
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
