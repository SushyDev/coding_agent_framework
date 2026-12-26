defmodule CodingAgentFramework.Stream.Spool do
  @moduledoc """
  The shell commands of one spooled line, for `Stream` to run with `sh -c`: write its file, claim
  it, take it back. Each answers `{script, args}`.

  The file `out/<uuid>.json` is there until one of two things takes it: a claim removes it, and
  then the line goes in whole; a take-back renames it to `out/<uuid>.json.back`, and then the line
  never goes in (`StreamLink.tla`, rule 5). The system lets only one of a remove and a rename of a
  file find it, so both can't win, whatever else runs at the time. A claim writes nothing until
  its remove has succeeded.

  `<file>.back` stays, so a second take-back whose first answer was lost reads the same.
  """

  # A line written again under its uuid is a new one: what was taken back before says nothing of it.
  @write ~S"""
  "$3" -f "$1.back" && printf '%s' "$2" > "$1"
  """
  # Exit 9: no file, so a claim took it before (this run's or an earlier one's). Exit 10: it was
  # taken back.
  @claim ~S"""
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
          optional(atom) => String.t()
        }

  @doc """
  Writes `line` to `file`, whole, and forgets an earlier take-back of it.

      iex> p = %{rm: "/bin/rm", cat: "/bin/cat", mv: "/bin/mv"}
      iex> {_script, args} = CodingAgentFramework.Stream.Spool.write(p, "out/u1.json", "{}")
      iex> args
      ["out/u1.json", "{}", "/bin/rm"]
  """
  @spec write(programs, String.t(), String.t()) :: {String.t(), [String.t()]}
  def write(p, file, line), do: {@write, [file, line, p.rm]}

  @doc """
  Claims `file` and writes its line into `fifo`. Status 0: it is in the pipe. 9: an earlier claim
  took it. 10: it was taken back. Any other status says nothing: the file may still be there.

      iex> p = %{rm: "/bin/rm", cat: "/bin/cat", mv: "/bin/mv"}
      iex> {_script, args} = CodingAgentFramework.Stream.Spool.claim(p, "out/u1.json", "in.0")
      iex> args
      ["out/u1.json", "in.0", "/bin/rm", "/bin/cat"]
  """
  @spec claim(programs, String.t(), String.t()) :: {String.t(), [String.t()]}
  def claim(p, file, fifo), do: {@claim, [file, fifo, p.rm, p.cat]}

  @doc """
  Takes `file` back. `phase` is the line's in the fold, or nil when the fold has dropped it.
  Status 0: it is back, now or before. 9: a claim took it. Any other status: the file could not be
  renamed and may still be claimed.

      iex> p = %{rm: "/bin/rm", cat: "/bin/cat", mv: "/bin/mv"}
      iex> {_script, args} = CodingAgentFramework.Stream.Spool.take_back(p, "out/u1.json", nil)
      iex> args
      ["out/u1.json", "/bin/mv", "dropped"]
  """
  @spec take_back(programs, String.t(), :marked | :spooled | nil) :: {String.t(), [String.t()]}
  def take_back(p, file, phase),
    do: {@take_back, [file, p.mv, Atom.to_string(phase || :dropped)]}
end
