defmodule CodingAgentFramework.Transcripts.Copy do
  @moduledoc """
  One conversation copied from one account's config directory to another's, as Claude Code
  2.1.322 keeps it: `projects/<cwd>/<session id>.jsonl`, the directory of that name beside it,
  and `session-env/<session id>` (F-133's new-4). Each is copied whole under a temporary name and
  renamed into place, and the transcript's size is checked against the source's. A copy, never a
  move: the source keeps its files.

  `Mover` copies a moving session's conversation with it once the old process is gone (F-133),
  and `Mains` a stopped main session's before it resumes on another account than its row's
  (F-177). The caller makes sure no process of the session runs, so the transcript is final.

  Last, it writes the copy's marker, `<session id>.copied` beside the transcript, holding the
  copy's time in ms (F-498). Each line of the transcript up to then was written on another
  account, or before the session left this one: `Usage` takes no limit line of it as this
  account's (`copied_at/1`). A later copy writes the marker again.

      iex> alias CodingAgentFramework.{Transcripts, Transcripts.Copy}
      iex> dir = CodingAgentFramework.TestHost.test_dir()
      iex> {from, to} = {Path.join(dir, "a"), Path.join(dir, "b")}
      iex> {:ok, file} = Transcripts.path(from, "/srv/app", "s1")
      iex> File.mkdir_p!(Path.dirname(file))
      iex> File.write!(file, "{}\\n")
      iex> Copy.copy(from, to, "/srv/app", "s1")
      :ok
      iex> File.read!(Path.join(to, "projects/-srv-app/s1.jsonl"))
      "{}\\n"
      iex> is_integer(Copy.copied_at(Path.join(to, "projects/-srv-app/s1.jsonl")))
      true
      iex> Copy.copied_at(file)
      nil
      iex> Copy.copy(from, to, "/srv/app", "s2")
      {:refused, {:no_transcript, :enoent}}
  """

  alias CodingAgentFramework.Transcripts

  @doc """
  Copies session `session_id`, started in `cwd`, from config directory `from` to `to`. Answers
  `:ok`, or `{:refused, reason}`: `{:no_transcript, posix}` when the source has none, `{:size,
  bytes}` when the copy's size is not the source's, or the step that failed (`{:mkdir, posix}`,
  `{:copy, posix}`, `{:rename, posix}`, `{:copy_dir, posix}`, `{:mark, posix}`), and
  `Transcripts.path/3`'s.
  """
  @spec copy(Path.t(), Path.t(), Path.t(), String.t()) :: :ok | {:refused, term}
  def copy(from, to, cwd, session_id) do
    with {:ok, source} <- Transcripts.path(from, cwd, session_id),
         {:ok, copy} <- Transcripts.path(to, cwd, session_id),
         :ok <- copy_file(source, copy),
         :ok <- copy_dir(Path.rootname(source), Path.rootname(copy)) do
      env = Path.join("session-env", session_id)

      with :ok <- copy_any(Path.join(from, env), Path.join(to, env)),
           do: mark(copy, System.os_time(:millisecond))
    end
  end

  @doc """
  Copies as `copy/4` does, but never over turns only the destination holds: a transcript of
  the session already in `to` must be the start of the source's, byte for byte, or nothing is
  written and the answer names it, `{:refused, {:not_prefix, path, how}}` (F-788, `Move.tla`'s
  CopiedTo and `NoOwnTurnLost`). `how` is `:ahead` when it holds all of the source's and more,
  `:apart` when each holds turns the other lacks. A handover's switch copies with it both ways, since an earlier
  switch whose copy back failed may have left turns of its own on either side.

      iex> alias CodingAgentFramework.{Transcripts, Transcripts.Copy}
      iex> dir = CodingAgentFramework.TestHost.test_dir()
      iex> {from, to} = {Path.join(dir, "a"), Path.join(dir, "b")}
      iex> for {d, text} <- [{from, "1\\n2\\n"}, {to, "1\\n"}] do
      ...>   {:ok, file} = Transcripts.path(d, "/srv/app", "s1")
      ...>   File.mkdir_p!(Path.dirname(file))
      ...>   File.write!(file, text)
      ...> end
      iex> Copy.grow(from, to, "/srv/app", "s1")
      :ok
      iex> File.write!(Path.join(to, "projects/-srv-app/s1.jsonl"), "1\\n2\\n3\\n")
      iex> {:refused, {:not_prefix, path, :ahead}} = Copy.grow(from, to, "/srv/app", "s1")
      iex> File.read!(path)
      "1\\n2\\n3\\n"
  """
  @spec grow(Path.t(), Path.t(), Path.t(), String.t()) :: :ok | {:refused, term}
  def grow(from, to, cwd, session_id) do
    with {:ok, source} <- Transcripts.path(from, cwd, session_id),
         {:ok, copy} <- Transcripts.path(to, cwd, session_id),
         :ok <- prefix(copy, source),
         do: copy(from, to, cwd, session_id)
  end

  # The caller makes sure no process writes either file, so the read is final.
  defp prefix(copy, source) do
    case File.stat(copy) do
      {:error, :enoent} -> :ok
      {:error, why} -> {:refused, {:target, why}}
      {:ok, %{size: 0}} -> :ok
      {:ok, _} -> same_start(copy, source)
    end
  end

  defp same_start(copy, source) do
    with {:ok, own} <- File.read(copy) |> named(:target),
         {:ok, text} <- File.read(source) |> named(:no_transcript) do
      cond do
        String.starts_with?(text, own) -> :ok
        String.starts_with?(own, text) -> {:refused, {:not_prefix, copy, :ahead}}
        true -> {:refused, {:not_prefix, copy, :apart}}
      end
    end
  end

  @doc """
  When the transcript at `path` was last copied here, in ms, from its marker: nil for one never
  copied, or whose marker cannot be read. A line written at or before it is not this account's.
  """
  @spec copied_at(Path.t()) :: integer | nil
  def copied_at(path) do
    with {:ok, text} <- File.read(marker(path)),
         {at, ""} <- Integer.parse(String.trim(text)) do
      at
    else
      _ -> nil
    end
  end

  defp marker(path), do: Path.rootname(path) <> ".copied"

  defp mark(copy, at) do
    tmp = marker(copy) <> ".copying"

    with :ok <- File.write(tmp, Integer.to_string(at)) |> named(:mark),
         do: File.rename(tmp, marker(copy)) |> named(:mark)
  end

  # `session-env/<session id>` is a directory or a file; a session with none has nothing to copy.
  defp copy_any(source, copy) do
    cond do
      File.dir?(source) -> copy_dir(source, copy)
      File.regular?(source) -> copy_file(source, copy)
      true -> :ok
    end
  end

  defp copy_file(source, copy) do
    tmp = copy <> ".copying"

    with {:ok, %{size: size}} <- File.stat(source) |> named(:no_transcript),
         :ok <- File.mkdir_p(Path.dirname(copy)) |> named(:mkdir),
         :ok <- File.cp(source, tmp) |> named(:copy),
         :ok <- File.rename(tmp, copy) |> named(:rename),
         {:ok, %{size: ^size}} <- File.stat(copy) |> named(:copied) do
      :ok
    else
      {:ok, %{size: other}} -> {:refused, {:size, other}}
      refused -> refused
    end
  end

  defp copy_dir(source, copy) do
    if File.dir?(source) do
      tmp = copy <> ".copying"
      File.rm_rf(tmp)

      with :ok <- File.mkdir_p(Path.dirname(copy)) |> named(:mkdir),
           {:ok, _} <- File.cp_r(source, tmp) |> named(:copy_dir),
           {:ok, _} <- File.rm_rf(copy) |> named(:copy_dir),
           :ok <- File.rename(tmp, copy) |> named(:copy_dir),
           do: :ok
    else
      :ok
    end
  end

  defp named({:error, reason}, what), do: {:refused, {what, reason}}
  defp named({:error, reason, _file}, what), do: {:refused, {what, reason}}
  defp named(ok, _what), do: ok
end
