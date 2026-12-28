defmodule CodingAgentFramework.Runs.RunLog do
  @moduledoc """
  The log of a run on another host, as a file on the host of the agent that asked for it (F-891, unit 10e;
  `model/tla/HostLog.tla`). `<dir>/<run>/<job>.log` holds the job's log as it is, so its length is the offset
  to read from next.

  | Who | What |
  |---|---|
  | The node, on its own disk | `make/3`, `read/5`, `remove/2`, `sweep/3` |
  | The instance, on the agent's host | `length/4`, `append/6` |

  - An append names its offset. At another length than that it changes nothing, so one that is repeated or
    comes late writes nothing twice. Appends to one run's logs go one after the other, under a lock.
  - An append may be written in part, when its connection fails. The length says how far it came.
  - The bytes of an append come to a file of their own first, `in.<pid>`, with no lock. A cut link may leave that
    step waiting for hours. It then holds up nobody, and one that ends late finds another length. A file that a
    killed step left goes with the run's folder.
  - They leave the instance from a file too: a pipe takes 16 KiB at once, and a call may bring a MiB.
  - Each run has a folder, because a lock and an append in `sh` both make a file that is missing, and neither
    makes a folder. So one that comes after `remove/2` leaves nothing behind.
  - A host that loses its power may keep zeros at the end of a file. Nothing here finds them.

      at = %{dir: "/srv/node/run-logs", programs: theirs, here: ours, out: "/srv/caf/run-log-out"}
      {:ok, 0} = RunLog.length(at, "toolu_1", "run-toolu_1-1", timeout: 10_000)
      {:ok, 6} = RunLog.append(at, "toolu_1", "run-toolu_1-1", 0, "one\\ntw", timeout: 60_000)
      {:refused, {:length, 6}} = RunLog.append(at, "toolu_1", "run-toolu_1-1", 0, "one\\ntw", timeout: 60_000)
  """

  alias CodingAgentFramework.{Programs, Shell}
  alias CodingAgentFramework.Runs.LockedFolder

  @typedoc """
  `dir`: the folder of all runs' logs on the host of `programs`. `here`: the programs of this machine. `out`: a
  folder of this machine, which `append/6` makes and nothing else writes in.
  """
  @type at :: %{dir: String.t(), programs: Programs.t(), here: Programs.t(), out: String.t()}

  # What one append holds in memory, and what a link of 25 KiB a second brings within 60 s.
  @append_max 1_048_576
  # A run's id, and a job's. No name begins with a dot, so none is `@removed`.
  @name ~r/\A[A-Za-z0-9_-][A-Za-z0-9_.-]{0,199}\z/
  @removed ".removed"
  # A SHA-256, as `from_file/5` names its file.
  @out_name ~r/\A[0-9A-F]{64}\z/

  @locked ~S"""
  k=$1 d=$2 t=$3 s=$4 x=$5 n=$6 h=$7 r=$8 i=$2/in.$$; shift 8
  [ -d "$d" ] || { printf '\ncaf-run-log gone\n'; exit 0; }
  if [ "$n" != 0 ]; then
    trap '"$r" -f -- "$i"' EXIT
    "$h" -c "$n" > "$i" || {
      if [ -d "$d" ]; then printf '\ncaf-run-log failed\n'; else printf '\ncaf-run-log gone\n'; fi
      exit 0; }
  fi
  "$k" -E 75 -w "$t" "$d/lock" "$s" -c "$x" caf-run-log "$i" "$@"; c=$?
  [ "$c" = 75 ] && printf '\ncaf-run-log busy\n'
  [ -d "$d" ] || printf '\ncaf-run-log gone\n'
  exit "$c"
  """
  @append ~S"""
  i=$1 l=$2 o=$3 c=$4 w=$5
  say() { printf '\ncaf-run-log %s\n' "$1"; exit 0; }
  size() { s=$("$w" -c < "$l") || say failed; s=$((s)); }
  [ -f "$l" ] || say gone
  size
  [ "$o" = - ] && say "at $s"
  [ "$o" = "$s" ] || say "other $s"
  "$c" "$i" >> "$l" || say failed
  size
  say "at $s"
  """

  # The redirection is this machine's own, so `Shell.run/4` bounds it with the program. A file that is removed
  # stays whole for one that has it open.
  @from_file ~S(exec < "$1" || exit 1; shift; exec "$@")

  @doc "Makes the empty file of `job`, or leaves the one that is there. The node's, as it takes the order."
  @spec make(String.t(), String.t(), String.t()) :: :ok | {:refused, term}
  def make(dir, run, job) do
    with :ok <- good(run, job),
         :ok <- LockedFolder.made(dir),
         :ok <- LockedFolder.made(Path.join(dir, run)),
         {:error, why} <- File.write(file(dir, run, job), "", [:append]),
         do: {:refused, {:log, why}}
  end

  @doc """
  The length of `job`'s file. `{:refused, :gone}`: the node removed it, so nobody reads. `:timeout`, in ms, is
  required. `:lock_wait`, half of it by default, bounds the wait for an append that is on its way.
  """
  @spec length(at, String.t(), String.t(), keyword) ::
          {:ok, non_neg_integer} | {:refused, term} | {:unknown, term}
  def length(at, run, job, opts), do: step(at, run, job, "-", "", opts)

  @doc """
  Appends `text`, 1 byte to 1 MiB, at `offset`. Answers the file's length after it, which is less than
  all of it when a part was written. `{:refused, {:length, n}}`: the file has another length, and nothing was
  written. `{:refused, {:append, why}}`: the write failed, as on a full disk, maybe after a part. After that and
  any `:unknown`, `length/4` says where to go on. Options as `length/4`'s. A `:timeout` of 60 s fits a full append
  from 25 KiB a second on, with 15 s for the connection. The lock is held for a copy on the host's own disk
  only, so a `:lock_wait` of 10 s fits on any link.
  """
  @spec append(at, String.t(), String.t(), non_neg_integer, binary, keyword) ::
          {:ok, non_neg_integer} | {:refused, term} | {:unknown, term}
  def append(_at, _run, _job, _offset, text, _opts)
      when text == "" or byte_size(text) > @append_max,
      do: {:refused, {:bad, :text}}

  def append(at, run, job, offset, text, opts), do: step(at, run, job, "#{offset}", text, opts)

  defp step(%{dir: dir, programs: programs} = at, run, job, offset, text, opts) do
    wait = Keyword.get_lazy(opts, :lock_wait, fn -> div(Keyword.fetch!(opts, :timeout), 2) end)
    secs = :erlang.float_to_binary(wait / 1000, decimals: 3)

    with :ok <- good(run, job),
         {:ok, p} <- Programs.take(programs, [:sh, :flock, :head, :wc, :cat, :rm]) do
      lock = [
        p.flock,
        Path.join(dir, run),
        secs,
        p.sh,
        @append,
        "#{byte_size(text)}",
        p.head,
        p.rm
      ]

      words = [file(dir, run, job), offset, p.cat, p.wc]
      args = ["-c", @locked, "caf-run-log"] ++ lock ++ words
      bound = [timeout: opts[:timeout]]

      if text == "",
        do: programs.host |> Shell.run(p.sh, args, bound) |> answer(),
        else: from_file(at, {run, job}, text, {p.sh, args}, bound)
    end
  end

  # Removed before it is written: a program that outlived its caller may still read the old one.
  defp from_file(%{programs: %{host: host}} = at, id, text, {sh, args}, bound) do
    name = Base.encode16(:crypto.hash(:sha256, :erlang.term_to_binary({host.name, id})))
    out = Path.join(at.out, name)

    with {:ok, p} <- Programs.take(at.here, [:sh]),
         {:ok, {exe, argv}} <- Shell.command(host, sh, args),
         :ok <- LockedFolder.made(at.out),
         _ = File.rm(out),
         :ok <- File.write(out, text) do
      said =
        Shell.run(at.here.host, p.sh, ["-c", @from_file, "caf-run-log", out, exe | argv], bound)

      File.rm(out)
      answer(said)
    else
      {:error, why} -> {:refused, {:out, why}}
      refused -> refused
    end
  end

  @doc """
  Removes from `out` what an instance that ended during an append left there: the text of a run. Only for the start of
  the instance, before its first append. Only files with a name that `append/6` gives go.
  """
  @spec clear(String.t()) :: :ok
  def clear(out) do
    for name <- names(out), name =~ @out_name, do: File.rm(Path.join(out, name))
    :ok
  end

  defp names(dir) do
    case File.ls(dir) do
      {:ok, names} -> names
      {:error, _} -> []
    end
  end

  # A step's own word ends its output. Without it the step may have written anything, or nothing.
  defp answer({:ok, %{status: status, output: out}}) do
    case Regex.run(~r/\A(.*?)\ncaf-run-log ([a-z]+) ?(\d*)\n/s, out) do
      [_, _, "at", n] -> {:ok, String.to_integer(n)}
      [_, _, "other", n] -> {:refused, {:length, String.to_integer(n)}}
      [_, _, "gone", _] -> {:refused, :gone}
      [_, _, "busy", _] -> {:refused, :busy}
      [_, text, "failed", _] -> {:refused, {:append, String.trim(text)}}
      nil -> {:unknown, {:no_answer, status, out}}
    end
  end

  defp answer(other), do: other

  @doc """
  At most `max` bytes of `job`'s file from `offset`, and the file's length. `{:refused, :gone}`: there is none.
  """
  @spec read(String.t(), String.t(), String.t(), non_neg_integer, pos_integer) ::
          {:ok, %{text: binary, size: non_neg_integer}} | {:refused, term}
  def read(dir, run, job, offset, max) do
    with :ok <- good(run, job),
         {:ok, io} <- File.open(file(dir, run, job), [:read, :raw, :binary]) do
      try do
        # The length first: what is read after it may be more, never less.
        with {:ok, size} <- :file.position(io, :eof),
             {:ok, text} <- pread(io, offset, max),
             do: {:ok, %{text: text, size: max(size, offset + byte_size(text))}},
             else: ({:error, why} -> {:refused, {:log, why}})
      after
        File.close(io)
      end
    else
      {:error, :enoent} -> {:refused, :gone}
      {:error, why} -> {:refused, {:log, why}}
      refused -> refused
    end
  end

  defp pread(io, offset, max) do
    with :eof <- :file.pread(io, offset, max), do: {:ok, ""}
  end

  @doc """
  Removes the logs of `run`; also when there are none. The folder goes away under its name first, so an append
  that comes meanwhile finds none.
  """
  @spec remove(String.t(), String.t()) :: :ok | {:refused, term}
  def remove(dir, run) do
    trash = Path.join([dir, @removed, run])

    with :ok <- good(run, "job"),
         {:ok, _} <- File.rm_rf(trash),
         {:ok, %{type: :directory}} <- File.lstat(Path.join(dir, run)),
         :ok <- LockedFolder.made(Path.join(dir, @removed)),
         :ok <- File.rename(Path.join(dir, run), trash),
         {:ok, _} <- File.rm_rf(trash) do
      :ok
    else
      {:error, :enoent} -> :ok
      {:ok, _not_a_folder} -> {:refused, {:bad, :folder}}
      {:error, why} -> {:refused, {:log, why}}
      {:error, why, _path} -> {:refused, {:log, why}}
      refused -> refused
    end
  end

  @doc """
  Removes the logs that no row knows, as after a lost store, once nothing was written for `keep` ms. `runs`
  are the runs that have a row: their logs stay. Answers the runs whose logs could not be removed.
  """
  @spec sweep(String.t(), [String.t()], non_neg_integer) :: {:ok, %{left: [String.t()]}}
  def sweep(dir, runs, keep) do
    # What a removal that was cut left.
    File.rm_rf(Path.join(dir, @removed))
    before = System.os_time(:second) - div(keep, 1000)

    left =
      for run <- list(dir) -- runs, good(run, "job") == :ok, written(dir, run) <= before do
        if remove(dir, run) == :ok, do: [], else: [run]
      end

    {:ok, %{left: Enum.concat(left)}}
  end

  # The last write to any file in the run's folder.
  defp written(dir, run) do
    folder = Path.join(dir, run)

    for name <- ["." | list(folder)],
        {:ok, %{mtime: at}} <- [File.lstat(Path.join(folder, name), time: :posix)],
        reduce: 0,
        do: (last -> max(last, at))
  end

  defp list(dir) do
    case File.ls(dir) do
      {:ok, names} -> names
      {:error, _} -> []
    end
  end

  defp file(dir, run, job), do: Path.join([dir, run, job <> ".log"])

  defp good(run, job) do
    cond do
      not (run =~ @name) -> {:refused, {:bad, :run}}
      not (job =~ @name) -> {:refused, {:bad, :job}}
      true -> :ok
    end
  end
end
