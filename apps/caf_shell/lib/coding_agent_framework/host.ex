defmodule CodingAgentFramework.Host do
  @moduledoc """
  A machine that runs jobs and services, and how it is reached: on this machine, or over ssh.

  It is data only. `CodingAgentFramework.Shell` runs programs on it, and every key of the
  host layer starts with its `name`.

  It names the programs of this machine that reach it: `ssh` to start a run on a remote host,
  and `kill` to end a run's process group past its timeout. Each run is a process on this
  machine (the program itself, or its ssh), so `kill` is this machine's even for a remote host,
  and comes from this machine's `CodingAgentFramework.Programs` or the caller.

  A host reached over ssh may name `options` that every ssh to it takes before its destination:
  the framework home's ssh config and known hosts (`CodingAgentFramework.ToolHome.ssh_options/1`),
  so ssh learns a host's key into the home, never into the person's own folder (F-155).

  A host names its `scope`, the launcher each process meant to outlive the app starts under
  (F-274): `:none` by default, or `:systemd_user`, where `CodingAgentFramework.Holder` and
  `CodingAgentFramework.Tmux.CLI` start each `dtach -n` holder and the tmux server through
  `systemd-run --user --scope`, so a stop of the app's own systemd unit does not end them. The
  host's config says it; nothing detects it.

  A host may be `awake` (F-663): each process the framework starts there for work, a held
  program and each host side of a copy's sync or setup step, then runs beside
  `caffeinate -i -s -w <pid>` (`awake_argv/3`), so a macOS host neither idle-sleeps nor
  throttles its network while it runs. `false` by default; the host's declaration says it
  (`CodingAgentFramework.Hosts`), and nothing detects it.

  A host reached over ssh names its `locale` (F-332), a UTF-8 locale it has: `"C.UTF-8"`
  unless given, which Linux (glibc 2.35 and later) and macOS both have. A command over a
  non-interactive ssh starts with an empty `LANG`, so its locale would be `C`, and every
  program it starts, a tmux server and its panes included, would mangle text past ASCII.
  `CodingAgentFramework.Shell` sets `LC_ALL` and `LANG` to the host's locale on every command it
  sends there. A host on this machine has none (`nil`): its programs run in this VM's locale.

      iex> CodingAgentFramework.Host.local("laptop", "/run/bin/kill")
      %CodingAgentFramework.Host{name: "laptop", reach: :local, kill: "/run/bin/kill", options: [],
        scope: :none, locale: nil, awake: false}

      iex> CodingAgentFramework.Host.local("box", "/run/bin/kill", scope: :systemd_user).scope
      :systemd_user

      iex> CodingAgentFramework.Host.ssh("box", "/run/bin/ssh", "agent@box", "/run/bin/kill")
      %CodingAgentFramework.Host{name: "box", reach: {:ssh, "/run/bin/ssh", "agent@box"},
        kill: "/run/bin/kill", options: [], scope: :none, locale: "C.UTF-8", awake: false}

      iex> CodingAgentFramework.Host.ssh("box", "/run/bin/ssh", "box", "/run/bin/kill",
      ...>   locale: "en_US.UTF-8").locale
      "en_US.UTF-8"

      iex> host = CodingAgentFramework.Host.ssh("box", "/run/bin/ssh", "agent@box", "/run/bin/kill",
      ...>   options: ["-F", "/caf/ssh/config"])
      iex> CodingAgentFramework.Host.ssh_options(host)
      ["-F", "/caf/ssh/config"]
  """

  @enforce_keys [:name, :reach, :kill]
  defstruct [:name, :reach, :kill, options: [], scope: :none, locale: nil, awake: false]

  @type reach :: :local | {:ssh, ssh_path :: String.t(), destination :: String.t()}
  @type scope :: :none | :systemd_user
  @type t :: %__MODULE__{
          name: String.t(),
          reach: reach,
          kill: String.t(),
          options: [String.t()],
          scope: scope,
          locale: String.t() | nil,
          awake: boolean
        }

  @scopes [:none, :systemd_user]
  @locale "C.UTF-8"
  # The pool host module's user and its profile (`nix/host`, F-367).
  @caf "caf"
  @caf_path "/etc/profiles/per-user/caf/bin"
  # The module's default homes of `caf`: NixOS's, then nix-darwin's.
  @caf_homes ["/var/lib/caf", "/Users/caf"]
  # $1 caffeinate; then the command, exec'd so it keeps this shell's pid, which caffeinate
  # waits on. caffeinate reads none of the command's input and writes none of its output, so a
  # dtach terminal or an ssh channel closes when the command ends, not when caffeinate does.
  @awake ~S"""
  c=$1; shift
  "$c" -i -s -w $$ </dev/null >/dev/null 2>&1 &
  exec "$@"
  """

  @doc "The scopes a host may name: `:none` and `:systemd_user`."
  @spec scopes() :: [scope]
  def scopes, do: @scopes

  @doc """
  A host reached on this machine, with the absolute path of this machine's kill. Option
  `scope:`, the launcher of its held processes (`:none` by default).
  """
  @spec local(String.t(), String.t(), keyword) :: t
  def local(name, kill, opts \\ []) when is_binary(name) and is_binary(kill),
    do: %__MODULE__{name: name, reach: :local, kill: kill, scope: scope!(opts)}

  @doc """
  A host reached over ssh, with the absolute paths of this machine's ssh and kill. Options:
  `options:`, words every ssh to it takes before its destination (none by default);
  `scope:`, the launcher of its held processes (`:none` by default); and `locale:`, the UTF-8
  locale every command there runs in (`"C.UTF-8"` by default), a name of letters, digits and
  `_.@-` only.
  """
  @spec ssh(String.t(), String.t(), String.t(), String.t(), keyword) :: t
  def ssh(name, ssh_path, destination, kill, opts \\ [])
      when is_binary(name) and is_binary(ssh_path) and is_binary(destination) and is_binary(kill) do
    options = Keyword.get(opts, :options, [])
    true = Enum.all?(options, &is_binary/1)

    %__MODULE__{
      name: name,
      reach: {:ssh, ssh_path, destination},
      kill: kill,
      options: options,
      scope: scope!(opts),
      locale: locale!(opts)
    }
  end

  @doc """
  The words that start a held process on `host` in the scope unit `unit`, `systemd_run` being
  the host's `systemd-run`: none on a host whose `scope` is `:none`.

  `--quiet` keeps systemd-run's notice out of the output a caller reads.
  `--expand-environment=no` keeps the command's words as given: `systemd-run --scope` would
  otherwise read `$$` or `"$@"` in a script as its own variables.

  `stop_within`, in ms, is the unit's own stop bound (F-1016): systemd kills what still runs in
  the scope that long after a stop's TERM. With nil, the default, the unit has the bound of the
  host's user manager.

      iex> host = CodingAgentFramework.Host.local("box", "/run/bin/kill", scope: :systemd_user)
      iex> CodingAgentFramework.Host.scope_argv(host, "/usr/bin/systemd-run", "caf-1-alpha")
      ["/usr/bin/systemd-run", "--user", "--scope", "--collect", "--quiet",
       "--expand-environment=no", "--unit=caf-1-alpha"]
      iex> host |> CodingAgentFramework.Host.scope_argv("/bin/sr", "u", 10_000) |> List.last()
      "--property=TimeoutStopSec=10000ms"
      iex> CodingAgentFramework.Host.scope_argv(%{host | scope: :none}, nil, "caf-1-alpha")
      []
  """
  @spec scope_argv(t, String.t() | nil, String.t(), pos_integer | nil) :: [String.t()]
  def scope_argv(host, systemd_run, unit, stop_within \\ nil)
  def scope_argv(%__MODULE__{scope: :none}, _systemd_run, _unit, _stop_within), do: []

  def scope_argv(%__MODULE__{scope: :systemd_user}, systemd_run, unit, stop_within)
      when is_binary(systemd_run),
      do:
        [
          systemd_run,
          "--user",
          "--scope",
          "--collect",
          "--quiet",
          "--expand-environment=no",
          "--unit=" <> unit
        ] ++ stop_property(stop_within)

  defp stop_property(nil), do: []

  defp stop_property(ms) when is_integer(ms) and ms > 0,
    do: ["--property=TimeoutStopSec=#{ms}ms"]

  @doc """
  The words that start a command on `host` under a sleep-preventing assertion for exactly the
  command's life (F-663), `sh` and `caffeinate` being the host's: none on a host that is not
  `awake`. Put before a command's words, they run `sh`, which starts `caffeinate -i -s -w` on
  its own pid in the background, then execs the command. So the command keeps that pid, its
  process group, its exit status and its signals, and caffeinate ends once that pid ends. `-i`
  keeps the system from idle sleep, and `-s` from any sleep while on AC power.

  caffeinate waits beside the command rather than wrapping it (`caffeinate -i -s <command>`):
  a wrapped command is caffeinate's child, so a held program's recorded pid would be
  caffeinate's, a signal to that pid would miss the command, and its exit status would be
  whatever caffeinate answers.

      iex> host = CodingAgentFramework.Host.ssh("mac", "/run/bin/ssh", "mac", "/run/bin/kill")
      iex> CodingAgentFramework.Host.awake_argv(host, "/bin/sh", "/usr/bin/caffeinate")
      []
      iex> [sh, "-c", _script, "caf-awake", c] =
      ...>   CodingAgentFramework.Host.awake_argv(%{host | awake: true}, "/bin/sh", "/usr/bin/caffeinate")
      iex> {sh, c}
      {"/bin/sh", "/usr/bin/caffeinate"}
  """
  @spec awake_argv(t, String.t() | nil, String.t() | nil) :: [String.t()]
  def awake_argv(%__MODULE__{awake: false}, _sh, _caffeinate), do: []

  def awake_argv(%__MODULE__{awake: true}, sh, caffeinate)
      when is_binary(sh) and is_binary(caffeinate),
      do: [sh, "-c", @awake, "caf-awake", caffeinate]

  @doc """
  The programs an `awake` host's work needs beside the rest (F-663): `[:caffeinate]`, or none.

      iex> host = CodingAgentFramework.Host.local("box", "/run/bin/kill")
      iex> {CodingAgentFramework.Host.awake_needs(host),
      ...>  CodingAgentFramework.Host.awake_needs(%{host | awake: true})}
      {[], [:caffeinate]}
  """
  @spec awake_needs(t) :: [atom]
  def awake_needs(%__MODULE__{awake: true}), do: [:caffeinate]
  def awake_needs(%__MODULE__{}), do: []

  @doc """
  The variables that set `host`'s locale (F-332): `LC_ALL` and `LANG`, or none on a host with
  no `locale`. `CodingAgentFramework.Shell` sets them on every command it sends to the host, and
  `CodingAgentFramework.Holder` on every program it holds there, whose environment it builds
  from nothing.

      iex> host = CodingAgentFramework.Host.ssh("box", "/run/bin/ssh", "box", "/run/bin/kill")
      iex> CodingAgentFramework.Host.locale_env(host)
      [{"LC_ALL", "C.UTF-8"}, {"LANG", "C.UTF-8"}]
      iex> CodingAgentFramework.Host.locale_env(CodingAgentFramework.Host.local("x", "/k"))
      []
  """
  @spec locale_env(t) :: [{String.t(), String.t()}]
  def locale_env(%__MODULE__{locale: nil}), do: []
  def locale_env(%__MODULE__{locale: locale}), do: [{"LC_ALL", locale}, {"LANG", locale}]

  @doc """
  `host` reached as `caf`, the user the pool host module makes (F-380), when its ssh destination
  names no user; a destination that names one, and a host on this machine, stay as they are.

      iex> host = CodingAgentFramework.Host.ssh("box", "/run/bin/ssh", "box", "/run/bin/kill")
      iex> CodingAgentFramework.Host.as_caf(host).reach
      {:ssh, "/run/bin/ssh", "caf@box"}
      iex> CodingAgentFramework.Host.as_caf(%{host | reach: {:ssh, "/run/bin/ssh", "me@box"}}).reach
      {:ssh, "/run/bin/ssh", "me@box"}
  """
  @spec as_caf(t) :: t
  def as_caf(%__MODULE__{reach: {:ssh, ssh, destination}} = host) do
    cond do
      String.contains?(destination, "@") -> host
      String.starts_with?(destination, "ssh://") -> %{host | reach: {:ssh, ssh, caf(destination)}}
      true -> %{host | reach: {:ssh, ssh, @caf <> "@" <> destination}}
    end
  end

  def as_caf(%__MODULE__{} = host), do: host

  @doc """
  Whether `host` is reached over ssh as `caf`, the pool host module's own user, whose `PATH` is
  its profile and whose git config is its own (F-380).

      iex> host = CodingAgentFramework.Host.ssh("box", "/run/bin/ssh", "caf@box", "/run/bin/kill")
      iex> CodingAgentFramework.Host.caf?(host)
      true
      iex> CodingAgentFramework.Host.caf?(%{host | reach: {:ssh, "/run/bin/ssh", "me@box"}})
      false
  """
  @spec caf?(t) :: boolean
  def caf?(%__MODULE__{reach: {:ssh, _ssh, destination}}),
    do: String.starts_with?(destination, [@caf <> "@", "ssh://" <> @caf <> "@"])

  def caf?(%__MODULE__{}), do: false

  @doc "The `PATH` of the `caf` user on a pool host: its profile alone (`nix/host`)."
  @spec caf_path() :: String.t()
  def caf_path, do: @caf_path

  @doc """
  Whether `dir` is in the home of `caf`, the pool host module's user: `/var/lib/caf` on NixOS or
  `/Users/caf` on darwin, the module's defaults, or a directory under one (F-375). Nothing of the
  host is read, so its OS is not known and either home is taken. A `dir` with a `..` step is
  judged by where the step leads.

      iex> CodingAgentFramework.Host.in_caf_home?("/var/lib/caf/caf")
      true
      iex> CodingAgentFramework.Host.in_caf_home?("/Users/caf")
      true
      iex> CodingAgentFramework.Host.in_caf_home?("/var/lib/caf/../srv")
      false
      iex> CodingAgentFramework.Host.in_caf_home?("/var/lib/cafe/caf")
      false
  """
  @spec in_caf_home?(String.t()) :: boolean
  def in_caf_home?("/" <> _ = dir) do
    dir = Path.expand(dir)
    Enum.any?(@caf_homes, &(dir == &1 or String.starts_with?(dir, &1 <> "/")))
  end

  def in_caf_home?(_dir), do: false

  @doc "The words every ssh to `host` takes before its destination."
  @spec ssh_options(t) :: [String.t()]
  def ssh_options(%__MODULE__{options: options}), do: options

  defp caf("ssh://" <> rest), do: "ssh://" <> @caf <> "@" <> rest

  defp locale!(opts) do
    locale = Keyword.get(opts, :locale, @locale)
    true = is_binary(locale) and locale =~ ~r/\A[A-Za-z0-9_.@-]+\z/
    locale
  end

  defp scope!(opts) do
    scope = Keyword.get(opts, :scope, :none)
    true = scope in @scopes
    scope
  end
end
