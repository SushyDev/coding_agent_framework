defmodule CodingAgentFramework.Programs do
  @moduledoc """
  The absolute path of every program the framework runs on one host: tmux, dtach, claude, git
  and gh, rsync, ssh and flock (a copy's sync), and the POSIX tools sh, sleep, rm, kill, env,
  ps, cat, tail, head, mkdir and mkfifo (a headless delegate's stdin is a FIFO), wc (a service's log
  offset at its start), nc (a service's port wait), lsof (whether a forward's own ssh holds
  its local port), curl (a main session's waiter hook, `Intake.waiter_hook/5`) and ssh_keygen
  (`ssh-keygen`, which git signs and checks a commit with, `CodingAgentFramework.ToolHome`),
  sysctl (macOS's memory-pressure level, the `Scheduler`'s pressure there), systemd_run
  (`systemd-run`, which starts a held process in its own scope on a host whose `scope` is
  `:systemd_user`, `CodingAgentFramework.Host`) and systemctl (which reads and stops such a
  scope, `CodingAgentFramework.Holder.Process.settle_scope/3`), busctl (with which a run asks for a scope
  that has its weight, `CodingAgentFramework.Runs.prepare/5`), and nice, which starts each held program and
  heavy run at its class's CPU niceness (F-312, `CodingAgentFramework.Holder.Process`), and
  locale, which tells whether a host has the locale its commands run in (F-332), and id, which
  tells which user the tree runs as (F-467, `CodingAgentFramework.Home.Owner`), and caffeinate,
  which keeps a macOS host awake while work runs on a host that is `awake` (F-663,
  `CodingAgentFramework.Host.awake_argv/3`).

  The paths are found once, by the host's own shell (`command -v`), so no later call looks a
  program up through a `PATH`: a long `PATH` searched on the VM's file server slowed every file
  call. They can also be given outright with `new/2`. `Holder`, `Tmux.CLI`, `Registry` and `Transcripts` take
  the paths they run from here.

  The library reads no environment: the embedding app hands the paths in. On this machine they can be
  the store paths devenv exports as `CAF_<NAME>`, such as `CAF_TMUX` or `CAF_SH` (see
  `devenv.nix`). A remote host has its own programs, so `find/3` looks them up there, with that
  host's shell, over ssh.

  It also names the host's operating system (`os/1`), which bounds what one launch's argument
  carries (`CodingAgentFramework.ClaudeCLI.prompt_max/1`): `find/3` reads it with `uname -s`
  beside the paths, and `new/3` takes it as `os:`, a local host's being this VM's own
  (`local_os/0`).

  It also names the character map the host's commands run in (`charmap/1`): `find/3` reads it
  with `locale charmap` beside the paths, in the locale `CodingAgentFramework.Shell` sets
  there. POSIX's `locale` prints `UTF-8` for a UTF-8 locale on Linux and macOS alike, and the
  `C` locale's own map for one the host lacks (`ANSI_X3.4-1968` on glibc, `US-ASCII` on
  macOS), so the host's lack shows in what it prints, not in a guess by its kind.

      iex> host = CodingAgentFramework.Host.local("laptop", "/run/bin/kill")
      iex> {:ok, programs} = CodingAgentFramework.Programs.new(host, %{tmux: "/run/bin/tmux"})
      iex> CodingAgentFramework.Programs.fetch(programs, :tmux)
      {:ok, "/run/bin/tmux"}
      iex> CodingAgentFramework.Programs.fetch(programs, :gh)
      {:refused, {:no_program, :gh}}
      iex> CodingAgentFramework.Programs.take(programs, [:tmux, :rm, :sh])
      {:refused, {:no_program, [:rm, :sh]}}
  """

  alias CodingAgentFramework.{Host, Shell}

  @enforce_keys [:host, :paths]
  defstruct [:host, :paths, os: :unknown, charmap: :unknown]

  @type name ::
          :tmux
          | :dtach
          | :claude
          | :git
          | :gh
          | :rsync
          | :ssh
          | :flock
          | :sh
          | :sleep
          | :rm
          | :mv
          | :kill
          | :env
          | :ps
          | :cat
          | :tail
          | :head
          | :mkdir
          | :mkfifo
          | :df
          | :nc
          | :wc
          | :lsof
          | :curl
          | :ssh_keygen
          | :sysctl
          | :systemd_run
          | :systemctl
          | :busctl
          | :nice
          | :locale
          | :id
          | :caffeinate
  @type os :: :darwin | :linux | :unknown
  @type t :: %__MODULE__{
          host: Host.t(),
          paths: %{name => String.t()},
          os: os,
          charmap: String.t() | :unknown
        }

  @names [
    :tmux,
    :dtach,
    :claude,
    :git,
    :gh,
    :rsync,
    :ssh,
    :flock,
    :sh,
    :sleep,
    :rm,
    :mv,
    :kill,
    :env,
    :ps,
    :cat,
    :tail,
    :head,
    :mkdir,
    :mkfifo,
    :df,
    :nc,
    :wc,
    :lsof,
    :curl,
    :ssh_keygen,
    :sysctl,
    :systemd_run,
    :systemctl,
    :busctl,
    :nice,
    :locale,
    :id,
    :caffeinate
  ]
  # The one fixed path in the library: `find/3` needs a shell to find the rest, sh included.
  @sh "/bin/sh"
  @find ~S"""
  printf 'os\t%s\n' "$(uname -s)"
  for n do
    p=$(command -v "$n") || p=
    case $p in
      /*) ;;
      *)
        # A builtin (kill, echo, test, ...) answers `command -v` with its bare name; the
        # program is then the first executable regular file of that name on the PATH.
        p=
        old=$IFS; IFS=:
        for d in $PATH; do
          if [ -f "${d:-.}/$n" ] && [ -x "${d:-.}/$n" ]; then p="${d:-.}/$n"; break; fi
        done
        IFS=$old
        ;;
    esac
    printf '%s\t%s\n' "$n" "$p"
  done
  if p=$(command -v locale); then printf 'charmap\t%s\n' "$("$p" charmap 2>/dev/null)"; fi
  """

  @doc "The names a host's programs are known by."
  @spec names() :: [name]
  def names, do: @names

  @doc """
  Takes paths given outright. Each must be absolute; nothing is run. Option `os:` names the
  host's operating system (`os/1`); unless given, a local host's is this VM's own
  (`local_os/0`) and a remote host's `:unknown`.
  """
  @spec new(Host.t(), %{name => String.t()}, keyword) :: {:ok, t} | {:refused, term}
  def new(%Host{} = host, paths, opts \\ []) when is_map(paths) do
    os =
      Keyword.get_lazy(opts, :os, fn ->
        if host.reach == :local, do: local_os(), else: :unknown
      end)

    case Enum.reject(paths, fn {name, path} -> name in @names and absolute?(path) end) do
      [] -> {:ok, %__MODULE__{host: host, paths: paths, os: os}}
      bad -> {:refused, {:bad_paths, Map.new(bad)}}
    end
  end

  @doc """
  The host's operating system: `:darwin`, `:linux`, or `:unknown` (another kernel, or a remote
  host whose paths were given without it).
  """
  @spec os(t) :: os
  def os(%__MODULE__{os: os}), do: os

  @doc """
  What `locale charmap` printed on the host, in the locale its commands run in: `"UTF-8"` when
  the host has that locale; `:unknown` when the paths were given outright, or the host has no
  `locale`.
  """
  @spec charmap(t) :: String.t() | :unknown
  def charmap(%__MODULE__{charmap: charmap}), do: charmap

  @doc """
  This VM's operating system, as `os/1` names it. Every agent runs on the workstation, which is
  where the framework's VM runs.
  """
  @spec local_os() :: os
  def local_os do
    case :os.type() do
      {:unix, :darwin} -> :darwin
      {:unix, :linux} -> :linux
      _other -> :unknown
    end
  end

  # A name's program on the host: `ssh_keygen` is `ssh-keygen`.
  defp command(name), do: name |> Atom.to_string() |> String.replace("_", "-")

  # What `uname -s` prints on each kernel the framework knows.
  defp os_named("Darwin"), do: :darwin
  defp os_named("Linux"), do: :linux
  defp os_named(_other), do: :unknown

  @doc """
  Finds `names` with the host's `/bin/sh`. Every name must resolve to an absolute path.

  `/bin/sh` is the only fixed program path in the library: something must find the rest, and
  POSIX puts a shell there on every host. Every other module runs the paths found here or given.

  A name that is also a shell builtin (`kill`, `echo`, `test`) is looked up on the `PATH` for an
  executable file, in the same shell run. A relative `PATH` entry gives a relative path, which
  is not absolute and so counts as not found.

  With `path:` the lookup runs with that `PATH` instead of the one the host's shell starts with:
  a remote host's programs are found on the `PATH` they will run with, not the one ssh gives.

  Returns `{:refused, {:not_found, names}}` naming each one that did not.
  """
  @spec find(Host.t(), [name], keyword) :: {:ok, t} | {:refused, term} | {:unknown, term}
  def find(%Host{} = host, names, opts \\ [timeout: 10_000]) do
    {path, opts} = Keyword.pop(opts, :path)
    commands = Enum.map(names, &command/1)

    # The PATH goes as an argument, never inside the script, so no text of it is ever run.
    args =
      if path,
        do: ["-c", ~S(PATH=$1; export PATH; shift; ) <> @find, "sh", path | commands],
        else: ["-c", @find, "sh" | commands]

    with [] <- names -- @names,
         {:ok, %{status: 0, output: out}} <- Shell.run(host, @sh, args, opts) do
      read(host, out, names)
    else
      unknown_names when is_list(unknown_names) -> {:refused, {:unknown_names, unknown_names}}
      {:ok, %{status: status, output: out}} -> {:unknown, {:sh, status, out}}
      other -> other
    end
  end

  @doc ~S"""
  Reads `text`, lines as `find/3`'s shell prints them: `os` and what `uname -s` printed, each
  program's command and its path, and optionally `charmap` and what `locale charmap` printed,
  each pair split by a tab. The pool host module writes its `/etc/caf-host/programs` in this
  shape (F-375), so a pool host's programs are read, not found. Every one of `names` must have
  an absolute path; a name the framework does not know is skipped.

      iex> host = CodingAgentFramework.Host.ssh("box", "/run/bin/ssh", "box", "/run/bin/kill")
      iex> text = "os\tLinux\ndtach\t/p/bin/dtach\nsystemd-run\t/p/bin/systemd-run\nzsh\t/p/bin/zsh\n"
      iex> {:ok, programs} = CodingAgentFramework.Programs.read(host, text, [:dtach, :systemd_run])
      iex> {CodingAgentFramework.Programs.os(programs), programs.paths.systemd_run}
      {:linux, "/p/bin/systemd-run"}
      iex> CodingAgentFramework.Programs.read(host, text, [:dtach, :tmux])
      {:refused, {:not_found, [:tmux]}}
  """
  @spec read(Host.t(), String.t(), [name]) :: {:ok, t} | {:refused, {:not_found, [name]}}
  def read(%Host{} = host, text, names) when is_binary(text) do
    # Each word trimmed of blanks and a `\r`, so a path left empty is not absolute and is dropped.
    lines =
      for l <- String.split(text, "\n", trim: true),
          do: l |> String.split("\t", parts: 2) |> Enum.map(&String.trim/1)

    # A line that is not the os's is nil, so the read never takes another line (F-336).
    os =
      Enum.find_value(
        lines,
        :unknown,
        &with(["os", os] <- &1, do: os_named(os), else: (_ -> nil))
      )

    charmap =
      Enum.find_value(lines, :unknown, &with(["charmap", c] <- &1, do: c, else: (_ -> nil)))

    known = Map.new(@names, &{command(&1), &1})

    found =
      for [command, path] <- lines,
          Map.has_key?(known, command),
          absolute?(path),
          into: %{},
          do: {known[command], path}

    case Enum.reject(names, &Map.has_key?(found, &1)) do
      [] -> {:ok, %__MODULE__{host: host, paths: found, os: os, charmap: charmap}}
      missing -> {:refused, {:not_found, missing}}
    end
  end

  @doc "The path of one program, or a refusal naming it."
  @spec fetch(t, name) :: {:ok, String.t()} | {:refused, {:no_program, name}}
  def fetch(%__MODULE__{paths: paths}, name) do
    case Map.fetch(paths, name) do
      {:ok, path} -> {:ok, path}
      :error -> {:refused, {:no_program, name}}
    end
  end

  @doc """
  The paths of several programs as a map, or one refusal naming every one that is missing.
  """
  @spec take(t, [name]) :: {:ok, %{name => String.t()}} | {:refused, {:no_program, [name]}}
  def take(%__MODULE__{paths: paths}, names) do
    case Enum.reject(names, &Map.has_key?(paths, &1)) do
      [] -> {:ok, Map.take(paths, names)}
      missing -> {:refused, {:no_program, missing}}
    end
  end

  defp absolute?(path), do: is_binary(path) and Path.type(path) == :absolute
end
