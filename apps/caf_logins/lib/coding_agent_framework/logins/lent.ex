defmodule CodingAgentFramework.Logins.Lent do
  @moduledoc """
  A lent login: the copy of an account's login another host runs on, and its way there (F-891,
  unit 3; `model/tla/LentLogin.tla`). A pure module: `CodingAgentFramework.Logins.Lender` says
  when.

  The copy has the access token, its end and its scopes. It never has the token that renews the
  login, so a session on it cannot renew, and cannot end the login it was made from. Only fields
  named here are copied, so a field a later Claude Code adds stays out.

  The copy goes over ssh as the input of a program on the host, one line. The program holds a
  lock beside the file. It refuses a line with no end (a cut) and a number under the highest it
  saw (an older copy that came late). It writes the copy under another name, with mode 0600,
  renames it, and answers with a hash of the file. `send/4` compares that hash with its own.

  The token is in no command line, answer or error reason. The copy is a
  `CodingAgentFramework.Logins.Secret`, which inspect never shows, and what a program printed is
  never part of a reason.
  """

  alias CodingAgentFramework.{Host, Shell}
  alias CodingAgentFramework.Logins.Secret

  @file_name ".credentials.json"
  @fields ~w(accessToken expiresAt scopes subscriptionType rateLimitTier)
  @needs [:sh, :mkdir, :flock, :rm, :mv, :git]
  @mark "caf-lent"
  # A program that waits longer for the lock than this answers that it is busy.
  @lock_wait 5

  @typedoc "A copy: its text, when its token ends (ms), and the hash of its file."
  @type copy :: %{text: Secret.t(), ends_at: integer, hash: String.t()}

  # The lock is in the folder, so the folder comes first. The mask holds for every file here.
  @locked ~S"""
  d=$1 n=$2 f=$3 w=$4 m=$5 s=$6 x=$7; shift 7
  umask 077
  "$m" -p "$d" || exit 1
  "$f" -E 75 -w "$w" "$d/.caf-lent.lock" "$s" -c "$x" caf-lent "$d" "$n" "$@"; e=$?
  [ "$e" = 75 ] && echo "caf-lent busy"
  exit "$e"
  """

  # `read` and `printf` are the shell's own, so the copy is in no program's arguments. The number
  # is kept before the copy is renamed: a program that ends between them leaves the copy that was
  # there, and never a newer copy under an older number.
  @write ~S"""
  d=$1 n=$2 r=$3 v=$4 g=$5
  say() { echo "caf-lent $*"; exit 0; }
  mark=0
  if [ -e "$d/.caf-lent" ]; then read -r mark < "$d/.caf-lent" || exit 1; fi
  case $mark in ''|*[!0-9]*) exit 1;; esac
  [ "$n" -lt "$mark" ] && say older "$mark"
  IFS= read -r copy || say cut
  "$r" -f "$d"/.caf-lent.new.* || exit 1
  t=$d/.caf-lent.new.$n
  printf '%s\n' "$n" > "$t" && "$v" -f "$t" "$d/.caf-lent" || exit 1
  printf '%s\n' "$copy" > "$t" && "$v" -f "$t" "$d/.credentials.json" || exit 1
  hash=$("$g" hash-object --no-filters "$d/.credentials.json") || exit 1
  say wrote "$hash"
  """

  @doc """
  The file a login is in, in the config folder `dir`.

      iex> CodingAgentFramework.Logins.Lent.file("/srv/claude")
      "/srv/claude/.credentials.json"
  """
  @spec file(String.t()) :: String.t()
  def file(dir), do: Path.join(dir, @file_name)

  @doc "The programs `send/4` runs on the host."
  @spec needs() :: [atom]
  def needs, do: @needs

  @doc """
  The copy of the login whose file reads `text`. `{:refused, :no_login}` for a login with no
  token that runs the model, or with none that renews it: what is itself a copy is never lent.
  `{:refused, :malformed}` for anything else, such as a file read while it was written.

      iex> login = %{accessToken: "a", refreshToken: "r", expiresAt: 5_000, scopes: ["s"]}
      iex> {:ok, copy} = CodingAgentFramework.Logins.Lent.copy(JSON.encode!(%{claudeAiOauth: login}))
      iex> copy.ends_at
      5000
      iex> JSON.decode!(copy.text.value)["claudeAiOauth"]
      %{"accessToken" => "a", "expiresAt" => 5000, "scopes" => ["s"]}
      iex> inspect(copy) =~ "accessToken"
      false
  """
  @spec copy(binary) :: {:ok, copy} | {:refused, :no_login | :malformed}
  def copy(text) do
    case JSON.decode(text) do
      {:ok,
       %{"claudeAiOauth" => %{"accessToken" => a, "refreshToken" => r, "expiresAt" => at} = l}}
      when is_binary(a) and is_binary(r) and is_integer(at) ->
        if a == "" or r == "", do: {:refused, :no_login}, else: {:ok, made(l, at)}

      {:ok, %{}} ->
        {:refused, :no_login}

      _ ->
        {:refused, :malformed}
    end
  end

  # JSON has no raw line end in it, so the copy is one line.
  defp made(login, at) do
    line = JSON.encode!(%{claudeAiOauth: Map.take(login, @fields)})
    %{text: %Secret{value: line}, ends_at: at, hash: hash(line <> "\n")}
  end

  # As `git hash-object` names the file: git is on every host, and one hash program is not.
  defp hash(bytes) do
    :crypto.hash(:sha, ["blob ", Integer.to_string(byte_size(bytes)), 0, bytes])
    |> Base.encode16(case: :lower)
  end

  @doc """
  Sends `copy` as number `n` to the config folder `dir` of a host, `at` being its `host` and the
  `paths` of its programs. Options: `:timeout` (ms, required) and `:reaper`, as for `Shell.run/4`.

    * `:ok`: the file is there, and its hash is the copy's.
    * `{:refused, {:older, mark}}`: the host saw a send with the higher number `mark`.
    * `{:refused, :cut}`: the copy did not come whole. The file that was there is still there.
    * `{:refused, :busy}`: another send held the lock.
    * `{:refused, {:needs, names}}`: `paths` lacks programs.
    * `{:unknown, reason}`: no such answer, so the copy may be there or not.
  """
  @spec send(%{host: Host.t(), paths: map}, String.t(), {pos_integer, copy}, keyword) ::
          :ok | {:refused, term} | {:unknown, term}
  def send(%{host: host, paths: p}, dir, {n, copy}, opts) do
    case Enum.reject(@needs, &is_map_key(p, &1)) do
      [] ->
        wait = Integer.to_string(@lock_wait)
        locked = [dir, Integer.to_string(n), p.flock, wait, p.mkdir, p.sh, @write]
        args = ["-c", @locked, "caf-lent" | locked] ++ [p.rm, p.mv, p.git]
        opts = Keyword.take(opts, [:timeout, :reaper]) ++ [input: copy.text.value <> "\n"]
        host |> run(p.sh, args, opts) |> answer(copy)

      missing ->
        {:refused, {:needs, missing}}
    end
  end

  # An exception's report may name its call's arguments, and the copy is one of them.
  defp run(host, sh, args, opts) do
    Shell.run(host, sh, args, opts)
  rescue
    _ -> {:unknown, :raised}
  end

  defp answer({:ok, %{status: status, output: output}}, copy) do
    case Regex.run(~r/^#{@mark} (\w+) ?(\w*)$/m, output) do
      [_, "wrote", hash] when hash == copy.hash -> :ok
      [_, "wrote", _other] -> {:unknown, :other_hash}
      [_, "older", mark] -> {:refused, {:older, String.to_integer(mark)}}
      [_, "cut", _] -> {:refused, :cut}
      [_, "busy", _] -> {:refused, :busy}
      _ -> {:unknown, {:status, status}}
    end
  end

  defp answer({:refused, reason}, _copy), do: {:refused, reason}
  defp answer({:unknown, {:timeout, _printed}}, _copy), do: {:unknown, :timeout}
  defp answer({:unknown, _reason}, _copy), do: {:unknown, :no_answer}
end
