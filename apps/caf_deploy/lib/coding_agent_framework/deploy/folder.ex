defmodule CodingAgentFramework.Deploy.Folder do
  @moduledoc """
  What a node writes in its own folder on its host, `<the node's home>/node`, for the keeper that started
  it (F-891, `model/tla/NodeRelease.tla`). The keeper is the script `nix/host/node/caf-node-keeper.sh`, and
  its header says what each file is. Pure functions over files: no process, and no lock, since each of
  these files has the node as its one writer while it runs.
  """

  alias CodingAgentFramework.Deploy.Build

  @doc """
  The node says that its store and its hook socket are open. The keeper kills a node that has not said so
  in time, and counts that start as failed. A node that no keeper started has no such folder:
  `{:refused, :no_keeper}`, and nothing is written.

      iex> CodingAgentFramework.Deploy.Folder.opened("/nonexistent")
      {:refused, :no_keeper}
  """
  @spec opened(Path.t()) :: :ok | {:refused, :no_keeper | {:open, File.posix()}}
  def opened(home) do
    with true <- File.exists?(path(home, "began")),
         :ok <- File.write(path(home, "open"), "") do
      :ok
    else
      false -> {:refused, :no_keeper}
      {:error, why} -> {:refused, {:open, why}}
    end
  end

  @doc """
  The release `commit`, which runs, had its first answered hello: it is good. From now on an end of it
  counts as no failed start, a switch may go back to it, and it is no more the one that failed. The same
  call again changes nothing.

      iex> CodingAgentFramework.Deploy.Folder.heard("/nonexistent", String.duplicate("a", 40))
      {:refused, {:not_built, String.duplicate("a", 40)}}
  """
  @spec heard(Path.t(), String.t()) ::
          :ok
          | {:refused,
             {:bad, :commit} | {:not_built, String.t()} | {:good | :failed, File.posix()}}
  def heard(home, commit) do
    with :ok <- Build.commit(commit),
         :ok <- good(path(home, "releases/#{commit}"), commit),
         do: not_failed(path(home, "failed"), commit)
  end

  defp good(release, commit) do
    case File.write(Path.join(release, "good"), "") do
      :ok -> :ok
      {:error, :enoent} -> {:refused, {:not_built, commit}}
      {:error, why} -> {:refused, {:good, why}}
    end
  end

  defp not_failed(failed, commit) do
    with {:ok, text} <- File.read(failed),
         true <- String.trim(text) == commit,
         :ok <- File.rm(failed) do
      :ok
    else
      false -> :ok
      {:error, :enoent} -> :ok
      {:error, why} -> {:refused, {:failed, why}}
    end
  end

  defp path(home, name), do: Path.join([home, "node", name])
end
