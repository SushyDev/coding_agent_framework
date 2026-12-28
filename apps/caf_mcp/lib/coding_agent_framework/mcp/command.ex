defmodule CodingAgentFramework.MCP.Command do
  @moduledoc """
  `caf-call`, a script that makes one tool call of an agent and waits for its outcome (F-891, unit 8d). A
  node writes it as `<home>/bin/caf-call`, mode 0700.

      caf-call [--timeout <seconds>] [--id <id>] <tool> [<json> | -]
      caf-call [--timeout <seconds>] --id <id>

  The arguments are JSON: a word, `-` for the standard input, or none for `{}`. **Every process of the host's
  user can read a command line, so anything secret goes through `-`.**

  An agent's launch on a node gives it two variables: `CAF_CALL`, the path of the script, and
  `CAF_CALL_HEADER`, the path of the file with its token (`CodingAgentFramework.MCP.header/2`). An agent that is
  not on a node has neither, so a script can tell by them where it runs.

  The call has an id from its start. When its connection breaks, the script asks again under that id and joins
  the call, which is made once. With no outcome after 5 s, it says on the standard error how to take the call up
  again, since a shell may kill it at any time. The second form does that. **After status 69 with an id, ask again
  with the id alone, never with a new call.**

  A tool that is made on the node itself is refused, `not_by_command`. That is about where the call is recorded,
  not about rights: it has no row to take up.

  The outcome's JSON is all that the standard output has. The exit status says the rest:

  | Status | What it says |
  |---|---|
  | 0 | The outcome is `ok` |
  | 1 | It is `refused`. So is an id that the node does not know: that does not say that nothing was done |
  | 64 | The command is wrong, or it has no token |
  | 69 | It is `unknown`, or there is none within `--timeout` (540 s by default) |
  | 75 | Nothing was made, and it may be tried again |
  """

  alias CodingAgentFramework.Programs

  @script ~S"""
  nl='
  '
  say() { printf 'caf-call: %s\n' "$*" >&2; }
  usage() {
    say 'usage: caf-call [--timeout <seconds>] [--id <id>] <tool> [<json>|-], or caf-call --id <id>'
    exit 64; }
  timeout=540 id= given= sent= told= last=
  while [ "$#" -gt 0 ]; do
    case $1 in
      --timeout) [ "$#" -ge 2 ] || usage; timeout=$2; shift 2 ;;
      # An empty id is a caller's mistake. A new call in its place would act twice.
      --id) [ -n "${2-}" ] || usage; id=$2 given=1; shift 2 ;;
      -*) usage ;;
      *) break ;;
    esac
  done
  tool=${1-}
  [ "$#" -le 2 ] && [ -n "$tool$id" ] || usage
  case $tool in *[!A-Za-z0-9_-]*) usage ;; esac
  case $id in *[!0-9a-f-]*) usage ;; esac
  case $timeout in
    ''|0*|*[!0-9]*|?????????*) say 'a timeout is whole seconds, 1 to 99999999'; exit 64 ;;
  esac
  if [ "$#" -lt 2 ]; then body='{}'
  elif [ "$2" = - ]; then body=$("$cat") || exit 64
  else body=$2; fi
  header=${CAF_CALL_HEADER-}
  [ -n "$header" ] && [ -r "$header" ] ||
    { say 'no token: CAF_CALL_HEADER names no file that can be read'; exit 64; }

  # One request: its path, and its bound in seconds. The body goes through a pipe, so no command line has it.
  # The header file goes when its agent's run is over, also while this script waits.
  ask() {
    [ -r "$header" ] || { code=403 text='the token is gone, as the run of its agent is over'; return 0; }
    out=$(printf '%s' "$body" | "$curl" -q -s --noproxy '*' -m "$2" -H "@$header" -H 'expect:' \
      -H 'content-type: application/json' --data-binary @- -w '\n%{http_code} %{time_total}' "$url$1")
    rc=$?
    text=${out%"$nl"*}
    end=${out##*"$nl"}
    code=${end%% *}
    spent=${end#* }
    spent=${spent%%[!0-9]*}
  }
  again() {
    [ -z "$told" ] || return 0
    told=1
    say "no outcome yet. Take the call up again with: '$self' --id $id"
  }
  # No outcome is known, and an ask of this run may have been stored.
  unknown() { again; say "$1"; exit 69; }
  unmade() { say 'the node does not answer. Nothing was made.'; exit 75; }

  if [ -z "$id" ]; then
    ask /call 5
    case $code in
      200) id=$text ;;
      409) printf '%s\n' "$text"; exit 1 ;;
      403) say 'the token is not known here'; exit 64 ;;
      *) unmade ;;
    esac
  fi
  left=$timeout wait=4 slack=1
  while :; do
    [ "$wait" -le "$left" ] || wait=$left
    ask "/call${tool:+/$tool}?id=$id&wait=${wait}000" "$((wait + slack))"
    case $code in
      200) printf '%s\n' "$text"; exit 0 ;;
      409) printf '%s\n' "$text"; exit 1 ;;
      410) printf '%s\n' "$text"; exit 69 ;;
      503) say "$text"; exit 75 ;;
      400|403|404|413)
        [ -z "$sent" ] || unknown "the node took the ask no more: $code $text"
        say "refused: $code $text"; exit 64 ;;
      202)
        sent=1 spent=$wait
        [ "$text" = "$last" ] || [ -z "$text" ] || say "$text"
        last=$text ;;
      *)
        # 7: no connection was made, so nothing was sent.
        [ "$rc" = 7 ] || sent=1
        "$sleep" 1
        spent=$((${spent:-0} + 1)) ;;
    esac
    again
    left=$((left - spent))
    if [ "$left" -le 0 ]; then
      [ -z "$sent$given" ] || unknown "no outcome within $timeout s. The call may still be made."
      unmade
    fi
    wait=25 slack=5
  done
  """

  @doc """
  The script's path under a node's home.

      iex> CodingAgentFramework.MCP.Command.path("/srv/caf")
      "/srv/caf/bin/caf-call"
  """
  @spec path(String.t()) :: String.t()
  def path(home), do: Path.join([home, "bin", "caf-call"])

  @doc """
  Writes the script for the listener at `port`, with the host's own `sh`, `curl`, `cat` and `sleep`.
  `{:refused, {:no_program, names}}` when one is missing, `{:unknown, reason}` when the write fails.
  """
  @spec prepare(String.t(), Programs.t(), :inet.port_number()) ::
          :ok | {:refused, term} | {:unknown, term}
  def prepare(home, programs, port) do
    with {:ok, p} <- Programs.take(programs, [:sh, :curl, :cat, :sleep]) do
      vars = [curl: p.curl, cat: p.cat, sleep: p.sleep, self: path(home)]
      vars = Enum.map_join(vars, fn {name, value} -> "#{name}=#{quoted(value)}\n" end)
      head = "#!#{p.sh}\n# caf-call, written by the framework at its start (F-891).\n"
      write(path(home), "#{head}#{vars}url=http://127.0.0.1:#{port}\n#{@script}")
    end
  end

  defp quoted(word), do: "'" <> String.replace(word, "'", ~S('\'')) <> "'"

  # Renamed into place: a script that runs keeps the file it began with.
  defp write(path, text) do
    tmp = path <> ".tmp"

    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(tmp, text),
         :ok <- File.chmod(tmp, 0o700),
         :ok <- File.rename(tmp, path) do
      :ok
    else
      {:error, reason} -> {:unknown, {:write, path, reason}}
    end
  end
end
