defmodule CodingAgentFramework.WorktreeFile do
  @moduledoc """
  Reads a part of one file inside a worktree (F-891, unit 11). It starts no process, and it reads on
  the host where it runs. A refusal `{:file, word}` has the system's own word, as `"eacces"`.

  A relative path counts from the worktree. Every symlink is followed first
  (`CodingAgentFramework.PhysicalPath`), and what comes out must lie below the worktree. The refusal of
  a path outside never says what it resolved to, nor whether something is there. A worktree's `.git` is a
  file that names a folder outside: it can be read, and the folder that it names can't.

  Only a regular file is opened, since the open of a pipe would wait for its writer. After the open the
  path is resolved again and must be the file that is open, so a link that is put in between is found.

  **This is no wall against the agent.** It guards against a wrong or careless path. An agent runs as
  the same user, so it can copy any file it can read into its worktree.
  """

  import Bitwise

  alias CodingAgentFramework.PhysicalPath

  @longest 131_072

  @type refusal ::
          :no_worktree
          | :outside_worktree
          | :no_file
          | :not_a_file
          | :changed
          | {:bad, :path | :offset | :limit}
          | {:file, String.t()}

  @doc "The most bytes that one read answers."
  @spec longest() :: pos_integer
  def longest, do: @longest

  @doc """
  At most `limit:` bytes of the file at `path` from `offset:` on (from its start, and
  `longest/0` bytes, by default), with the file's size and the time of its last change in ms. Past
  the file's end `bytes` is empty.

      {:ok, %{bytes: "ell", size: 5, at: _}} =
        CodingAgentFramework.WorktreeFile.read("/w/unit", "a.txt", offset: 1, limit: 3)

      iex> CodingAgentFramework.WorktreeFile.read("/no/such/tree", "a.txt")
      {:refused, :no_worktree}
      iex> CodingAgentFramework.WorktreeFile.read("/", "a.txt", limit: 0)
      {:refused, {:bad, :limit}}
  """
  @spec read(Path.t(), String.t(), keyword) ::
          {:ok, %{bytes: binary, size: non_neg_integer, at: integer}} | {:refused, refusal}
  def read(worktree, path, opts \\ []) do
    offset = Keyword.get(opts, :offset, 0)
    limit = Keyword.get(opts, :limit, @longest)

    with :ok <- good(:path, is_binary(path) and path != "" and not String.contains?(path, <<0>>)),
         :ok <- good(:offset, is_integer(offset) and offset in 0..(1 <<< 62)),
         :ok <- good(:limit, is_integer(limit) and limit in 1..@longest),
         {:ok, file} <- below(worktree, path),
         {:ok, _} <- regular(file),
         {:ok, open} <- opened(file) do
      try do
        same(open, worktree, path, offset, limit)
      after
        :file.close(open)
      end
    end
  end

  defp good(_key, true), do: :ok
  defp good(key, false), do: {:refused, {:bad, key}}

  defp below(worktree, path) do
    with true <- File.dir?(worktree) || {:refused, :no_worktree},
         {:ok, tree} <- PhysicalPath.resolve(worktree),
         # Not `Path.expand/2`: it takes a `..` out before the link in front of it is followed.
         {:ok, file} <- PhysicalPath.resolve(Path.absname(path, tree)) do
      if file == tree or String.starts_with?(file, tree <> "/"),
        do: {:ok, file},
        else: {:refused, :outside_worktree}
    else
      {:error, :loop} -> {:refused, :no_file}
      refused -> refused
    end
  end

  defp regular(file) do
    case File.lstat(file, time: :posix) do
      {:ok, %{type: :regular} = stat} -> {:ok, stat}
      {:ok, _} -> {:refused, :not_a_file}
      {:error, why} when why in [:enoent, :enotdir] -> {:refused, :no_file}
      {:error, why} -> {:refused, {:file, to_string(why)}}
    end
  end

  defp opened(file) do
    case :file.open(file, [:read, :raw, :binary]) do
      {:ok, open} -> {:ok, open}
      {:error, :enoent} -> {:refused, :no_file}
      {:error, why} -> {:refused, {:file, to_string(why)}}
    end
  end

  # The size and the time are those of the open file, not of what the path names by now.
  defp same(open, worktree, path, offset, limit) do
    with {:ok, info} <- :file.read_file_info(open, time: :posix),
         stat = File.Stat.from_record(info),
         {:ok, file} <- below(worktree, path),
         {:ok, now} <- regular(file),
         true <- id(now) == id(stat) || {:refused, :changed},
         {:ok, bytes} <- bytes(open, offset, limit) do
      {:ok, %{bytes: bytes, size: stat.size, at: stat.mtime * 1_000}}
    else
      {:error, why} -> {:refused, {:file, to_string(why)}}
      refused -> refused
    end
  end

  defp id(stat), do: {stat.major_device, stat.inode}

  defp bytes(open, offset, limit) do
    case :file.pread(open, offset, limit) do
      :eof -> {:ok, ""}
      other -> other
    end
  end
end
