defmodule CodingAgentFramework.Holder do
  @moduledoc """
  dtach on one host: holds a process apart from tmux on a socket in a directory the holder owns,
  lists what it holds, and says whether a socket's process lives.

  A held process outlives the tmux server: when tmux held the agents in its panes, they ended
  mid-turn with it. Each socket is `<dir>/<name>.sock`.

  The held process's environment is built from nothing: `env -i` and the variables the caller
  lists, the same command on this machine and over ssh. Nothing of this VM's environment or the
  remote login's leaks in: an inherited `CLAUDECODE`, `CLAUDE_CODE_*` or `TMUX` made an agent
  act as if it ran inside another session. On a host with a `locale` (one reached over ssh,
  `CodingAgentFramework.Host.locale_env/1`), `LC_ALL` and `LANG` come first, set to it, so a held
  program there runs in a UTF-8 locale though the env starts empty (F-332); a variable the
  caller lists comes after them and wins.

  A socket is `:live` while dtach answers on it (its process runs), `:stale` when its file is
  left but nothing answers (dtach was killed hard), and `:absent` with no file. A live socket is
  never removed; a stale one is removed only to hold a new process on its path
  (`model/tla/Agent.tla`, `AgentStarted`).

      iex> host = CodingAgentFramework.Host.local("laptop", "/run/bin/kill")
      iex> paths = %{dtach: "/run/bin/dtach", sh: "/run/bin/sh", env: "/run/bin/env", rm: "/run/bin/rm"}
      iex> {:ok, programs} = CodingAgentFramework.Programs.new(host, paths)
      iex> {:ok, holder} = CodingAgentFramework.Holder.new(programs, "/tmp/agents")
      iex> CodingAgentFramework.Holder.viewer_argv(holder, "alpha")
      {:ok, ["/run/bin/dtach", "-a", "/tmp/agents/alpha.sock", "-E", "-z", "-r", "winch"]}
      iex> CodingAgentFramework.Holder.hold_argv(holder, "alpha", ["/run/bin/claude"], [{"HOME", "/h"}])
      {:ok, ["/run/bin/env", "-i", "HOME=/h", "/run/bin/dtach", "-n", "/tmp/agents/alpha.sock",
             "-E", "-z", "-r", "winch", "/run/bin/claude"]}

  On a host whose `scope` is `:systemd_user` (`CodingAgentFramework.Host`), the command starts
  with `systemd-run --user --scope`, so the holder runs in a scope unit of its own and leaves
  the caller's cgroup: a stop of the app's systemd unit does not end it. The unit is
  `caf-<key>-<name>.scope`, `<key>` twelve hex digits of the directory's MD5, so two instances on
  one host never share a unit (`unit/2`). A `systemd-run` that fails refuses the start: a unit
  of that name still loaded (a process of the name's last start still runs in it) as
  `{:refused, {:scope_loaded, unit}}`, any other failure (no user bus, say) as
  `{:refused, {:scope, output}}`. It never falls back to a start without a scope, and `hold/4`
  never stops the loaded unit: a caller settles it first with
  `CodingAgentFramework.Holder.Process.settle_scope/3`, which stops it only when its agent is
  provably gone (F-695).

      iex> host = CodingAgentFramework.Host.local("box", "/run/bin/kill", scope: :systemd_user)
      iex> paths = %{dtach: "/run/bin/dtach", sh: "/run/bin/sh", env: "/run/bin/env",
      ...>   rm: "/run/bin/rm", systemd_run: "/usr/bin/systemd-run",
      ...>   systemctl: "/usr/bin/systemctl"}
      iex> {:ok, programs} = CodingAgentFramework.Programs.new(host, paths)
      iex> {:ok, holder} = CodingAgentFramework.Holder.new(programs, "/tmp/agents")
      iex> CodingAgentFramework.Holder.hold_argv(holder, "alpha", ["/run/bin/claude"], [])
      {:ok, ["/usr/bin/systemd-run", "--user", "--scope", "--collect", "--quiet",
             "--expand-environment=no", "--unit=caf-73733ffdeabe-alpha", "/run/bin/env", "-i",
             "/run/bin/dtach", "-n", "/tmp/agents/alpha.sock", "-E", "-z", "-r", "winch",
             "/run/bin/claude"]}

  On an `awake` host (F-663), dtach holds the program behind `Host.awake_argv/3`: a shell that
  starts `caffeinate -i -s -w` on its own pid, then execs the program. The program is still
  dtach's child, with the pid, the process group and the terminal it would have without it,
  and the host stays awake exactly while it runs.

  Two callers holding one name at once are serialized by dtach itself: the second `dtach -n`
  finds the path bound and is refused. The host's one writer is meant to be the only caller.
  """

  alias CodingAgentFramework.{Host, Programs, Shell}

  @enforce_keys [:host, :dir, :dtach, :sh, :env, :rm]
  defstruct [
    :host,
    :dir,
    :dtach,
    :sh,
    :env,
    :rm,
    systemd_run: nil,
    systemctl: nil,
    caffeinate: nil,
    timeout: 5_000
  ]

  @type t :: %__MODULE__{
          host: Host.t(),
          dir: String.t(),
          dtach: String.t(),
          sh: String.t(),
          env: String.t(),
          rm: String.t(),
          systemd_run: String.t() | nil,
          systemctl: String.t() | nil,
          caffeinate: String.t() | nil,
          timeout: pos_integer
        }
  @type state :: :live | :stale | :absent

  @programs [:dtach, :sh, :env, :rm]
  @name ~r/\A[A-Za-z0-9_-]{1,64}\z/
  @variable ~r/\A[A-Za-z_][A-Za-z0-9_]*\z/
  # A unix socket path longer than this is cut by macOS's sockaddr_un.
  @max_socket_path 103
  # No detach key, no suspend key, and a redraw by SIGWINCH when a viewer attaches.
  @flags ["-E", "-z", "-r", "winch"]

  # One script per question, so the state is read and acted on in one process. dtach's push
  # mode with empty input connects and sends nothing: it exits 0 on a live socket and says
  # "Connection refused" on a stale one.
  @state ~S"""
  if [ ! -e "$1" ]; then echo absent; exit 0; fi
  if out=$("$0" -p "$1" </dev/null 2>&1); then echo live; exit 0; fi
  case $out in *"Connection refused"*) echo stale ;; *) echo "unknown $out" ;; esac
  """
  @remove_stale ~S"""
  if [ ! -e "$1" ]; then echo absent; exit 0; fi
  if out=$("$0" -p "$1" </dev/null 2>&1); then echo live; exit 0; fi
  case $out in *"Connection refused"*) "$2" -f -- "$1" && echo removed ;; *) echo "unknown $out" ;; esac
  """
  @list ~S"""
  for s in "$1"/*.sock; do
    [ -e "$s" ] || continue
    if out=$("$0" -p "$s" </dev/null 2>&1); then printf 'live\t%s\n' "$s"
    else case $out in *"Connection refused"*) printf 'stale\t%s\n' "$s" ;; *) printf 'unknown\t%s\n' "$s" ;; esac
    fi
  done
  """

  @doc """
  A holder of sockets in `dir` on the host of `programs`, which must name its dtach, sh, env and
  rm, its systemd_run and systemctl on a host whose `scope` is `:systemd_user`, and its
  caffeinate on an `awake` host. Nothing runs. Option: `:timeout` (ms per shell run, default 5 s).
  """
  @spec new(Programs.t(), String.t(), keyword) :: {:ok, t} | {:refused, {:no_program, list}}
  def new(%Programs{host: host} = programs, dir, opts \\ []) do
    with {:ok, paths} <-
           Programs.take(programs, @programs ++ scoped(host) ++ Host.awake_needs(host)),
         do: {:ok, struct!(__MODULE__, [host: host, dir: dir] ++ Map.to_list(paths) ++ opts)}
  end

  defp scoped(%Host{scope: :systemd_user}), do: [:systemd_run, :systemctl]
  defp scoped(%Host{scope: :none}), do: []

  @doc "The `{host, dir}` that names this holder."
  @spec key(t) :: {String.t(), String.t()}
  def key(%__MODULE__{host: host, dir: dir}), do: {host.name, dir}

  @doc """
  Holds `argv` under `dtach -n` on `name`'s socket, in an environment of exactly the
  `{name, value}` pairs in the `:env` option (default none), such as `HOME`, `PATH`, `LANG` and
  an account's settings. A stale socket file is removed first; a live one refuses the start.

  Returns `{:ok, socket_path}`, `{:refused, {:live, name}}`, `{:refused, {:bad_name, name}}`,
  `{:refused, {:socket_path_too_long, path}}`, `{:refused, {:bad_variable, variable}}`,
  `{:refused, {:scope_loaded, unit}}` (a scoped host's unit of that name is still loaded),
  `{:refused, {:scope, output}}` (its `systemd-run` failed otherwise), or `{:unknown, reason}`.

  Option `:stop_within`: the scope unit's own stop bound in ms (`Host.scope_argv/4`), none by
  default. An agent's hold names one; a service's and a job's name none (F-1016).
  """
  @spec hold(t, String.t(), [String.t()], keyword) ::
          {:ok, String.t()} | {:refused, term} | {:unknown, term}
  def hold(%__MODULE__{} = h, name, argv, opts \\ []) do
    with {:ok, [program | args]} <-
           hold_argv(h, name, argv, Keyword.get(opts, :env, []), opts[:stop_within]),
         {:ok, _} <- clear(h, name) do
      path = Path.join(h.dir, name <> ".sock")

      case Shell.run(h.host, program, args, timeout: h.timeout) do
        {:ok, %{status: 0}} -> {:ok, path}
        {:ok, %{status: 1, output: out}} -> started_elsewhere(h, name, path, out)
        {:ok, %{status: status, output: out}} -> {:unknown, {:dtach, status, out}}
        other -> other
      end
    end
  end

  @doc """
  The command `hold/4` runs on the host for `name`, `argv` and the environment `env`: the
  host's `env -i`, each variable, then `dtach -n`, all under `systemd-run` on a scoped host, and
  `argv` behind `Host.awake_argv/3` on an `awake` host. Pure; `CodingAgentFramework.Shell.command/3`
  shows it as a remote host runs it.
  """
  @spec hold_argv(t, String.t(), [String.t()], [{String.t(), String.t()}], pos_integer | nil) ::
          {:ok, [String.t()]} | {:refused, term}
  def hold_argv(%__MODULE__{} = h, name, argv, env, stop_within \\ nil) do
    with {:ok, path} <- socket(h, name),
         {:ok, assignments} <- assignments(Host.locale_env(h.host) ++ env),
         do:
           {:ok,
            Host.scope_argv(h.host, h.systemd_run, unit(h, name), stop_within) ++
              [h.env, "-i" | assignments] ++
              [h.dtach, "-n", path | @flags] ++
              Host.awake_argv(h.host, h.sh, h.caffeinate) ++ argv}
  end

  @doc """
  The name of `name`'s scope unit on a scoped host: `caf-<key>-<name>`, `<key>` the first
  twelve hex digits of the MD5 of the holder's directory. A name is at most 64 bytes of
  `[A-Za-z0-9_-]`, so the unit is a valid systemd unit name. The directory is under one
  instance's home, so two instances on one host never name the same unit.

      iex> host = CodingAgentFramework.Host.local("box", "/run/bin/kill")
      iex> paths = %{dtach: "/d", sh: "/s", env: "/e", rm: "/r"}
      iex> {:ok, programs} = CodingAgentFramework.Programs.new(host, paths)
      iex> {:ok, holder} = CodingAgentFramework.Holder.new(programs, "/tmp/agents")
      iex> CodingAgentFramework.Holder.unit(holder, "alpha")
      "caf-73733ffdeabe-alpha"
  """
  @spec unit(t, String.t()) :: String.t()
  def unit(%__MODULE__{dir: dir}, name) do
    key = :erlang.md5(dir) |> Base.encode16(case: :lower) |> binary_part(0, 12)
    "caf-" <> key <> "-" <> name
  end

  @doc """
  The name of the scope unit of `name`'s run that holds lease `lease` (F-1004,
  `model/tla/RunWeight.tla`): `<unit>.run-<lease>`. No agent's name has a dot, so no agent's unit
  is ever named so.

      iex> host = CodingAgentFramework.Host.local("box", "/run/bin/kill")
      iex> paths = %{dtach: "/d", sh: "/s", env: "/e", rm: "/r"}
      iex> {:ok, programs} = CodingAgentFramework.Programs.new(host, paths)
      iex> {:ok, holder} = CodingAgentFramework.Holder.new(programs, "/tmp/agents")
      iex> CodingAgentFramework.Holder.run_unit(holder, "alpha", "42")
      "caf-73733ffdeabe-alpha.run-42"
  """
  @spec run_unit(t, String.t(), String.t()) :: String.t()
  def run_unit(%__MODULE__{} = h, name, lease), do: unit(h, name) <> ".run-" <> lease

  @doc """
  The pattern of the scopes of every such run of this holder's agents, for `systemctl`.

      iex> host = CodingAgentFramework.Host.local("box", "/run/bin/kill")
      iex> paths = %{dtach: "/d", sh: "/s", env: "/e", rm: "/r"}
      iex> {:ok, programs} = CodingAgentFramework.Programs.new(host, paths)
      iex> {:ok, holder} = CodingAgentFramework.Holder.new(programs, "/tmp/agents")
      iex> CodingAgentFramework.Holder.run_scopes(holder)
      "caf-73733ffdeabe-*.run-*.scope"
  """
  @spec run_scopes(t) :: String.t()
  def run_scopes(%__MODULE__{} = h), do: run_unit(h, "*", "*") <> ".scope"

  # A name that is not a plain variable name could hold `=` and change what `env` reads.
  defp assignments(env) do
    case Enum.find(env, fn {k, v} -> not (is_binary(k) and k =~ @variable and is_binary(v)) end) do
      nil -> {:ok, Enum.map(env, fn {k, v} -> "#{k}=#{v}" end)}
      {k, _} -> {:refused, {:bad_variable, k}}
    end
  end

  @doc "Whether `name`'s socket is `:live`, `:stale` or `:absent`."
  @spec state(t, String.t()) :: {:ok, state} | {:refused, term} | {:unknown, term}
  def state(%__MODULE__{} = h, name) do
    with {:ok, path} <- socket(h, name),
         {:ok, %{status: 0, output: out}} <- script(h, @state, [path]) do
      case out do
        "absent\n" -> {:ok, :absent}
        "live\n" -> {:ok, :live}
        "stale\n" -> {:ok, :stale}
        _ -> {:unknown, {:state, out}}
      end
    else
      {:ok, %{status: status, output: out}} -> {:unknown, {:sh, status, out}}
      other -> other
    end
  end

  @doc """
  Removes `name`'s socket file only when it is stale. A live one is refused, and the check and
  the removal run in one shell.
  """
  @spec remove_stale(t, String.t()) :: {:ok, :removed} | {:refused, term} | {:unknown, term}
  def remove_stale(%__MODULE__{} = h, name) do
    with {:ok, path} <- socket(h, name) do
      case script(h, @remove_stale, [path, h.rm]) do
        {:ok, %{status: 0, output: "removed\n"}} -> {:ok, :removed}
        {:ok, %{status: 0, output: "live\n"}} -> {:refused, {:live, name}}
        {:ok, %{status: 0, output: "absent\n"}} -> {:refused, {:absent, name}}
        {:ok, %{status: status, output: out}} -> {:unknown, {:sh, status, out}}
        other -> other
      end
    end
  end

  @doc """
  Every socket in the holder's directory, by name, with its state.

  Returns `{:ok, [%{name: name, socket: path, state: :live | :stale | :unknown}]}`.
  """
  @spec list(t) :: {:ok, [map]} | {:refused, term} | {:unknown, term}
  def list(%__MODULE__{} = h) do
    case script(h, @list, [h.dir]) do
      {:ok, %{status: 0, output: out}} ->
        held =
          for line <- String.split(out, "\n", trim: true),
              [state, path] <- [String.split(line, "\t", parts: 2)] do
            %{name: Path.basename(path, ".sock"), socket: path, state: listed(state)}
          end

        {:ok, held}

      {:ok, %{status: status, output: out}} ->
        {:unknown, {:sh, status, out}}

      other ->
        other
    end
  end

  @doc "The command a viewer pane runs to show `name`'s held process (`dtach -a`)."
  @spec viewer_argv(t, String.t()) :: {:ok, [String.t()]} | {:refused, term}
  def viewer_argv(%__MODULE__{} = h, name) do
    with {:ok, path} <- socket(h, name), do: {:ok, [h.dtach, "-a", path | @flags]}
  end

  defp socket(h, name) do
    if is_binary(name) and name =~ @name do
      path = Path.join(h.dir, name <> ".sock")

      if byte_size(path) > @max_socket_path,
        do: {:refused, {:socket_path_too_long, path}},
        else: {:ok, path}
    else
      {:refused, {:bad_name, name}}
    end
  end

  defp listed("live"), do: :live
  defp listed("stale"), do: :stale
  defp listed(_), do: :unknown

  defp clear(h, name) do
    case remove_stale(h, name) do
      {:ok, :removed} -> {:ok, :removed}
      {:refused, {:absent, _}} -> {:ok, :absent}
      other -> other
    end
  end

  # dtach exits 1 when the path is already bound: another caller held this name in between.
  # systemd-run exits 1 too when it cannot start the scope, and each of its errors starts
  # "Failed to", which dtach never prints. A unit still loaded is named apart (F-573): it is the
  # name's last start whose leftover processes have not ended yet, which a caller may wait out.
  defp started_elsewhere(h, name, path, out) do
    scoped? = h.host.scope == :systemd_user and out =~ ~r/^Failed to /m

    cond do
      String.contains?(out, "Address already in use") -> {:refused, {:live, name}}
      scoped? and out =~ "already loaded" -> {:refused, {:scope_loaded, unit(h, name)}}
      scoped? -> {:refused, {:scope, out}}
      true -> {:unknown, {:dtach, 1, out, path}}
    end
  end

  defp script(h, script, args),
    do: Shell.run(h.host, h.sh, ["-c", script, h.dtach | args], timeout: h.timeout)
end
