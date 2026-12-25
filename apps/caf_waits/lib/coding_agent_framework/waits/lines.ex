defmodule CodingAgentFramework.Waits.Lines do
  @moduledoc """
  The kind of wait `line` (F-888): until a whole line of a file of this host matches a pattern.
  `on` is `%{"line" => pattern, "file" => path, "from" => from}`. `from` is `"start"`, or `"now"`
  for the lines that end after the ask.

  - **A large file is not read from its start each time.** One read takes 16 blocks of 1 MiB at
    most, and answers a mark that the next read goes on from. While bytes are left, the wait's
    `last_read` says how many, and so does its end by `until`.
  - **A last line with no newline is not matched yet**: its writer may not be done with it.
  - **Of a line longer than 1 MiB**, only the first 1 MiB is matched.
  - **Another file at the path is never read as "no match".** The key has the file's device and
    inode, and the mark a hash of the 64 bytes before it. When any of them differs, or the file is
    shorter than the mark or not there, the read says `:gone`.
  - **A pattern** is a PCRE one, matched on bytes. One that takes too long on a line has no answer.
    Each file is read in a process of its own, so that is the answer of its own wait alone.
  """

  @block 1_048_576
  @blocks 16
  @before 64
  # How much of the line that matched its wake repeats, in characters.
  @shown 500

  @doc """
  The kind, for `Waits`' `kinds:`. `timeout` is the ms one file may take in a read. It is below the
  bound `Waits` gives a whole read, so a slow file is its own wait's answer.

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "app.log")
      iex> File.write!(path, "boot\\nready in 3 s\\n")
      iex> kind = CodingAgentFramework.Waits.Lines.kind(4_000)
      iex> kind.take.(%{"line" => "^ready", "file" => path, "from" => "start"})
      {:ended, "Its line: ready in 3 s"}
      iex> {:ok, key} = kind.take.(%{"line" => "^ready", "file" => path, "from" => "now"})
      iex> %{^key => {:open, mark}} = kind.read.(%{key => nil})
      iex> File.write!(path, "ready again\\n", [:append])
      iex> kind.read.(%{key => mark}) == %{key => {:ended, "Its line: ready again"}}
      true
  """
  @spec kind(pos_integer) :: map
  def kind(timeout),
    do: %{needs: ["file", "from"], cues: [], take: &take/1, read: &read(&1, timeout)}

  defp take(%{"line" => source, "file" => path, "from" => from}) do
    with :ok <- shape("line", is_binary(source)),
         :ok <- shape("file", is_binary(path) and Path.type(path) == :absolute),
         :ok <- shape("from", from in ["start", "now"]),
         {:ok, pattern} <- compile(source) do
      opened(path, fn file, %{size: size} = info ->
        offset = if from == "start", do: 0, else: line_start(file, size)

        with {:open, _at, _skip, _left} <- scan(file, pattern, offset, false, @blocks),
             do: {:ok, JSON.encode!([path, id(info), source, offset])}
      end)
      |> refused(path)
    end
  end

  defp shape(_field, true), do: :ok
  defp shape(field, false), do: {:refused, {:bad, field}}

  defp compile(source) do
    with {:error, _} <- :re.compile(source), do: {:refused, {:bad_pattern, source}}
  end

  # At the ask a file that cannot be read is a refusal: nothing was ever waited on.
  defp refused({:error, why}, path), do: {:refused, {why, path}}
  defp refused(answer, _path), do: answer

  # Every file at once, each with the whole time, so no file waits for a slow one.
  defp read(marks, timeout) do
    opts = [max_concurrency: map_size(marks), timeout: timeout, on_timeout: :kill_task]
    says = Task.async_stream(marks, fn {key, mark} -> read_one(key, mark) end, opts)

    Map.new(Enum.zip(marks, says), fn
      {{key, _mark}, {:ok, says}} -> {key, says}
      {{key, _mark}, {:exit, why}} -> {key, {:unknown, why}}
    end)
  end

  defp read_one(key, mark) do
    [path, id, source, first] = JSON.decode!(key)
    {offset, skip, hash} = parsed(mark, first)

    look = fn file, info ->
      cond do
        id(info) != id or info.size < offset -> :gone
        hash not in [nil, hash(file, offset)] -> :gone
        true -> with({:ok, pattern} <- compile(source), do: go_on(file, pattern, offset, skip))
      end
    end

    case opened(path, look) do
      {:error, none} when none in [:enoent, :enotdir, :not_a_file] -> :gone
      {:error, why} -> {:unknown, why}
      says -> says
    end
  end

  defp go_on(file, pattern, offset, skip) do
    with {:open, at, skip, more?} <- scan(file, pattern, offset, skip, @blocks) do
      mark = "#{at} #{skip} #{hash(file, at)}"
      {:ok, %{size: size}} = info(file)

      if more? and size > at,
        do: {:open, mark, "open, with #{size - at} bytes of the file not read yet"},
        else: {:open, mark}
    end
  end

  defp parsed(nil, first), do: {first, false, nil}

  defp parsed(mark, _first) do
    [offset, skip, hash] = String.split(mark, " ")
    {String.to_integer(offset), skip == "true", hash}
  end

  # Reads on from `at`, the start of a line, or a place inside one whose first block did not match
  # (`skip`). Answers the match, or where the next read goes on and whether the blocks ran out.
  defp scan(_file, _pattern, at, skip, 0), do: {:open, at, skip, true}

  defp scan(file, pattern, at, skip, blocks) do
    case :file.pread(file, at, @block) do
      :eof -> {:open, at, skip, false}
      {:error, why} -> {:unknown, why}
      {:ok, block} -> block(file, pattern, at, skip, blocks - 1, block)
    end
  end

  defp block(file, pattern, at, true, blocks, block) do
    case :binary.match(block, "\n") do
      {i, 1} -> scan(file, pattern, at + i + 1, false, blocks)
      :nomatch -> scan(file, pattern, at + byte_size(block), true, blocks)
    end
  end

  defp block(file, pattern, at, false, blocks, block) do
    # Its last part has no newline: the start of a line that the next block begins with.
    {lines, [rest]} = block |> :binary.split("\n", [:global]) |> Enum.split(-1)

    case {lines, rest} do
      {[], head} when byte_size(head) == @block ->
        with :none <- match([head], pattern),
             do: scan(file, pattern, at + @block, true, blocks)

      {[], _unfinished} ->
        {:open, at, false, false}

      _ ->
        with :none <- match(lines, pattern),
             do: scan(file, pattern, at + byte_size(block) - byte_size(rest), false, blocks)
    end
  end

  # Without `report_errors`, a pattern that ran out of steps would read as no match.
  defp match(lines, pattern) do
    Enum.find_value(lines, :none, fn line ->
      case :re.run(line, pattern, [:report_errors, capture: :none]) do
        :match -> {:ended, "Its line: #{shown(line)}"}
        :nomatch -> nil
        {:error, why} -> {:unknown, {:pattern, why}}
      end
    end)
  end

  defp shown(line) do
    line = line |> binary_part(0, min(byte_size(line), 4 * @shown)) |> String.replace_invalid()
    if String.length(line) > @shown, do: String.slice(line, 0, @shown) <> "…", else: line
  end

  # The start of the line under way at `size`, so that it is matched whole once it ends. One
  # longer than a block is matched from `size` on.
  defp line_start(file, size) do
    from = max(size - @block, 0)

    with {:ok, block} <- :file.pread(file, from, size - from),
         [_ | _] = ends <- :binary.matches(block, "\n") do
      {i, 1} = List.last(ends)
      from + i + 1
    else
      _ -> if from == 0, do: 0, else: size
    end
  end

  defp hash(_file, 0), do: "-"

  defp hash(file, at) do
    from = max(at - @before, 0)

    case :file.pread(file, from, at - from) do
      {:ok, bytes} -> bytes |> :erlang.md5() |> Base.encode16(case: :lower)
      _ -> "none"
    end
  end

  # Only a plain file is opened: the open of a pipe would wait for its writer.
  defp opened(path, fun) do
    with {:ok, %{type: :regular}} <- File.stat(path),
         {:ok, file} <- :file.open(path, [:read, :raw, :binary]) do
      try do
        with {:ok, info} <- info(file), do: fun.(file, info)
      after
        :file.close(file)
      end
    else
      {:ok, _other} -> {:error, :not_a_file}
      {:error, why} -> {:error, why}
    end
  end

  defp info(file) do
    with {:ok, info} <- :file.read_file_info(file), do: {:ok, File.Stat.from_record(info)}
  end

  defp id(info), do: "#{info.major_device}:#{info.inode}"
end
