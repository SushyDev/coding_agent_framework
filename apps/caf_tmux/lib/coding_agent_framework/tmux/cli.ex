defmodule CodingAgentFramework.Tmux.CLI do
  @moduledoc ~S"""
  The `CodingAgentFramework.Tmux` contract on a real tmux server, run through
  `CodingAgentFramework.Shell`.

  A server is named `{:name, name}` (`tmux -L name`) or `{:socket, path}` (`tmux -S path`, used
  by tests so each owns its server). The server reads `config` when it starts, `/dev/null` by
  default: it is the framework's own, and a user's config could change its indexes or options.
  Every client runs with `-u`, so what it prints keeps its tabs and its UTF-8 whatever the
  caller's locale: under `LC_CTYPE=C`, tmux writes each of them as `_`.

      iex> host = CodingAgentFramework.Host.local("laptop", "/run/bin/kill")
      iex> paths = %{tmux: "/run/bin/tmux", rm: "/run/bin/rm", sh: "/run/bin/sh", head: "/run/bin/head"}
      iex> {:ok, programs} = CodingAgentFramework.Programs.new(host, paths)
      iex> {:ok, server} = CodingAgentFramework.Tmux.CLI.new(programs, {:name, "agents"})
      iex> CodingAgentFramework.Tmux.key(server)
      {"laptop", "agents"}

  On a host whose `scope` is `:systemd_user` (`CodingAgentFramework.Host`), `new_session/4`
  runs its tmux client through `systemd-run --user --scope`. The client that finds no server
  starts it, and the server stays in that client's scope, out of the app's cgroup, so a stop of
  the app's systemd unit does not end it. A client that finds the server exits at once, and its
  empty scope is collected. Each scope's unit is new (`caf-<key>-tmux-<time>-<n>`), since a scope
  that holds the server outlives the session it started with. A `systemd-run` that fails refuses
  the start, `{:refused, {:scope, output}}`.

  With `operator: user`, the server admits that other OS user to attach and type (F-467). After each
  `new_session/4` it runs `server-access -a <user>`, a user tmux already admits included, and
  adds the group's read and write to the socket's mode. tmux makes its socket `0600` whatever the mask,
  and lets in only its owner, root and the users `server-access` names; each new session
  repeats both, so a server started again admits the user again. It needs a socket on this
  machine, `{:socket, path}` on a local host: `new/3` refuses another as
  `{:refused, {:operator, :needs_local_socket}}`. A refused `server-access` answers
  `{:unknown, {:server_access, output}}` and a mode that cannot be set `{:unknown, {:socket_mode,
  reason}}`, the session made.

  A write is one tmux command:

      if-shell -F -t %3 '#{&&:#{==:#{pane_id},%3},#{==:#{@tag},alpha}}'
        "send-keys -t %3 -l -- '<text>' ; display-message -p sent"
        "display-message -p -t %3 'refused<TAB>#{pane_id}<TAB>#{@tag}'"

  tmux resolves the target, checks that pane's id and tag, and sends to it, all in one command
  on one server, so no restart can come between the check and the send. A missing pane leaves
  `#{pane_id}` empty and is refused as `:no_pane`. `kill_pane/3` and `respawn_pane/4` run
  `kill-pane` and `respawn-pane -k` in place of `send-keys`, under the same check.

  A tmux client that exits 1 saying `no server running on …`, `error connecting to …` or `server
  exited unexpectedly` (it reached the server as the server exited, F-422) is refused
  `:no_server`: the server is gone by the time the client answers.
  """

  @behaviour CodingAgentFramework.Tmux

  alias CodingAgentFramework.{Host, Programs, Shell, Tmux}

  @enforce_keys [:host, :server, :tmux, :rm, :sh, :head]
  defstruct [
    :host,
    :server,
    :tmux,
    :rm,
    :sh,
    :head,
    systemd_run: nil,
    operator: nil,
    tag: "@caf_session",
    config: "/dev/null",
    timeout: 5_000
  ]

  @type t :: %__MODULE__{
          host: Host.t(),
          server: {:name, String.t()} | {:socket, String.t()},
          tmux: String.t(),
          rm: String.t(),
          sh: String.t(),
          head: String.t(),
          systemd_run: String.t() | nil,
          operator: String.t() | nil,
          tag: String.t(),
          config: String.t(),
          timeout: pos_integer
        }

  @doc """
  A server handle on the host of `programs`, which must name its tmux and rm (`kill_server/1`
  removes the socket file with it), sh and head (a paste's load reads its text from stdin), and its systemd_run on a host whose `scope` is
  `:systemd_user`. Nothing runs until a call. Options: `:tag`, `:config`,
  `:timeout`, `:operator`.
  """
  @spec new(Programs.t(), {:name, String.t()} | {:socket, String.t()}, keyword) ::
          {:ok, t} | {:refused, {:no_program, list} | {:operator, :needs_local_socket}}
  def new(%Programs{host: host} = programs, server, opts \\ []) do
    with :ok <- operator(host, server, Keyword.get(opts, :operator)),
         {:ok, paths} <- Programs.take(programs, [:tmux, :rm, :sh, :head | scoped(host)]),
         do:
           {:ok, struct!(__MODULE__, [host: host, server: server] ++ Map.to_list(paths) ++ opts)}
  end

  # The socket's mode is set with `File.chmod/2`, so the socket is on this machine.
  defp operator(_host, _server, nil), do: :ok
  defp operator(%Host{reach: :local}, {:socket, _}, _user), do: :ok
  defp operator(_host, _server, _user), do: {:refused, {:operator, :needs_local_socket}}

  defp scoped(%Host{scope: :systemd_user}), do: [:systemd_run]
  defp scoped(%Host{scope: :none}), do: []

  @impl true
  def key(%__MODULE__{host: host, server: {_, name}}), do: {host.name, name}

  # Each command is one `Shell.run/4` at the server's `timeout`.
  @impl true
  def bound(%__MODULE__{timeout: timeout}), do: Shell.bound(timeout)

  @impl true
  def new_session(%__MODULE__{tag: tag} = s, session, argv, opts) do
    size =
      case Keyword.get(opts, :size) do
        {c, r} -> ["-x", "#{c}", "-y", "#{r}"]
        nil -> []
      end

    args =
      ["new-session", "-d", "-s", session | size] ++
        ["-P", "-F", "\#{pane_id}", "--"] ++
        Enum.map(argv, &escape/1) ++ [";", "set-option", "-p", "-t", "=#{session}:", tag, session]

    case run(s, args, scope(s)) do
      {:ok, %{status: 0, output: out}} ->
        case String.split(out, "\n", trim: true) do
          [pane] -> with :ok <- admit(s), do: {:ok, pane}
          _ -> {:unknown, {:tmux_output, out}}
        end

      {:ok, %{status: 1, output: "duplicate session" <> _}} ->
        {:refused, {:session_exists, session}}

      {:ok, %{status: 1, output: "Failed to " <> _ = out}} when s.host.scope == :systemd_user ->
        {:refused, {:scope, out}}

      other ->
        failure(other)
    end
  end

  # tmux refuses to add a user twice, so a user it already admits is the same as one added now.
  defp admit(%__MODULE__{operator: nil}), do: :ok

  defp admit(%__MODULE__{operator: user} = s) do
    case run(s, ["server-access", "-a", user]) do
      {:ok, %{status: 0}} -> open_socket(s)
      {:ok, %{status: 1, output: "user " <> _ = out}} -> already(s, user, out)
      other -> failure(other)
    end
  end

  defp already(s, user, out) do
    if String.trim(out) == "user #{user} is already added",
      do: open_socket(s),
      else: {:unknown, {:server_access, out}}
  end

  # tmux keeps a mode set on its socket and changes only the execute bits itself.
  defp open_socket(%__MODULE__{server: {:socket, path}}) do
    with {:ok, %File.Stat{mode: mode}} <- File.stat(path),
         :ok <- File.chmod(path, Bitwise.bor(Bitwise.band(mode, 0o7777), 0o060)) do
      :ok
    else
      {:error, reason} -> {:unknown, {:socket_mode, reason}}
    end
  end

  @impl true
  def list_panes(%__MODULE__{tag: tag} = s) do
    # The server's pid and start time name this start of it: start_time alone is in seconds.
    format =
      Enum.join(["\#{pane_id}", "\#{pid}@\#{start_time}", "\#{session_name}", "\#{#{tag}}"], "\t")

    case run(s, ["list-panes", "-a", "-F", format]) do
      {:ok, %{status: 0, output: out}} ->
        {:ok, for(line <- String.split(out, "\n", trim: true), do: pane_info(line))}

      other ->
        failure(other)
    end
  end

  @impl true
  def list_clients(%__MODULE__{} = s) do
    fields = ["client_tty", "client_session", "client_created", "client_activity"]
    format = Enum.map_join(fields, "\t", &"\#{#{&1}}")

    # The host's own clock, `%s`, in the same command: another host's may be off by seconds.
    case run(s, ["display-message", "-p", "%s", ";", "list-clients", "-F", format]) do
      {:ok, %{status: 0, output: out}} ->
        [now | lines] = String.split(out, "\n", trim: true)

        case Integer.parse(now) do
          {now, ""} -> {:ok, for(line <- lines, do: client_info(line, now))}
          _ -> {:unknown, {:tmux_output, out}}
        end

      other ->
        failure(other)
    end
  end

  @doc """
  One line of `list-clients` as `list_clients/1` asks for it, tty, session, creation time and
  last input apart by tabs, read at `now` (Unix seconds): total over the line, one tmux could not
  have printed being kept whole.

      iex> line = "/dev/ttys003\\tapp-main\\t1795000000\\t1795000060"
      iex> CodingAgentFramework.Tmux.CLI.client_info(line, 1795000100)
      %{tty: "/dev/ttys003", session: "app-main", created: 1795000000, quiet: 40}
      iex> CodingAgentFramework.Tmux.CLI.client_info("/dev/ttys003", 1795000100)
      {:malformed, "/dev/ttys003"}
  """
  @spec client_info(String.t(), integer) :: Tmux.client_info()
  def client_info(line, now) do
    with [tty, session, created, active] <- String.split(line, "\t", parts: 4),
         true <- tty != "",
         {created, ""} <- Integer.parse(created),
         {active, ""} <- Integer.parse(active) do
      %{tty: tty, session: session, created: created, quiet: max(now - active, 0)}
    else
      _ -> {:malformed, line}
    end
  end

  @impl true
  def write(%__MODULE__{} = s, pane, session, {:line, text}),
    do:
      guarded(
        s,
        pane,
        session,
        "send-keys -t #{pane} -l -- #{quote_arg(text)} ; send-keys -t #{pane} Enter",
        :sent
      )

  def write(%__MODULE__{} = s, pane, session, {:text, text}),
    do: guarded(s, pane, session, "send-keys -t #{pane} -l -- #{quote_arg(text)}", :sent)

  def write(%__MODULE__{} = s, pane, session, {:keys, keys}),
    do: guarded(s, pane, session, "send-keys -t #{pane} #{Enum.join(keys, " ")}", :sent)

  # The buffer holds the text in bracketed paste's own markers (F-287), so its newlines never
  # submit, whether or not tmux saw the program turn the mode on: under dtach, a pane that
  # attaches after the program started never does. So no `-p`, which would bracket only then.
  # The load reads exactly the buffer's bytes, so it ends though the stdin stays open. Then
  # the paste: its escapes kept as bytes (`-S`, else tmux writes the markers out as text), its
  # newlines kept (`-r`), the buffer dropped (`-d`).
  def write(%__MODULE__{} = s, pane, session, {:paste, buffer, text}) do
    with :ok <- load(s, buffer, Tmux.bracketed(text)) do
      paste = "paste-buffer -S -r -d -b #{buffer} -t #{pane}"

      case guarded(s, pane, session, paste, :sent, "delete-buffer -b #{buffer} ; ") do
        {:unknown, {:tmux, 1, "no buffer" <> _}} -> {:refused, :no_buffer}
        other -> other
      end
    end
  end

  defp load(%__MODULE__{} = s, buffer, text) do
    script = ~S(head=$1 n=$2; shift 2; "$head" -c "$n" | "$@")
    load = tmux_argv(s, ["load-buffer", "-b", buffer, "-"])
    args = ["-c", script, "sh", s.head, "#{byte_size(text)}" | load]

    case Shell.run(s.host, s.sh, args, timeout: s.timeout, input: text) do
      {:ok, %{status: 0}} ->
        :ok

      {:ok, %{status: 1, output: out}} = other ->
        if no_server?(out), do: {:refused, :no_server}, else: {:refused, {:load, other}}

      other ->
        {:refused, {:load, other}}
    end
  end

  # The width comes first, on a line of its own, so the screen after it is read whole.
  @impl true
  def capture(%__MODULE__{} = s, pane, session) do
    command =
      "display-message -p -t #{pane} 'captured\t\#{pane_width}' ; capture-pane -p -e -t #{pane}"

    guarded(s, pane, session, command, fn
      "captured\t" <> rest ->
        with [width, text] <- String.split(rest, "\n", parts: 2),
             {width, ""} when width > 0 <- Integer.parse(width) do
          {:ok, %{text: text, width: width}}
        else
          _ -> :other
        end

      _ ->
        :other
    end)
  end

  @impl true
  def kill_pane(%__MODULE__{} = s, pane, session),
    do: guarded(s, pane, session, "kill-pane -t #{pane}", :killed)

  @impl true
  def respawn_pane(%__MODULE__{} = s, pane, session, argv) do
    command = "respawn-pane -k -t #{pane} -- " <> Enum.map_join(argv, " ", &quote_arg/1)
    guarded(s, pane, session, command, :respawned)
  end

  @impl true
  def resize_pane(%__MODULE__{} = s, pane, session, {c, r}) do
    command = "resize-window -t #{pane} -x #{c} -y #{r} ; set-option -w -u -t #{pane} window-size"
    guarded(s, pane, session, command, :resized)
  end

  # Runs `command` only when the pane at `pane` has that id and its tag names `session`, in one
  # tmux command, and prints `done` after it.
  defp guarded(s, pane, session, command, done, cleanup \\ "")

  defp guarded(s, pane, session, command, done, cleanup) when is_atom(done) do
    expected = "#{done}\n"

    parse = fn
      ^expected -> {:ok, done}
      _ -> :other
    end

    guarded(s, pane, session, "#{command} ; display-message -p #{done}", parse, cleanup)
  end

  # As above, with `parse` reading what `command` printed: `{:ok, value}`, or `:other`.
  # `cleanup` runs before the refusal's message when the check fails.
  defp guarded(%__MODULE__{tag: tag} = s, pane, session, command, parse, cleanup)
       when is_function(parse) do
    check = "\#{&&:\#{==:\#{pane_id},#{pane}},\#{==:\#{#{tag}},#{session}}}"
    refuse = cleanup <> "display-message -p -t #{pane} 'refused\t\#{pane_id}\t\#{#{tag}}'"

    case run(s, ["if-shell", "-F", "-t", pane, check, command, refuse]) do
      {:ok, %{status: 0, output: "refused\t" <> rest}} ->
        case String.split(String.trim_trailing(rest, "\n"), "\t") do
          ["", _] -> {:refused, :no_pane}
          [^pane, ""] -> {:refused, :untagged}
          [^pane, other] -> {:refused, {:tagged_for, other}}
          _ -> {:unknown, {:tmux_output, rest}}
        end

      {:ok, %{status: 0, output: out}} = other ->
        with :other <- parse.(out), do: failure(other)

      other ->
        failure(other)
    end
  end

  @impl true
  def kill_session(%__MODULE__{} = s, session) do
    case run(s, ["kill-session", "-t", "=#{session}"]) do
      {:ok, %{status: 0}} -> {:ok, :killed}
      {:ok, %{status: 1, output: "can't find session" <> _}} -> {:refused, :no_session}
      other -> failure(other)
    end
  end

  @impl true
  def kill_server(%__MODULE__{} = s) do
    # tmux leaves the socket file behind; ask for its path in the same command that kills it.
    case run(s, ["display-message", "-p", "\#{socket_path}", ";", "kill-server"]) do
      {:ok, %{status: 0, output: out}} ->
        remove_socket(s, String.trim_trailing(out, "\n"))

      other ->
        failure(other)
    end
  end

  @doc """
  Escapes one argument for tmux's command line: an argument ending in `;` would end the tmux
  command, and the rest would run as a new one. tmux 3.8 reads a trailing `\;` as a literal `;`
  and changes nothing else in the argument, so a backslash goes before the last `;`.

      iex> CodingAgentFramework.Tmux.CLI.escape("a;")
      "a\\\\;"
      iex> CodingAgentFramework.Tmux.CLI.escape("a b")
      "a b"
  """
  @spec escape(String.t()) :: String.t()
  def escape(arg) do
    if String.ends_with?(arg, ";"),
      do: String.slice(arg, 0..-2//1) <> "\\;",
      else: arg
  end

  # An argument goes inside tmux single quotes, where nothing is special but the quote itself.
  defp quote_arg(arg), do: "'" <> String.replace(arg, "'", ~S('\'')) <> "'"

  # Total over the line: one tmux could not have printed is kept, whole, as a problem.
  defp pane_info(line) do
    with [pane, start, session, tag] <- String.split(line, "\t", parts: 4),
         [pid, time] <- String.split(start, "@"),
         {_, ""} <- Integer.parse(pid),
         {_, ""} <- Integer.parse(time) do
      %{pane: pane, session: session, tag: if(tag == "", do: nil, else: tag), start: start}
    else
      _ -> {:malformed, line}
    end
  end

  defp remove_socket(%__MODULE__{} = s, path) do
    case Shell.run(s.host, s.rm, ["-f", "--", path], timeout: s.timeout) do
      {:ok, %{status: 0}} -> {:ok, :killed}
      {:ok, %{status: status, output: out}} -> {:unknown, {:socket_left, path, status, out}}
      other -> other
    end
  end

  defp run(%__MODULE__{} = s, args, scope \\ []) do
    [program | words] = scope ++ tmux_argv(s, args)
    Shell.run(s.host, program, words, timeout: s.timeout)
  end

  # tmux on this server, with its config, and `args`. `-u` because a client whose locale is not
  # UTF-8 (a command over a non-interactive ssh has an empty `LANG`) writes each tab and each
  # non-ASCII byte of a format's output as `_`, and every parser here splits on tabs (F-328).
  defp tmux_argv(%__MODULE__{server: server} = s, args) do
    socket =
      case server do
        {:name, name} -> ["-L", name]
        {:socket, path} -> ["-S", path]
      end

    [s.tmux, "-u" | socket] ++ ["-f", s.config | args]
  end

  # The client that may start the server runs in a scope of its own, named anew each time.
  defp scope(%__MODULE__{host: %Host{scope: :none}}), do: []

  defp scope(%__MODULE__{server: {_, name}} = s) do
    key =
      :erlang.md5(s.host.name <> "\0" <> name)
      |> Base.encode16(case: :lower)
      |> binary_part(0, 12)

    unit = "caf-#{key}-tmux-#{System.os_time(:microsecond)}-#{System.unique_integer([:positive])}"
    Host.scope_argv(s.host, s.systemd_run, unit)
  end

  defp failure({:ok, %{status: 1, output: out}}) do
    if no_server?(out), do: {:refused, :no_server}, else: {:unknown, {:tmux, 1, out}}
  end

  defp failure({:ok, %{status: status, output: out}}), do: {:unknown, {:tmux, status, out}}
  defp failure(other), do: other

  # F-422: a client that reaches the server as it exits gets "server exited unexpectedly", and the
  # server is gone by the time it answers, as with the other two.
  defp no_server?(out),
    do:
      String.starts_with?(out, [
        "no server running on",
        "error connecting to",
        "server exited unexpectedly"
      ])
end
