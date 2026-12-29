defmodule CodingAgentFramework.Copies.Ends do
  @moduledoc """
  What both ends of a sync's `send` were doing shortly before its bound (F-1038). A send that
  hangs is stopped at the bound, and nothing is left to look at. So each end is looked at once
  while the send still runs: `here`, the group of this machine's rsync, and `host`, the group of
  the script the send runs there. Each end is one text: the host's load, then up to eight
  processes with the name, state, age, what the kernel says it waits in, and the bytes it read
  and wrote:

      load 62.10: rsync S 59s do_select r812 w604, ssh S 59s do_poll r3120 w2044

  A look never changes the send's outcome or its time. It runs in a process of its own and ends
  before the bound. An end that did not answer by then, or whose look crashed, is `no_answer`.
  `not_begun` is a host whose script never got the copy's lock, and `ended` one whose processes are
  all gone. A process outside a short list is named `other`. No pid, path or command line is told.

  The bytes are the kernel's count for the whole process, its own files included: they tell a
  process that moved much from one that moved nothing. macOS has no such count, and its `ps` may
  tell neither a process's state nor what it waits in: each unknown is a `-`. A copy on this machine
  has one group, so both texts name it.
  """

  alias CodingAgentFramework.{Programs, Shell}

  @before 4_000
  # What a look's own end may take past its timeout (`Shell.bound/1`), and some time to answer.
  @close 2_000
  @names ~w(rsync ssh sshd sh bash flock git mkdir sleep date)
  @most 8

  # $1 ps, $2 sysctl or nothing; then a pid of the group, or the lock's file and the send's token.
  # The file has the token, the pid of the script under the lock and of the one that waits on it:
  # one of them may have ended. Without either, the second is the group's id, as sshd starts it.
  # `ps -g` picks a session on Linux and a group on macOS. Both ends lead one of their own with the
  # same id. Command lines are never read: a shell reads a pipe byte by byte, and all of a host's took 40 s.
  @look ~S"""
  s=$1 y=$2 p=$3 o=$3 b=y
  if [ -n "$4" ]; then
    x=; { read -r x p o < "$3"; } 2>/dev/null
    [ "$x" = "$4" ] || b=
  fi
  if [ -r /proc/loadavg ]; then read -r a _ < /proc/loadavg
  elif [ -n "$y" ]; then a=$("$y" -n vm.loadavg); a=${a#"{ "}; a=${a%% *}; fi
  echo "load $a"
  [ -n "$b" ] || { echo not_begun; exit 0; }
  for g in $("$s" -o pgid= -p "$p,$o") "$o"; do break; done
  LC_ALL=C "$s" -o pid=,stat=,etime=,wchan=,comm= -g "$g" | while read -r p t e w c; do
    r=- x=-
    if [ -r "/proc/$p/io" ]; then
      { read -r w < "/proc/$p/wchan"
        while read -r k v; do case $k in rchar:) r=$v ;; wchar:) x=$v ;; esac; done < "/proc/$p/io"
      } 2>/dev/null
    fi
    echo "p $t $e ${w:--} $r $x ${c##*/}"
  done
  """

  @doc "A new send's token, which its script writes into the copy's lock file."
  @spec token() :: String.t()
  def token, do: Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)

  @doc """
  Runs `fun`, a send, with its `Shell.run/4` options, and has `looks` look at its ends `:look` ms
  (4 000 by default) before `:timeout`. Each look gets the group of the send's program here, and
  the options for its own run. A timeout then has the texts as `ends`; any other answer is as it
  was. A send with less than twice that time gets no look.

      iex> looks = %{here: fn _group, _opts -> "load 1.00: ended" end}
      iex> CodingAgentFramework.Copies.Ends.told([timeout: 5_000], looks, fn _ -> {:ok, "sent"} end)
      {:ok, "sent"}
      iex> CodingAgentFramework.Copies.Ends.told([timeout: 5], looks, fn _ -> {:cut, {:timeout, 5}} end)
      {:cut, {:timeout, 5}}
  """
  @spec told(keyword, %{atom => (pos_integer, keyword -> String.t())}, (keyword -> term)) :: term
  def told(opts, looks, fun) do
    {look, opts} = Keyword.pop(opts, :look, @before)
    timeout = Keyword.fetch!(opts, :timeout)

    if timeout < 2 * look do
      fun.(opts)
    else
      # An alias, so a text that comes after the answer never reaches the caller's mailbox.
      {me, to} = {self(), Process.alias()}
      own = [timeout: max(look - @close, 1)] ++ Keyword.take(opts, [:reaper])

      pids =
        for {side, look_at} <- looks do
          at = System.monotonic_time(:millisecond) + timeout - look
          spawn(fn -> wait(Process.monitor(me), at, &send(to, {to, side, look_at.(&1, own)})) end)
        end

      answer =
        fun.([started: fn group -> Enum.each(pids, &send(&1, {:group, group})) end] ++ opts)

      Process.unalias(to)
      Enum.each(pids, &Process.exit(&1, :kill))
      texts = texts(to, Map.new(looks, fn {side, _} -> {side, "no_answer"} end))

      case answer do
        {:cut, {:timeout, ms}} when is_integer(ms) -> {:cut, {:timeout, %{ms: ms, ends: texts}}}
        other -> other
      end
    end
  end

  # Until its time comes, a look ends with the send's caller.
  defp wait(caller, at, look) do
    receive do
      {:DOWN, ^caller, :process, _, _} -> :ok
    after
      max(at - System.monotonic_time(:millisecond), 0) ->
        receive do
          {:group, group} -> look.(group)
        after
          0 -> :ok
        end
    end
  end

  defp texts(to, texts) do
    receive do
      {^to, side, text} -> texts(to, %{texts | side => text})
    after
      0 -> texts
    end
  end

  @doc """
  Looks at one end with `programs`' host's `ps`: at the group of a pid, or at the group whose
  script wrote `token` into `lock`. A host that names no `ps` reads `no_answer`.
  """
  @spec look(Programs.t(), pos_integer | {String.t(), String.t()}, keyword) :: String.t()
  def look(%Programs{host: host, paths: %{ps: ps, sh: sh} = paths}, at, opts) do
    where = if is_integer(at), do: [Integer.to_string(at)], else: Tuple.to_list(at)
    args = ["-c", @look, "caf-ends", ps, Map.get(paths, :sysctl, "") | where]

    case Shell.run(host, sh, args, [max_output: 16_384] ++ opts) do
      {:ok, %{status: 0, output: out}} -> text(out)
      _ -> "no_answer"
    end
  end

  def look(_programs, _at, _opts), do: "no_answer"

  @doc """
  What `look/3`'s shell printed, as an end's text. Pure.

      iex> out = "load 62.10\\np Ss 01:02 do_wait 812 604 rsync\\np N 00:03 - - - my tool\\n"
      iex> CodingAgentFramework.Copies.Ends.text(out)
      "load 62.10: rsync S 62s do_wait r812 w604, other - 3s - r- w-"
      iex> CodingAgentFramework.Copies.Ends.text("load 0.50\\nnot_begun\\n")
      "load 0.50: not_begun"
      iex> CodingAgentFramework.Copies.Ends.text("sh: not found\\n")
      "no_answer"
  """
  @spec text(String.t()) :: String.t()
  def text(out) do
    # Words the host's shell or ssh printed itself are no line of the look's.
    lines = String.split(out, "\n", trim: true)

    with [load | _] <- for("load " <> load <- lines, do: only(load, ~r/\A[0-9.]+\z/)) do
      procs = for "p " <> line <- lines, do: process(String.split(line, " ", parts: 6))

      said =
        cond do
          "not_begun" in lines -> "not_begun"
          procs == [] -> "ended"
          true -> procs |> Enum.take(@most) |> Enum.join(", ")
        end

      "load #{load}: #{said}"
    else
      [] -> "no_answer"
    end
  end

  defp process([state, age, wait, read, wrote, name]) do
    name = if name in @names, do: name, else: "other"
    [read, wrote] = for n <- [read, wrote], do: only(n, ~r/\A[0-9]+\z/)
    wait = only(wait, ~r/\A[A-Za-z0-9_.]{1,40}\z/)
    # macOS's `ps` may give flags alone, such as `N`, and no state.
    state = state |> String.first() |> only(~r/\A[DIRSTUZt]\z/)
    "#{name} #{state} #{seconds(age)}s #{wait} r#{read} w#{wrote}"
  end

  defp process(_line), do: "other"

  defp only(word, form), do: if(word =~ form, do: word, else: "-")

  # `ps`'s etime: `[[dd-]hh:]mm:ss`.
  defp seconds(age) do
    numbers = for n <- String.split(age, ["-", ":"]), {n, ""} <- [Integer.parse(n)], do: n

    [1, 60, 3_600, 86_400]
    |> Enum.zip(Enum.reverse(numbers))
    |> Enum.reduce(0, fn {unit, n}, sum -> sum + unit * n end)
  end
end
