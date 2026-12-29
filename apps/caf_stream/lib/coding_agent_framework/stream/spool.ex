defmodule CodingAgentFramework.Stream.Spool do
  @moduledoc """
  One spooled line's file: `write/2` writes it, and `claim/4` and `take_back/3` answer the shell
  commands, as `{script, args}`, that `Stream` runs with `sh -c`. The write is no command: a program
  on Linux takes at most 131,072 bytes in one argument, and a message's line may be longer (F-1024).

  The file (`Fold.spool/2` names it) is there until one of two things takes it: a claim removes it,
  and then writes the line; a take-back renames it to `<file>.back`, and then the line never goes in
  (`StreamLink.tla`, rule 5). The system lets only one of a remove and a rename of a file find it,
  so both can't win, whatever else runs at the time. A claim writes nothing until its remove has
  succeeded.

  A claim removes the file only once the process has opened its FIFO, which the wrapper says by the
  mark `<fifo>.open` (`Stream.tla`, PipeOpens). So a line whose file is still there did not go in.

  `<file>.back` stays, so a second take-back whose first answer was lost reads the same.
  """

  # Exit 9: no file, so a claim took it before (this run's or an earlier one's). Exit 10: it was
  # taken back. Exit 11: the FIFO has no mark after `$6` looks, and the file is still there.
  # An open for writing waits for a reader, so the FIFO is opened read-write first, which waits for
  # no one, and closed again once the write-only one is open. The command is then no reader itself:
  # with the process gone its write breaks at once, whatever the line's length.
  @claim ~S"""
  n=$6
  while [ -e "$1" ] && [ ! -e "$2.open" ]; do
    [ "$n" -gt 1 ] || exit 11
    n=$((n - 1)); "$5" 0.05
  done
  [ -e "$1" ] || { [ -e "$1.back" ] && exit 10; exit 9; }
  exec 3<"$1" && exec 4<>"$2" 5>"$2" 4>&- && "$3" "$1" && exec "$4" <&3 >&5
  """
  # For a process of a release whose wrapper leaves no mark.
  @claim_unmarked ~S"""
  [ -e "$1" ] || { [ -e "$1.back" ] && exit 10; exit 9; }
  exec 3<"$1" && "$3" "$1" && exec "$4" <&3 >"$2"
  """
  # The rename's own status is not the answer: it fails when a claim was first. Exit 9: no file,
  # so a claim took it. A marked line has no file yet, or a part of one, and no claim ran for it.
  @take_back ~S"""
  [ -e "$1.back" ] && exit 0
  [ -e "$1" ] && "$2" "$1" "$1.back"
  [ -e "$1.back" ] && exit 0
  [ -e "$1" ] && exit 1
  [ "$3" = marked ] || exit 9
  : > "$1.back"
  """

  @type programs :: %{
          :rm => String.t(),
          :cat => String.t(),
          :mv => String.t(),
          :sleep => String.t(),
          optional(atom) => String.t()
        }

  @doc """
  Writes `line` to `file`, whole, and forgets an earlier take-back of it: a line written again under
  its uuid is a new one. The line goes to `<file>.tmp` first, which only this user may read, and a
  rename gives it its name. So `file` never holds a part of a line, and after `{:error, reason}`
  this write made no `file`. A death before the rename leaves `<file>.tmp`, which nothing claims and the
  next write of the line replaces.

      iex> CodingAgentFramework.Stream.Spool.write("/none/u1.json", "{}")
      {:error, :enoent}
  """
  @spec write(String.t(), String.t()) :: :ok | {:error, File.posix()}
  def write(file, line) do
    tmp = file <> ".tmp"

    with :ok <- File.write(tmp, ""),
         :ok <- File.chmod(tmp, 0o600),
         :ok <- File.write(tmp, line),
         :ok <- forget(file <> ".back"),
         :ok <- File.rename(tmp, file) do
      :ok
    else
      {:error, why} ->
        _ = File.rm(tmp)
        {:error, why}
    end
  end

  defp forget(back) do
    case File.rm(back) do
      {:error, :enoent} -> :ok
      other -> other
    end
  end

  @doc """
  Claims `file` and writes its line into `fifo`, once the mark `<fifo>.open` is there. It looks for
  the mark `looks` times, 50 ms apart. `:unmarked` instead of a number is for a process whose wrapper
  leaves no mark: the claim then waits for a reader.

  Status 0: the line is in the pipe. 9: an earlier claim took it. 10: it was taken back. 11: no mark
  yet, so the line did not go in. Any other status says nothing: the file may still be there.

      iex> p = %{rm: "/bin/rm", cat: "/bin/cat", mv: "/bin/mv", sleep: "/bin/sleep"}
      iex> {_script, args} = CodingAgentFramework.Stream.Spool.claim(p, "out/u1.0.json", "in.0", 1)
      iex> args
      ["out/u1.0.json", "in.0", "/bin/rm", "/bin/cat", "/bin/sleep", "1"]
  """
  @spec claim(programs, String.t(), String.t(), pos_integer | :unmarked) ::
          {String.t(), [String.t()]}
  def claim(p, file, fifo, :unmarked), do: {@claim_unmarked, [file, fifo, p.rm, p.cat]}

  def claim(p, file, fifo, looks),
    do: {@claim, [file, fifo, p.rm, p.cat, p.sleep, Integer.to_string(looks)]}

  @doc """
  Takes `file` back. `phase` is the line's in the fold, or nil when the fold has dropped it.
  Status 0: it is back, now or before. 9: a claim took it. Any other status: the file could not be
  renamed and may still be claimed.

      iex> p = %{rm: "/bin/rm", cat: "/bin/cat", mv: "/bin/mv", sleep: "/bin/sleep"}
      iex> {_script, args} = CodingAgentFramework.Stream.Spool.take_back(p, "out/u1.json", nil)
      iex> args
      ["out/u1.json", "/bin/mv", "dropped"]
  """
  @spec take_back(programs, String.t(), :marked | :spooled | nil) :: {String.t(), [String.t()]}
  def take_back(p, file, phase),
    do: {@take_back, [file, p.mv, Atom.to_string(phase || :dropped)]}
end
