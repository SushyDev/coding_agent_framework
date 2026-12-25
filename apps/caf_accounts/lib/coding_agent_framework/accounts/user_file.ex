defmodule CodingAgentFramework.Accounts.UserFile do
  @moduledoc """
  A change of an account's own `settings.json`, a file Claude Code writes too (F-895,
  `model/tla/LiveSettings.tla`). The two share no lock: each reads the file, merges and
  replaces it whole. So `update/3` reads the file again just before its rename, and starts over
  when it changed. What stays open is the moment between that second read and the rename: a
  write there is lost, and nobody can see it.

  Every key the change leaves alone keeps its value; whitespace and the order of keys are not
  kept. No answer carries a value of the file, which may hold secrets.
  """

  @tries 3

  @type answer ::
          {:ok, :written | :same}
          | {:skip, {:symlink | :owner, String.t()}}
          | {:refused, term}
          | {:unknown, term}

  @doc """
  Reads the file at `path`, gives its settings (an empty map when it is missing) to `change`,
  and writes the settings `change` answers with `{:ok, settings}`. Any other answer of `change`
  is this call's, and nothing is written. `change` runs once per try, at most three times.

  Answers `{:ok, :written}`; `{:ok, :same}` when nothing differs, and the file is not touched,
  since a write of the same content makes every running session post; `{:skip, {:symlink,
  path}}` for a link, which is never replaced, and `{:skip, {:owner, path}}` for a file whose
  owner or group this process cannot give the new one; `{:refused, {:not_settings, path}}` for a file
  that is not a JSON object; `{:unknown, :file_busy}` when the file changed at each try; and
  `{:unknown, {path, reason}}` when a read or write fails.

  The new file is made 0600 while empty and then gets the old one's mode, 0600 for a missing
  one. Options: `tmp:`, the temporary file's suffix, one per kind of writer; and `read:`, the
  file read, `File.read/1` by default.

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "user-file.json")
      iex> alias CodingAgentFramework.Accounts.UserFile
      iex> UserFile.update(path, &{:ok, Map.put(&1, "theme", "dark")})
      {:ok, :written}
      iex> UserFile.update(path, &{:ok, Map.put(&1, "theme", "dark")})
      {:ok, :same}
  """
  @spec update(String.t(), (map -> {:ok, map} | term), keyword) :: answer | term
  def update(path, change, opts \\ []) do
    tmp = path <> Keyword.get(opts, :tmp, ".framework.tmp")
    attempt(path, change, tmp, Keyword.get(opts, :read, &File.read/1), @tries)
  end

  defp attempt(_path, _change, _tmp, _read, 0), do: {:unknown, :file_busy}

  defp attempt(path, change, tmp, read, tries) do
    with {:ok, seen} <- look(path, read),
         {:ok, settings} <- decode(seen, path),
         {:ok, new} <- change.(settings) do
      if new === settings do
        {:ok, :same}
      else
        case replace(path, tmp, seen, new, read) do
          :changed -> attempt(path, change, tmp, read, tries - 1)
          answer -> answer
        end
      end
    end
  end

  # The file as it is now: its text, mode and owner, or `:missing`.
  defp look(path, read) do
    with {:ok, %{type: type, mode: mode} = stat} when type != :symlink <- File.lstat(path),
         {:ok, text} <- read.(path) do
      {:ok, {text, Bitwise.band(mode, 0o7777), {stat.uid, stat.gid}}}
    else
      {:ok, %{type: :symlink}} -> {:skip, {:symlink, path}}
      {:error, :enoent} -> {:ok, :missing}
      {:error, reason} -> {:unknown, {path, reason}}
    end
  end

  defp decode(:missing, _path), do: {:ok, %{}}

  defp decode({text, _mode, _owner}, path) do
    case JSON.decode(text) do
      {:ok, %{} = settings} -> {:ok, settings}
      _ -> {:refused, {:not_settings, path}}
    end
  end

  defp replace(path, tmp, seen, new, read) do
    mode = if seen == :missing, do: 0o600, else: elem(seen, 1)
    _ = File.rm(tmp)

    # Made 0600 while empty, so the settings are never readable by others, even for a moment.
    with :ok <- File.write(tmp, ""),
         :ok <- File.chmod(tmp, 0o600),
         :ok <- File.write(tmp, JSON.encode!(new)),
         :ok <- keep_owner(tmp, path, seen),
         :ok <- File.chmod(tmp, mode),
         {:ok, ^seen} <- look(path, read),
         :ok <- File.rename(tmp, path) do
      {:ok, :written}
    else
      failed ->
        _ = File.rm(tmp)

        case failed do
          {:ok, _other} -> :changed
          {:error, reason} -> {:unknown, {path, reason}}
          answer -> answer
        end
    end
  end

  defp keep_owner(_tmp, _path, :missing), do: :ok

  defp keep_owner(tmp, path, {_text, _mode, {uid, gid}}) do
    with {:ok, new} <- File.stat(tmp),
         :ok <- if(new.gid == gid, do: :ok, else: File.chgrp(tmp, gid)),
         :ok <- if(new.uid == uid, do: :ok, else: File.chown(tmp, uid)) do
      :ok
    else
      {:error, _} -> {:skip, {:owner, path}}
    end
  end
end
