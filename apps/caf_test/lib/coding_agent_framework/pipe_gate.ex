defmodule CodingAgentFramework.PipeGate do
  @moduledoc """
  Finds the writes of a test to a named pipe that `File` does, which block the whole test VM
  until a reader comes (F-1041). `mix caf.deps` gathers the files and prints what this returns.

  In each `test`, `setup`, `setup_all`, `def`, `defp`, `defmacro` and `defmacrop`, a path is a
  pipe when `mkfifo` is given it: a call with the program `program!(:mkfifo)`, `:mkfifo` or
  `"mkfifo"` and a list after it, as `System.cmd(program!(:mkfifo), [fifo])` or
  `Shell.run(host, program!(:mkfifo), [gate], opts)`. Refused, in the same body, is `File.write`,
  `File.write!`, `File.open` or `File.open!` of the same path (`File.write!(fifo, "go\\n")`,
  `fifo |> File.write!("go\\n")`). An open is refused when its modes write or append and do not
  read: opened for read and write it does not wait for a reader, so a test may hold a pipe so.
  Use `TestHost.write_pipe!/2`.

  What it cannot see: a path that is built again in another way (`Path.join(dir, "go")` where
  `mkfifo` was given `go`); a pipe made in one function and written in another, as in a helper
  that returns the path or a map key of the test's context; a path given to a function that
  writes; a write by `File.stream!`, `IO` or a shell command; and a pipe made in a macro's quoted
  code.

      iex> source = "test \\"a\\" do\\n System.cmd(program!(:mkfifo), [fifo])\\n File.write!(fifo, \\"go\\")\\nend"
      iex> CodingAgentFramework.PipeGate.check([{"a_test.exs", Code.string_to_quoted!(source)}])
      [{:pipe_write, "a_test.exs", 3, :write!}]
  """

  @scopes [:test, :setup, :setup_all, :def, :defp, :defmacro, :defmacrop]
  @writes [:write, :write!, :open, :open!]

  @type problem :: {:pipe_write, Path.t(), line :: pos_integer(), call :: atom()}

  @spec check([{Path.t(), Macro.t()}]) :: [problem()]
  def check(files) do
    for {path, quoted} <- files,
        body <- bodies(quoted),
        {line, call} <- found(body) do
      {:pipe_write, path, line, call}
    end
  end

  # The outermost bodies only: a `test` in a `for` is its own body, a `fn` is part of its parent.
  defp bodies(quoted) do
    {_, found} =
      Macro.prewalk(quoted, [], fn
        {scope, _, [_ | _]} = node, acc when scope in @scopes -> {:skip, [node | acc]}
        node, acc -> {node, acc}
      end)

    Enum.reverse(found)
  end

  defp found(body) do
    body = unpipe(body)
    pipes = made(body)

    for {{:., _, [{:__aliases__, _, [:File]}, call]}, meta, [target | rest]} <- calls(body),
        call in @writes,
        plain(target) in pipes,
        writes?(call, rest) do
      {meta[:line], call}
    end
  end

  defp calls(body), do: body |> Macro.prewalker() |> Enum.filter(&match?({{:., _, _}, _, _}, &1))

  defp unpipe(body) do
    Macro.prewalk(body, fn
      {:|>, _, [left, call]} -> Macro.pipe(left, call, 0)
      node -> node
    end)
  end

  defp made(body) do
    for {_, _, [_ | _] = args} <- Macro.prewalker(body),
        [_marker, list | _] <- [Enum.drop_while(args, &(not mkfifo_marker?(&1)))],
        is_list(list),
        path <- list,
        into: MapSet.new(),
        do: plain(path)
  end

  defp mkfifo_marker?(:mkfifo), do: true
  defp mkfifo_marker?("mkfifo"), do: true
  defp mkfifo_marker?({:program!, _, [:mkfifo]}), do: true
  defp mkfifo_marker?({{:., _, [_, :program!]}, _, [:mkfifo]}), do: true
  defp mkfifo_marker?(_), do: false

  # `:open` is a write only when it writes and does not read.
  defp writes?(call, [modes | _]) when call in [:open, :open!] and is_list(modes),
    do: Enum.any?(modes, &(&1 in [:write, :append])) and :read not in modes

  defp writes?(call, _) when call in [:open, :open!], do: false
  defp writes?(_, _), do: true

  # The same path written the same way, wherever in the file it stands.
  defp plain(ast), do: Macro.prewalk(ast, &Macro.update_meta(&1, fn _ -> [] end))
end
