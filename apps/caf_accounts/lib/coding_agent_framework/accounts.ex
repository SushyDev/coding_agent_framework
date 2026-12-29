defmodule CodingAgentFramework.Accounts do
  @moduledoc """
  The Claude accounts of one framework instance, each with its own config directory
  `<home>/accounts/<account>/claude` under the instance's home. The embedding app gives the home and
  the account names; the library reads no environment, and never reads or writes `~/.claude` or
  anything outside the home.

  `prepare/3` writes what an account's sessions run with, from data, before any launch. Claude
  Code keeps files of its own in a config directory and rewrites them while it runs, so a
  write there races its saves. In Claude Code 2.1.322 these are `.claude.json` (its global
  state, which also holds MCP servers added with `claude mcp add`), `.credentials.json`,
  `settings.json` (written when a person changes a setting in a session), and the state it
  keeps in `projects/`, `sessions/`, `todos/`, `logs/` and the like. The framework touches none
  of them but two keys of `.claude.json`, each under Claude Code's own lock: `trust/3` marks a
  worktree the framework made as trusted, and `side_panel_off/1` closes the diff side panel
  (`diffSidebarOpen`); and in `settings.json` the managed rules, the live keys and
  `cleanupPeriodDays` (`KeepChats`), which `prepare/3` writes. Otherwise it writes only its own files under
  `<config>/framework/`, which Claude Code reads because each launch names them
  (`CodingAgentFramework.ClaudeCLI`) and never writes:

  - `parent.settings.json` and `delegate.settings.json`: the account's settings and hooks,
    loaded with `--settings`. They differ in the caller's settings for one kind
    (`prepare/3`'s `:by_kind`, F-446) and in `remoteControlAtStartup`: true for a main session
    and false for every delegate, headless or interactive (Remote Control follows the kind, not
    the role), since
    2.1.322 has a flag to turn Remote Control on but none to turn it off. Both set
    `autoContinueAtUsageLimit` true, whatever the caller's settings say:
    at a usage limit under 24 hours away an interactive session waits and goes on by itself, as
    `Limit.tla`'s own wait does (`docs/design.md`, "Usage limits"). The hooks need no matcher
    of their own for a limit: Intake's post every `StopFailure` and `Notification`. Both carry
    `skillOverrides` with `"auto-mode-setup": "off"` (`skill_overrides/0`, F-285): Claude Code
    otherwise offers "Teach auto mode about your environment?" at a turn's end once auto mode
    has blocked a few actions, and on a delegate the offer comes back every turn and holds its
    messages. The caller's other `skillOverrides` entries are kept, and the framework's wins.
    Both also have `allowed_tools/0` in `permissions.allow` (F-298), added to the caller's;
  - `mcp.json`: the MCP servers, loaded with `--mcp-config` and `--strict-mcp-config`, so no
    server from `.claude.json` joins them;
  - `agents/<agent>.settings.json`: an agent's own settings over the account's (`overlay/5`),
    which `Sessions` writes at every start and resume (F-895), for a delegate with
    `includeGitInstructions: false` under them (F-200);
  - `statusline.sh`, when `prepare/3` is given the host's `Programs`: the settings' `statusLine`
    command. Claude Code hands it a JSON text with the account's rate limits; it copies a text
    that has the weekly window to `usage_file/2`, which `CodingAgentFramework.Usage` reads, and
    every text to `<status_dir/1>/<session id>.json`, one file per session, the newest reading
    of each (F-347), which `CodingAgentFramework.Registry` reads beside the session's file. It
    prints nothing. The setting has `refreshInterval` 10 (seconds, F-357): Claude Code draws
    on a change and also every interval, so an idle session's reading stays newer than
    `Mailbox`'s `switch_fresh:` (30 s), at one run of the script per session per interval.

  This module works on this machine's file system; see `docs/build-notes/F-15.md`.

      iex> {:ok, accounts} = CodingAgentFramework.Accounts.new("/srv/caf", ["work", "home"])
      iex> CodingAgentFramework.Accounts.config_dir(accounts, "work")
      {:ok, "/srv/caf/accounts/work/claude"}
      iex> CodingAgentFramework.Accounts.config_dir(accounts, "other")
      {:refused, {:unknown_account, "other"}}
  """

  alias CodingAgentFramework.Accounts.{Account, Declared, KeepChats, LiveKeys, UserFile}
  alias CodingAgentFramework.{Intake, Programs}
  require Logger

  @enforce_keys [:home, :names]
  defstruct [:home, :names]

  @type t :: %__MODULE__{home: String.t(), names: [String.t()]}

  @name ~r/\A[a-z0-9][a-z0-9_-]{0,31}\z/
  # An agent's name, as a file name.
  @agent ~r/\A[A-Za-z0-9][A-Za-z0-9_.-]{0,63}\z/
  @rules ~w(allow deny ask additionalDirectories)
  @skill_overrides %{"auto-mode-setup" => "off"}
  # The status line's `refreshInterval`, in seconds (F-357): the 2.1.322 bundle takes at least 1
  # (`Math.max(1,n)*1000`) and redraws at that period beside its event-driven draws. Under
  # `Mailbox`'s `switch_fresh:` (30 s) by a margin, so an idle session always has a fresh reading.
  @refresh 10
  # F-298: the operator's rule (ask 559). Auto mode's check refuses a publish asked for in a
  # message rather than a typed prompt, so every session the framework starts may use the tool.
  # F-447: the operator's rule too. A capture of an agent's screen only reads, and every session
  # may make one, as it may read the tree.
  @allowed_tools ["Artifact", "mcp__caf__screen"]

  @doc """
  The accounts `names` under `home`, an absolute path. Nothing is written.

  Returns `{:refused, {:bad_home, home}}` or `{:refused, {:bad_names, names}}` naming each name
  that is not lowercase letters, digits, `_` and `-` (it becomes a directory name).
  """
  @spec new(String.t(), [String.t()]) :: {:ok, t} | {:refused, term}
  def new(home, names) when is_list(names) do
    cond do
      not (is_binary(home) and Path.type(home) == :absolute) ->
        {:refused, {:bad_home, home}}

      (bad = Enum.reject(names, &(is_binary(&1) and &1 =~ @name))) != [] ->
        {:refused, {:bad_names, bad}}

      true ->
        {:ok, %__MODULE__{home: Path.expand(home), names: Enum.uniq(names)}}
    end
  end

  @doc "An account's config directory, whether or not it exists yet."
  @spec config_dir(t, String.t()) :: {:ok, String.t()} | {:refused, {:unknown_account, term}}
  def config_dir(%__MODULE__{} = accounts, name) do
    if name in accounts.names,
      do: {:ok, Path.join([accounts.home, "accounts", name, "claude"])},
      else: {:refused, {:unknown_account, name}}
  end

  @doc """
  The file an account's status line command writes, `<home>/usage/<account>.json`, outside its
  config directory so that no file there is one Claude Code might write.
  """
  @spec usage_file(t, String.t()) :: {:ok, String.t()} | {:refused, {:unknown_account, term}}
  def usage_file(%__MODULE__{} = accounts, name) do
    with {:ok, _} <- config_dir(accounts, name),
         do: {:ok, Path.join([accounts.home, "usage", name <> ".json"])}
  end

  @doc """
  Where the status line command keeps each session's newest reading (F-347), one
  `<session id>.json` per session: `<config dir>/framework/status`, beside the account's other
  framework files. `CodingAgentFramework.Registry`'s read names the same folder.

      iex> CodingAgentFramework.Accounts.status_dir("/srv/caf/accounts/work/claude")
      "/srv/caf/accounts/work/claude/framework/status"
  """
  @spec status_dir(String.t()) :: String.t()
  def status_dir(config_dir), do: Path.join([config_dir, "framework", "status"])

  @doc """
  Creates the account's config directory and writes its framework files from `data`:
  `:settings` (a map of Claude Code settings), `:by_kind` (`%{main: settings, delegate:
  settings}`, laid over `:settings` in the parent file or the delegate file only, with
  `permissions` rule lists added as `overlay/5` adds them, and a key set to nil dropped from
  that kind's file), `:hooks` (the settings' `hooks` map) and
  `:mcp_servers` (a map of server name to its config) and `:programs` (the host's `Programs`,
  for the status line command, which needs its sh and cat) and `:intake` (`%{port: port, secret:
  secret}`, with `secret_file:`, the secret's path, for the command hook, and `tools:`, the tool
  callbacks the app gives `Intake`: the http hooks of
  `CodingAgentFramework.Intake.hooks/4`, after any `:hooks` of the same event, and with
  `:session_start` the command hook of `CodingAgentFramework.Intake.start_hook/4`, which needs
  `:programs`' sh and curl; on another host's node `closed: true` makes `PreToolUse` the command
  hook of `CodingAgentFramework.Intake.closed_hook/4`, which needs `secret_file:` and
  `:programs`), each optional. A file is written whole to a temporary name and renamed, so a
  launch never reads half of one. Each agent's own file an earlier start wrote
  (`agents/<agent>.settings.json`, `overlay/5`) then gets the framework's entries of this build
  (`allowed_tools/0`, `skill_overrides/0`), its other entries kept, written the same way; one
  that already has them is not written, and one that cannot be read or written is skipped and
  logged (F-447). The account's own `settings.json` gets the rules of `managed_rules/1` it lacks,
  and at least the `cleanupPeriodDays` of `:settings` (`KeepChats`, F-1053), which stays in the
  launch files too. A link there, or a file that is no JSON object, is left as it is, and the log
  names the account and says that its old chats may be deleted.

  With `:live` (`%{db: path, host: host, rev: rev}`: the file and the host of `LiveKeys`' rows,
  and the `rev` of the declaration (`Accounts.Declared`) that `:settings` are; and `taken_back:`,
  a function of the connection, the account and the keys that `LiveKeys.taken_back/2` answers,
  which runs in the write that stores them) that file
  also gets the live keys of `:settings` (F-895), which running sessions then take up with no
  restart. `:settings` still says the value: another one there is set back, up to
  `LiveKeys.decide/4`'s bound. A live key leaves the launch files only once it was seen in
  `settings.json`, and is in them while that file is a link, is no JSON object or keeps
  changing (`UserFile.update/3`), which is logged with the account and the keys. Without
  `:live` every key stays in the launch files.

  The embedding app prepares each account at its
  tree's start, before any part runs, so no launch of the tree reads a file being written.

  Returns `{:ok, account}` (see `ready/2`), or `{:refused, reason}` for an unknown account,
  data that is not JSON, a `:by_kind` out of shape (`{:bad, :by_kind}`) or rows' file that stays
  busy (`{:sqlite, reason}`), or `{:unknown, {path, reason}}` when a write fails.
  """
  @spec prepare(t, String.t(), map) :: {:ok, Account.t()} | {:refused, term} | {:unknown, term}
  def prepare(%__MODULE__{} = accounts, name, data) when is_map(data) do
    with {:ok, step} <- step(accounts, name, data),
         :ok <- mkdir(Path.join(step.dir, "framework")),
         :ok <- Enum.reduce_while(step.line.dirs, :ok, &halt_unless_ok(mkdir(&1), &2)),
         :ok <- write_all(step.line.files),
         :ok <- refresh_overlays(step.dir),
         {:ok, done} <- live_step(step, CodingAgentFramework.Store.start_bound()) do
      # No file of a person's stops a start: the launch files keep what it lacks.
      if done.skipped, do: Logger.warning("caf accounts: " <> skipped_text(step, done))
      {:ok, step.account}
    end
  end

  @doc """
  Writes the settings an act declared in a running tree (`Accounts.Declared.act/4`) into a
  prepared account's files, by the same step a tree start takes (F-895): the launch files, then
  the live keys into the account's own `settings.json`, then the launch files without them.
  `data` is `prepare/3`'s, with the declared `:settings` (`Declared.settings/2`) and its `rev`.

  Answers `{:ok, %{in_settings: keys, skipped: reason | nil}}`: the live keys that
  `settings.json` has in force, and why it was not written, such as `{:symlink, path}`, when the
  launch files keep them. A `settings.json` that is no JSON object is refused with
  `{:refused, {:not_settings, path}}` and an account that is not prepared as `ready/2` does,
  both before anything is written. `{:refused, {:sqlite, reason}}` when the rows' file stays
  busy: each write to it waits `Store.busy_bound/0` and no longer. The launch files may then have
  the new values already, and the next call goes on from there.

      Accounts.apply_declared(accounts, "work", data)
      #=> {:ok, %{in_settings: ["idleCompaction"], skipped: nil}}
  """
  @spec apply_declared(t, String.t(), map) ::
          {:ok, %{in_settings: [String.t()], skipped: term}} | {:refused, term} | {:unknown, term}
  def apply_declared(%__MODULE__{} = accounts, name, data) when is_map(data) do
    with {:ok, _} <- ready(accounts, name),
         {:ok, step} <- step(accounts, name, data),
         :ok <- readable(step.dir),
         do: live_step(step, CodingAgentFramework.Store.busy_bound())
  end

  # The change answers no settings, so `update/3` reads and checks the file and writes nothing.
  defp readable(dir) do
    case UserFile.update(Path.join(dir, "settings.json"), fn _settings -> :readable end) do
      :readable -> :ok
      {:skip, _} -> :ok
      failed -> failed
    end
  end

  # What a tree start and an act both write an account's settings from. Nothing is written yet,
  # and data that cannot be encoded is refused here.
  defp step(accounts, name, data) do
    settings = Map.get(data, :settings, %{})

    with {:ok, kinds} <- by_kind(Map.get(data, :by_kind, %{})),
         {:ok, hooks} <- intake_hooks(data, name),
         {:ok, dir} <- config_dir(accounts, name),
         account = Account.at(name, dir),
         {:ok, line} <- status_line(accounts, name, dir, Map.get(data, :programs)),
         own = if(hooks, do: Map.put(line.settings, "hooks", hooks), else: line.settings),
         # The launch files without the live keys `out`, which `settings.json` holds.
         files = fn out ->
           shared = Map.drop(settings, out)
           encode(account, shared, kinds, own, Map.get(data, :mcp_servers, %{}))
         end,
         {:ok, _} <- files.([]) do
      live = live(name, data, settings, kinds)
      {:ok, %{account: account, dir: dir, line: line, files: files, shared: settings, live: live}}
    end
  end

  # The one live step (`LiveSettings.tla`): `wait` is all that a tree start and an act differ in.
  defp live_step(step, wait) do
    live = Map.put(step.live, :wait, wait)

    with {:ok, out} <- out(step.account, live),
         {:ok, texts} <- step.files.(out),
         :ok <- write_all(texts),
         {:ok, now_out, skipped} <- user_settings(step.dir, step.shared, live, out),
         :ok <- if(now_out == out, do: :ok, else: rewrite(step.files.(now_out))),
         do: {:ok, %{in_settings: now_out, skipped: skipped}}
  end

  defp rewrite({:ok, texts}), do: write_all(texts)
  defp rewrite(failed), do: failed

  # F-895: the live keys declared for the account's own `settings.json`, and where the rows of
  # the written ones are. With no such place no key moves: nothing would say whose it is.
  defp live(name, data, settings, kinds) do
    case data[:live] do
      nil ->
        %{name: name, at: nil, rev: nil, keys: %{}, file: []}

      %{db: db, host: host, rev: rev} = given ->
        %{
          name: name,
          at: %{db: db, host: host, account: name},
          rev: rev,
          keys: LiveKeys.declared(settings, kinds),
          taken_back: given[:taken_back],
          # `read:` is `UserFile.update/3`'s, which a test gives to change the file in between.
          file: given |> Map.take([:read]) |> Map.to_list()
        }
    end
  end

  # The keys the first write of the launch files leaves out: in force by their rows, and not in
  # the launch file of the last start. Any other declared key is in it until `settings.json`
  # is known to hold it.
  defp out(_account, %{at: nil}), do: {:ok, []}

  defp out(account, live) do
    with {:ok, rows} <- LiveKeys.read(live.at) do
      had =
        with {:ok, text} <- File.read(account.settings.parent),
             {:ok, %{} = old} <- JSON.decode(text),
             do: Map.keys(old),
             else: (_ -> [])

      {:ok, in_force(rows, live, [:writing, :written, :contested]) -- had}
    end
  end

  defp in_force(rows, live, states) do
    for key <- Map.keys(live.keys), row = rows[key], row.state in states, do: key
  end

  # F-447, F-895: Claude Code watches the account's own `settings.json` (its user settings) and
  # never the `--settings` file, so this is the one file a running session reads again. The
  # managed rules (`managed_rules/1`) missing from it are added, and none is ever removed, so a
  # rule a person added stays; the live keys are written by their rows, and `cleanupPeriodDays` is
  # only raised (F-1053). Every other key stays.
  #
  # Answers the live keys the launch files leave out, and why the file was not written, or nil. A
  # link, a busy file and one that is no JSON object are left as they are: the launch files carry
  # the rules and the keys this file lacks until the next step.
  defp user_settings(dir, shared, live, out) do
    with {:ok, managed} <- managed_rules(shared) do
      path = Path.join(dir, "settings.json")

      case UserFile.update(path, &user_change(&1, path, managed, shared, live), live.file) do
        {:ok, _} -> written(settle(live, out), nil)
        {:skip, reason} -> {:ok, [], reason}
        {:refused, {:not_settings, _} = reason} -> {:ok, [], reason}
        {:unknown, :file_busy} -> written(known(live, out), {:file_busy, path})
        failed -> failed
      end
    end
  end

  defp written({:ok, out}, skipped), do: {:ok, out, skipped}
  defp written(failed, _skipped), do: failed

  # The keys alone, never a value.
  defp skipped_text(%{live: live, shared: shared}, done) do
    stay = Map.keys(live.keys) -- done.in_settings
    keys = if stay == [], do: "no live key", else: Enum.join(stay, ", ")
    text = "#{live.name}: #{inspect(done.skipped)} skipped, the launch files keep: #{keys}"
    days = KeepChats.key()

    # A run without the launch files, such as a login, sweeps by what this file says.
    if shared[days],
      do: text <> "; the file may lack #{days}, so the account's old chats may be deleted",
      else: text
  end

  defp user_change(settings, path, managed, shared, live) do
    with {:ok, permissions} <- user_permissions(settings, path),
         {:ok, settings} <- live_change(settings, live) do
      settings = KeepChats.raise_to(settings, shared[KeepChats.key()])

      # An empty managed list adds no key: a new file holds only the entries.
      added =
        for {key, rules} <- managed, rules != [], into: %{} do
          have = Map.get(permissions, key, [])
          {key, have ++ (rules -- have)}
        end

      merged = Map.merge(permissions, added)

      {:ok,
       if(merged == permissions, do: settings, else: Map.put(settings, "permissions", merged))}
    end
  end

  # The rows are stored before the file is written, so a crash leaves no key of ours unknown.
  defp live_change(settings, %{at: nil}), do: {:ok, settings}

  defp live_change(settings, live) do
    with {:ok, rows} <- LiveKeys.read(live.at),
         {new, settings} = LiveKeys.decide(rows, settings, Map.take(live, [:rev, :keys]), now()),
         :ok <- LiveKeys.store(live.at, rows, new, wait: live.wait, also: also(live, rows, new)),
         do: {:ok, settings}
  end

  defp also(%{taken_back: nil}, _rows, _new), do: nil

  defp also(live, rows, new) do
    case LiveKeys.taken_back(rows, new) do
      [] -> nil
      keys -> &live.taken_back.(&1, live.name, keys)
    end
  end

  defp settle(%{at: nil}, _out), do: {:ok, []}

  defp settle(live, out) do
    with {:ok, rows} <- LiveKeys.read(live.at),
         :ok <- LiveKeys.store(live.at, rows, LiveKeys.settled(rows, now()), wait: live.wait),
         do: known(live, out)
  end

  # The keys seen in `settings.json`, and the contested ones the launch files did not have.
  defp known(%{at: nil}, _out), do: {:ok, []}

  defp known(live, out) do
    with {:ok, rows} <- LiveKeys.read(live.at) do
      contested = Enum.filter(in_force(rows, live, [:contested]), &(&1 in out))
      {:ok, Enum.sort(in_force(rows, live, [:written]) ++ contested)}
    end
  end

  defp now, do: System.os_time(:millisecond)

  @doc """
  The rules every account's own `settings.json` carries (F-447): the framework's
  `allowed_tools/0` and the shared settings' `permissions` lists `allow`, `deny` and `ask`.
  A rule only main sessions may use goes in a kind's settings instead (`prepare/3`'s
  `:by_kind`), since the account's settings reach delegates too.

      iex> CodingAgentFramework.Accounts.managed_rules(%{"permissions" => %{"deny" => ["WebFetch"]}})
      {:ok, %{"allow" => ["Artifact", "mcp__caf__screen"], "deny" => ["WebFetch"], "ask" => []}}
  """
  @spec managed_rules(map) :: {:ok, %{String.t() => [String.t()]}} | {:refused, term}
  def managed_rules(shared) when is_map(shared) do
    with {:ok, permissions} <- own_permissions(shared),
         lists = Map.new(~w(allow deny ask), &{&1, Map.get(permissions, &1, [])}),
         true <-
           Enum.all?(lists, fn {_, l} -> rules?(l) end) or
             {:refused, {:bad, {:permissions, permissions}}} do
      {:ok, Map.update!(lists, "allow", &Enum.uniq(&1 ++ @allowed_tools))}
    end
  end

  defp rules?(list), do: is_list(list) and Enum.all?(list, &is_binary/1)

  defp user_permissions(settings, path) do
    case Map.get(settings, "permissions", %{}) do
      %{} = p ->
        if Enum.all?(~w(allow deny ask), &rules?(Map.get(p, &1, []))),
          do: {:ok, p},
          else: {:refused, {:not_settings, path}}

      _ ->
        {:refused, {:not_settings, path}}
    end
  end

  # F-447: an agent's own file written by an earlier start gets the framework's entries of this
  # build, its other entries kept, so a session that runs on it reads them at its next read.
  # Each is written whole and renamed, so a read sees the old file or the new one. One file that
  # cannot be read or written, such as an ended agent's leftover, never stops a start: it is
  # skipped, and logged.
  defp refresh_overlays(dir) do
    [dir, "framework", "agents", "*.settings.json"]
    |> Path.join()
    |> Path.wildcard()
    |> Enum.each(fn path ->
      with {:ok, text} <- File.read(path) |> or_unknown(path),
           {:ok, %{} = settings} <- JSON.decode(text) |> settings_object(path),
           {:ok, merged} <- own_entries(settings),
           :ok <- if(merged == settings, do: :ok, else: write_all([{path, JSON.encode!(merged)}])) do
        :ok
      else
        failed -> Logger.warning("caf accounts: #{path} skipped: #{inspect(failed)}")
      end
    end)
  end

  defp or_unknown({:error, reason}, path), do: {:unknown, {path, reason}}
  defp or_unknown(ok, _path), do: ok

  defp settings_object({:ok, %{}} = decoded, _path), do: decoded
  defp settings_object(_other, path), do: {:refused, {:not_settings, path}}

  @doc """
  The account, once `prepare/3` wrote its files: what `CodingAgentFramework.ClaudeCLI` launches
  with. An account whose config directory or files are missing is refused with
  `{:not_prepared, name}`, so a launch never falls back to `~/.claude`.
  """
  @spec ready(t, String.t()) :: {:ok, Account.t()} | {:refused, term}
  def ready(%__MODULE__{} = accounts, name) do
    with {:ok, dir} <- config_dir(accounts, name) do
      account = Account.at(name, dir)

      if Enum.all?(Account.files(account), &File.regular?/1),
        do: {:ok, account},
        else: {:refused, {:not_prepared, name}}
    end
  end

  @doc """
  The `skillOverrides` entries every settings file the framework writes carries, over any the
  caller gives for the same skill: the offer to set up auto mode is off (F-285).

      iex> CodingAgentFramework.Accounts.skill_overrides()
      %{"auto-mode-setup" => "off"}
  """
  @spec skill_overrides() :: %{String.t() => String.t()}
  def skill_overrides, do: @skill_overrides

  @doc """
  The `permissions.allow` rules every settings file the framework writes carries, added to any
  the caller gives: the `Artifact` tool, which publishes a private page (F-298), and the
  framework's `screen` tool, which reads an agent's screen (F-447).

      iex> CodingAgentFramework.Accounts.allowed_tools()
      ["Artifact", "mcp__caf__screen"]
  """
  @spec allowed_tools() :: [String.t()]
  def allowed_tools, do: @allowed_tools

  @typedoc """
  What a launch had of the declared settings (F-895), as the agent's row keeps it: `declared`, the
  keys the declaration gave the file, with their values; `own`, the names alone of those the
  agent's own launch options set, which win; and `form`, since the first form was a plain map
  of the live keys. The framework's own keys and `Declared.config_only/0` are in neither.
  """
  @type launched :: %{String.t() => 2 | map | [String.t()]}

  @doc """
  Writes agent `name`'s own settings file, `<config>/framework/agents/<name>.settings.json`:
  the account's `which` settings file (`:parent`, a main session's, or `:delegate`, every
  delegate's) with `settings` (checked by `ClaudeCLI.Options`) over them. The
  `permissions` rule lists (`allow`, `deny`, `ask`, `additionalDirectories`) add to the
  account's, and so do the `hooks` of each event (the account's first, as `prepare/3` puts
  Intake's after the caller's), so a main session's waiter never drops Intake's hooks;
  `skillOverrides` entries merge one by one, with `skill_overrides/0`'s over them; any other
  key replaces it. `defaults` (a map, none by default) sit under the account's file: a key
  the account's file or `settings` gives wins over it, so a default is only what nobody said
  (a delegate's `includeGitInstructions: false`, F-200). Answers `{:ok, path, record}`,
  `record` what the file holds of the declared settings (`t:launched/0`, F-895),
  `{:refused, {:bad, :name}}`, `{:refused, {:not_prepared, account}}` or
  `{:unknown, {path, reason}}`.
  """
  @spec overlay(Account.t(), :parent | :delegate, String.t(), map, map) ::
          {:ok, String.t(), launched} | {:refused, term} | {:unknown, term}
  def overlay(account, which, name, settings, defaults \\ %{})

  def overlay(%Account{} = account, role, name, settings, defaults)
      when role in [:parent, :delegate] and is_map(settings) and is_map(defaults) do
    dir = Path.join([account.config_dir, "framework", "agents"])

    with true <- (is_binary(name) and name =~ @agent) or {:refused, {:bad, :name}},
         path = Path.join(dir, name <> ".settings.json"),
         {:ok, base} <- account_file(account, role),
         {:ok, merged} <- build(base, settings, defaults),
         :ok <- mkdir(dir),
         :ok <- write_all([{path, JSON.encode!(merged)}]) do
      {:ok, path, record(base, settings)}
    end
  end

  def overlay(_account, _role, _name, _settings, _defaults), do: {:refused, {:bad, :overlay}}

  @doc """
  Rebuilds agent `name`'s own settings file, written by an earlier start, as `overlay/5` would
  build it now from the same arguments, and keeps what only the old file has (F-447). A key
  the new build gives replaces the old one, and `hooks` is the new build's alone, since an old
  hook names an old port, secret or path, and so is a live key (`LiveKeys.keys/0`), which may have
  moved to the account's `settings.json`; the `permissions` rule lists keep the old file's
  entries after the new ones, and `skillOverrides` keep the old file's other entries. The file is written
  whole to a temporary name and renamed, and only when it changes. Answers `{:ok, path}`,
  `{:ok, :absent}` when the agent has no file (nothing is written), or `overlay/5`'s
  refusals, and `{:refused, {:not_settings, path}}` for a file that is not a JSON object.

      Accounts.refresh_overlay(account, :parent, "app-main", %{}, %{})
      #=> {:ok, "/srv/caf/accounts/work/claude/framework/agents/app-main.settings.json"}
  """
  @spec refresh_overlay(Account.t(), :parent | :delegate, String.t(), map, map) ::
          {:ok, String.t() | :absent} | {:refused, term} | {:unknown, term}
  def refresh_overlay(%Account{} = account, role, name, settings, defaults)
      when role in [:parent, :delegate] and is_map(settings) and is_map(defaults) do
    with true <- (is_binary(name) and name =~ @agent) or {:refused, {:bad, :name}},
         path = Path.join([account.config_dir, "framework", "agents", name <> ".settings.json"]),
         {:ok, old} <- read_overlay(path),
         {:ok, base} <- account_file(account, role),
         {:ok, fresh} <- build(base, settings, defaults) do
      # The hooks are the launch's own, whole: an old hook names an old port, secret or path. A
      # live key only the old file has would win over `settings.json` for ever (F-895).
      dropped = ["hooks" | LiveKeys.keys()]
      kept = if old, do: old |> Map.drop(dropped) |> Map.merge(fresh, &keep/3), else: nil

      cond do
        old == nil -> {:ok, :absent}
        kept == old -> {:ok, path}
        true -> with :ok <- write_all([{path, JSON.encode!(kept)}]), do: {:ok, path}
      end
    end
  end

  def refresh_overlay(_account, _role, _name, _settings, _defaults),
    do: {:refused, {:bad, :overlay}}

  @doc """
  Removes agents' own settings files (F-895): in the folder `overlay/5` writes to, of each
  account, every one for which `gone?` answers true. `gone?` takes the account's name and the
  agent's. A left file still carries the hooks of its last start, with the intake's secret of
  that time. Only a regular file with an agent's name goes: never a link, and nothing else in
  the folder. A file that cannot be removed is logged by its path and the reason, and the
  others go on. Answers the paths removed.

      Accounts.remove_overlays(accounts, fn "work", agent -> agent == "app-old" end)
      #=> ["/srv/caf/accounts/work/claude/framework/agents/app-old.settings.json"]
  """
  @spec remove_overlays(t, (String.t(), String.t() -> boolean)) :: [String.t()]
  def remove_overlays(%__MODULE__{} = accounts, gone?) when is_function(gone?, 2) do
    for account <- accounts.names,
        {:ok, config} = config_dir(accounts, account),
        dir = Path.join([config, "framework", "agents"]),
        file <- own_files(dir),
        name = String.replace_suffix(file, ".settings.json", ""),
        name != file and name =~ @agent,
        path = Path.join(dir, file),
        match?({:ok, %{type: :regular}}, File.lstat(path)),
        gone?.(account, name),
        removed?(path),
        do: path
  end

  # A folder that is itself a link is another's, so its files are left too.
  defp own_files(dir) do
    with {:ok, %{type: :directory}} <- File.lstat(dir),
         {:ok, files} <- File.ls(dir) do
      Enum.sort(files)
    else
      {:error, :enoent} ->
        []

      other ->
        Logger.warning("caf accounts: #{dir} left as it is: #{unread(other)}")
        []
    end
  end

  defp unread({:ok, %{type: type}}), do: "a #{type}, not a directory"
  defp unread({:error, reason}), do: inspect(reason)

  defp removed?(path) do
    case File.rm(path) do
      :ok ->
        true

      {:error, reason} ->
        Logger.warning("caf accounts: #{path} not removed: #{inspect(reason)}")
        false
    end
  end

  # The account's `role` file with the defaults under it and `settings` over it, then the
  # framework's entries: what a launch writes as the agent's own file.
  defp build(base, settings, defaults),
    do: own_entries(defaults |> Map.merge(base) |> Map.merge(settings, &merge/3))

  defp account_file(account, role) do
    with {:ok, text} <- File.read(account.settings[role]),
         {:ok, %{} = base} <- JSON.decode(text) do
      {:ok, base}
    else
      {:error, :enoent} -> {:refused, {:not_prepared, account.name}}
      other -> {:unknown, {account.settings[role], other}}
    end
  end

  # Not from the declaration: the framework's own keys, and those only the config declares.
  @unrecorded ~w(autoContinueAtUsageLimit disableAllHooks remoteControlAtStartup statusLine) ++
                Declared.config_only()

  # The agent's own value of a key may be private, so only its name is kept. Its skill
  # overrides add to the account's, so they are not a key of its own.
  defp record(base, settings) do
    own = Map.keys(settings) -- ["skillOverrides" | @unrecorded]
    skills = Map.drop(base["skillOverrides"] || %{}, Map.keys(@skill_overrides))
    base = Map.drop(base, ["skillOverrides" | own ++ @unrecorded])
    declared = if skills == %{}, do: base, else: Map.put(base, "skillOverrides", skills)
    %{"form" => 2, "declared" => declared, "own" => Enum.sort(own)}
  end

  defp read_overlay(path) do
    case File.read(path) do
      {:ok, text} -> text |> JSON.decode() |> settings_object(path)
      {:error, :enoent} -> {:ok, nil}
      {:error, reason} -> {:unknown, {path, reason}}
    end
  end

  # An old file's entries the new build lacks stay, after the new build's own.
  defp keep("permissions", %{} = old, %{} = fresh) do
    Map.merge(old, fresh, fn
      key, a, b when key in @rules and is_list(a) and is_list(b) -> Enum.uniq(b ++ a)
      _key, _a, b -> b
    end)
  end

  defp keep("skillOverrides", %{} = old, %{} = fresh), do: Map.merge(old, fresh)
  defp keep(_key, _old, fresh), do: fresh

  defp merge("permissions", %{} = account, %{} = own) do
    Map.merge(account, own, fn
      key, a, b when key in @rules and is_list(a) and is_list(b) -> Enum.uniq(a ++ b)
      _key, _a, b -> b
    end)
  end

  # F-123's new-2: an overlay's hooks add to the account's, per event.
  defp merge("hooks", %{} = account, %{} = own),
    do: Map.merge(account, own, fn _event, a, b -> List.wrap(a) ++ List.wrap(b) end)

  # F-285: an agent's skill overrides add to the account's one by one.
  defp merge("skillOverrides", %{} = account, %{} = own), do: Map.merge(account, own)

  defp merge(_key, _account, own), do: own

  @doc """
  Whether the account looks logged in, read from which files exist. No file is opened.

  - `{:ok, :logged_out}`: Claude Code never ran there, since it writes `.claude.json` at its
    first start;
  - `{:ok, :looks_logged_in}`: `.credentials.json` exists (Claude Code's file store of a login,
    where no keychain is used);
  - `{:unknown, :login_not_readable}`: Claude Code ran there, but its login is in the system
    keychain or nowhere, and telling which means reading a credential;
  - `{:refused, …}` for an unknown account or no config directory.
  """
  @spec login(t, String.t()) ::
          {:ok, :logged_out | :looks_logged_in} | {:refused, term} | {:unknown, term}
  def login(%__MODULE__{} = accounts, name) do
    with {:ok, dir} <- config_dir(accounts, name) do
      cond do
        not File.dir?(dir) -> {:refused, {:no_config_dir, name}}
        File.exists?(Path.join(dir, ".credentials.json")) -> {:ok, :looks_logged_in}
        not File.exists?(Path.join(dir, ".claude.json")) -> {:ok, :logged_out}
        true -> {:unknown, :login_not_readable}
      end
    end
  end

  @doc """
  Marks `path`, a directory the framework made under `root`, as trusted in the account's
  `.claude.json`, so Claude Code shows no dialog about it when a session starts (`docs/design.md`,
  "Startup dialogs"; `model/tla/Trust.tla`). `Sessions` marks two kinds: a worktree it made
  under its worktrees' root, so no trust dialog is drawn, and a session's due directory under
  `<home>/due`, which it adds with `--add-dir`, so 2.1.354 draws no "Adding a new directory:"
  dialog for it.

  Claude Code 2.1.322 and 2.1.354 read `projects[<path>].hasTrustDialogAccepted: true`, for a
  cwd and, on 2.1.354, for an added directory too. `<path>` is the worktree's real path (git
  prints it so, and `root` is physical); for an added directory 2.1.354 takes the path as given
  or its real path, measured (F-749). A session on the account
  may be writing the same file. Each of its writes replaces the whole file from a read made just
  before it, under the lock `<file>.lock`, a directory made by mkdir. So this write takes that
  lock too: mkdir, read, write whole to a temporary name and rename, rmdir. It never waits on the
  lock, and holds it for one read and one write, far less than the time the program waits
  before it writes without it.

  Answers:

  - `{:ok, :trusted}`, the mark written; `{:ok, :already}`, the mark there, nothing written;
  - `{:refused, {:outside, path}}` for a path not inside `root`: never a project's own
    checkout or a path outside the home;
  - `{:refused, :locked}` while another writer holds the lock;
  - `{:refused, {:no_state, file}}` when Claude Code never ran on the account: the file it
    makes at its first start is not made here, since `login/2` reads its absence;
  - `{:refused, {:not_json, file}}` for a file that is not a JSON object;
  - `{:unknown, {file, reason}}` when a read or write fails, and `{:unknown, {:lock_left,
    reason}}` when the mark was written but the lock could not be removed (the program breaks
    it as stale).

  Nothing is written in any refusal.

      iex> account = CodingAgentFramework.Accounts.Account.at("work", "/srv/caf/accounts/work/claude")
      iex> CodingAgentFramework.Accounts.trust(account, "/srv/caf/worktrees", "/srv/app")
      {:refused, {:outside, "/srv/app"}}
  """
  @spec trust(Account.t(), String.t(), String.t()) ::
          {:ok, :trusted | :already} | {:refused, term} | {:unknown, term}
  def trust(%Account{} = account, root, path) when is_binary(root) and is_binary(path) do
    file = Path.join(account.config_dir, ".claude.json")

    with :ok <- inside(root, path),
         :ok <- take_lock(account, file <> ".lock") do
      file |> mark(path) |> unlock(file, :trusted)
    end
  end

  @doc """
  Whether the account's `.claude.json` marks `path` trusted: the mark `trust/3` writes, or a
  person's answer to the trust dialog on that account (F-831). The `Mover` reads it before a
  move or a switch to another account stops the old process: a session started in a folder its
  account has not trusted draws the trust dialog and waits on it.

  It only reads: no lock, no write. It reads only the exact key `path`. Claude Code may also take
  a folder as trusted when a parent folder is, or under another spelling of the path (a
  symlink, a worktree's main repository); that is not checked, so such a folder answers
  `:not_trusted`, a refusal that touches nothing.

  Answers `{:ok, :trusted}`; `{:refused, {:not_trusted, path}}`; `{:refused, {:no_state,
  file}}` when Claude Code never ran on the account; `{:refused, {:not_json, file}}`; and
  `{:unknown, {file, reason}}` when the read fails.

      iex> dir = CodingAgentFramework.TestHost.test_dir()
      iex> account = CodingAgentFramework.Accounts.Account.at("work", dir)
      iex> File.write!(Path.join(dir, ".claude.json"), ~s({"projects":{"/srv/a":{"hasTrustDialogAccepted":true}}}))
      iex> CodingAgentFramework.Accounts.trusted(account, "/srv/a")
      {:ok, :trusted}
      iex> CodingAgentFramework.Accounts.trusted(account, "/srv/b")
      {:refused, {:not_trusted, "/srv/b"}}
  """
  @spec trusted(Account.t(), String.t()) :: {:ok, :trusted} | {:refused, term} | {:unknown, term}
  def trusted(%Account{} = account, path) when is_binary(path) do
    file = Path.join(account.config_dir, ".claude.json")

    with {:ok, text} <- read_state(file),
         {:ok, state} <- decode_state(text, file),
         {:ok, projects} <- projects(state, file) do
      case projects[path] do
        %{"hasTrustDialogAccepted" => true} -> {:ok, :trusted}
        _ -> {:refused, {:not_trusted, path}}
      end
    end
  end

  @doc """
  Sets `diffSidebarOpen` to false in the account's `.claude.json`, so a session started or
  resumed there opens with Claude Code 2.1.322's diff side panel closed (F-682). The panel
  narrows the main column and changes the screen's shape; a session reopens it as the file
  says. `Sessions` calls this before each interactive start and resume on the account. A
  session may write the key back while it runs; the next start sets it again.

  It is written as `trust/3` writes its mark, under Claude Code's lock: mkdir the lock, read,
  write the whole file to a temporary name in the same directory and rename it, rmdir. Only
  that key changes. The file goes through a JSON decode and encode, so its whitespace and the
  order of its keys are not kept, and a key written twice keeps only one value.

  Answers:

  - `{:ok, :closed}`, the key written; `{:ok, :already}`, the key false already, nothing written;
  - `{:refused, :locked}` while another writer holds the lock;
  - `{:refused, {:not_prepared, account}}` when the account's config directory is missing;
  - `{:refused, {:no_state, file}}` when the file is missing (Claude Code never ran there);
  - `{:refused, {:not_json, file}}` for a file that is not a JSON object;
  - `{:unknown, {file, reason}}` when a read or write fails, and `{:unknown, {:lock_left,
    reason}}` when the key was written but the lock could not be removed.

  Nothing is written in any refusal.

      iex> account = CodingAgentFramework.Accounts.Account.at("work", "/srv/caf/nowhere/claude")
      iex> CodingAgentFramework.Accounts.side_panel_off(account)
      {:refused, {:not_prepared, "work"}}
  """
  @spec side_panel_off(Account.t()) ::
          {:ok, :closed | :already} | {:refused, term} | {:unknown, term}
  def side_panel_off(%Account{} = account) do
    file = Path.join(account.config_dir, ".claude.json")

    with :ok <- take_lock(account, file <> ".lock") do
      file |> panel_off() |> unlock(file, :closed)
    end
  end

  # The lock removed after the write under it; a written file with the lock left is unknown.
  defp unlock(written, file, done) do
    case {File.rmdir(file <> ".lock"), written} do
      {:ok, _} -> written
      {{:error, reason}, {:ok, ^done}} -> {:unknown, {:lock_left, reason}}
      {{:error, _}, other} -> other
    end
  end

  defp panel_off(file) do
    with {:ok, text} <- read_state(file),
         {:ok, %{} = state} <- decode_state(text, file) do
      if Map.get(state, "diffSidebarOpen") == false do
        {:ok, :already}
      else
        file |> write_state(Map.put(state, "diffSidebarOpen", false)) |> done(:closed)
      end
    end
  end

  defp done(:ok, outcome), do: {:ok, outcome}
  defp done(other, _outcome), do: other

  defp inside(root, path) do
    if Path.type(root) == :absolute and Path.expand(path) == path and
         String.starts_with?(path, String.trim_trailing(root, "/") <> "/"),
       do: :ok,
       else: {:refused, {:outside, path}}
  end

  defp take_lock(account, lock) do
    case File.mkdir(lock) do
      :ok -> :ok
      {:error, :eexist} -> {:refused, :locked}
      {:error, :enoent} -> {:refused, {:not_prepared, account.name}}
      {:error, reason} -> {:unknown, {lock, reason}}
    end
  end

  # Under the lock: the file read, the mark put over the path's own entry, the whole file
  # written back with its mode.
  defp mark(file, path) do
    with {:ok, text} <- read_state(file),
         {:ok, %{} = state} <- decode_state(text, file),
         {:ok, projects} <- projects(state, file) do
      entry = Map.get(projects, path, %{})

      if entry["hasTrustDialogAccepted"] == true do
        {:ok, :already}
      else
        projects = Map.put(projects, path, Map.put(entry, "hasTrustDialogAccepted", true))
        file |> write_state(Map.put(state, "projects", projects)) |> done(:trusted)
      end
    end
  end

  defp read_state(file) do
    case File.read(file) do
      {:ok, text} -> {:ok, text}
      {:error, :enoent} -> {:refused, {:no_state, file}}
      {:error, reason} -> {:unknown, {file, reason}}
    end
  end

  defp decode_state(text, file) do
    case JSON.decode(text) do
      {:ok, %{} = state} -> {:ok, state}
      _ -> {:refused, {:not_json, file}}
    end
  end

  defp projects(state, file) do
    case Map.get(state, "projects", %{}) do
      %{} = projects -> {:ok, projects}
      _ -> {:refused, {:not_json, file}}
    end
  end

  # Claude Code writes the file with mode 0600; the copy keeps the file's own.
  defp write_state(file, state) do
    tmp = file <> ".framework.tmp"

    with {:ok, %{mode: mode}} <- File.stat(file),
         :ok <- File.write(tmp, JSON.encode!(state)),
         :ok <- File.chmod(tmp, Bitwise.band(mode, 0o7777)),
         :ok <- File.rename(tmp, file) do
      :ok
    else
      {:error, reason} ->
        _ = File.rm(tmp)
        {:unknown, {file, reason}}
    end
  end

  # F-446: each file is the shared settings, its kind's over them (rule lists added), then the
  # framework's own keys over both. A key the kind sets to nil is dropped from that file alone,
  # so a shared setting can be turned off for one kind.
  defp encode(account, shared, kinds, own, mcp_servers) do
    file = fn kind ->
      dropped = for {key, nil} <- kinds[kind], do: key

      shared
      |> Map.merge(kinds[kind], &merge/3)
      |> Map.drop(dropped)
      |> Map.merge(own)
      |> own_entries()
    end

    with {:ok, parent} <- file.(:main),
         {:ok, delegate} <- file.(:delegate) do
      encode_files(parent, delegate, account, mcp_servers)
    end
  end

  defp by_kind(%{} = kinds) do
    if Enum.all?(kinds, fn {kind, settings} -> kind in [:main, :delegate] and is_map(settings) end),
       do: {:ok, Map.merge(%{main: %{}, delegate: %{}}, kinds)},
       else: {:refused, {:bad, :by_kind}}
  end

  defp by_kind(_kinds), do: {:refused, {:bad, :by_kind}}

  # The framework's entries go over the merged file's, so an account file written before F-285
  # or F-298, or a caller that skips `Options`, still has them.
  defp own_entries(settings) do
    with {:ok, overrides} <- own_overrides(settings),
         {:ok, permissions} <- own_permissions(settings) do
      allow = Enum.uniq(Map.get(permissions, "allow", []) ++ @allowed_tools)

      {:ok,
       settings
       |> Map.put("skillOverrides", Map.merge(overrides, @skill_overrides))
       |> Map.put("permissions", Map.put(permissions, "allow", allow))}
    end
  end

  defp own_permissions(settings) do
    case Map.get(settings, "permissions", %{}) do
      %{"allow" => allow} = permissions when is_list(allow) -> {:ok, permissions}
      %{} = permissions when not is_map_key(permissions, "allow") -> {:ok, permissions}
      other -> {:refused, {:bad, {:permissions, other}}}
    end
  end

  defp own_overrides(settings) do
    case Map.get(settings, "skillOverrides", %{}) do
      %{} = overrides -> {:ok, overrides}
      other -> {:refused, {:bad, {:skillOverrides, other}}}
    end
  end

  defp encode_files(parent, delegate, account, mcp_servers) do
    framework = %{"autoContinueAtUsageLimit" => true}

    files = [
      {account.settings.parent,
       Map.merge(parent, Map.put(framework, "remoteControlAtStartup", true))},
      {account.settings.delegate,
       Map.merge(delegate, Map.put(framework, "remoteControlAtStartup", false))},
      {account.mcp_config, %{"mcpServers" => mcp_servers}}
    ]

    try do
      {:ok, Enum.map(files, fn {path, value} -> {path, JSON.encode!(value)} end)}
    rescue
      e -> {:refused, {:not_json, Exception.message(e)}}
    end
  end

  # Intake's hooks go after any the caller gives for the same event.
  defp intake_hooks(data, name) do
    hooks = Map.get(data, :hooks)

    case Map.get(data, :intake) do
      nil ->
        {:ok, hooks}

      %{port: port, secret: secret} = intake ->
        tools = Map.get(intake, :tools, [])

        file = Map.get(intake, :secret_file)

        programs = Map.get(data, :programs)
        closed = Map.get(intake, :closed, false)

        with {:ok, start} <- start_hook(port, name, file, tools, programs),
             {:ok, tool} <- closed_hook(port, name, file, closed, programs) do
          # A node's closed hook is the only one that asks about a tool call.
          http =
            Intake.hooks(
              port,
              name,
              secret,
              if(closed, do: tools -- [:pre_tool_use], else: tools)
            )

          ours = http |> Map.merge(start) |> Map.merge(tool)
          {:ok, Map.merge(hooks || %{}, ours, fn _, own, ours -> own ++ ours end)}
        end
    end
  end

  # Only an app that takes a session's start has the start's command hook (F-236). Its command
  # names the secret's file, not the secret, since a transcript keeps it (F-863).
  defp start_hook(port, name, secret_file, tools, programs) do
    cond do
      :session_start not in tools ->
        {:ok, %{}}

      programs == nil ->
        {:refused, {:no_program, [:sh, :curl]}}

      true ->
        with {:ok, paths} <- Programs.take(programs, [:sh, :curl]),
             do: Intake.start_hook(port, name, secret_file, paths)
    end
  end

  # Written on a node for every app, one without `:pre_tool_use` too: the node denies a session
  # that has no agent's row (F-891).
  defp closed_hook(_port, _name, _file, false, _programs), do: {:ok, %{}}

  defp closed_hook(_port, _name, _file, true, nil),
    do: {:refused, {:no_program, [:sh, :curl, :cat, :ps, :sleep]}}

  defp closed_hook(port, name, secret_file, true, programs) do
    with {:ok, paths} <- Programs.take(programs, [:sh, :curl, :cat, :ps, :sleep]),
         do: Intake.closed_hook(port, name, secret_file, paths)
  end

  defp status_line(_accounts, _name, _dir, nil), do: {:ok, %{settings: %{}, dirs: [], files: []}}

  defp status_line(accounts, name, dir, programs) do
    with {:ok, %{sh: sh, cat: cat}} <- Programs.take(programs, [:sh, :cat]),
         {:ok, file} <- usage_file(accounts, name) do
      script = Path.join([dir, "framework", "statusline.sh"])
      status = status_dir(dir)

      # Kept for Usage only when it has the weekly window: a session's text before its first
      # answer from the API has none, and must not replace a reading. `"seven_day"` with its
      # closing quote matches no longer key. Every text is also kept per session (F-347), under
      # its `session_id`, the input's first key (2.1.322), cut out by sh alone; an id of
      # anything but letters, digits and dashes names no file.
      text = """
      #!#{sh}
      # Written by coding_agent_framework for Usage and Sessions; see CodingAgentFramework.Accounts.
      t=$(#{sh_word(cat)}) || exit 0
      case "$t" in *'"seven_day"'*) printf '%s' "$t" > #{sh_word(file)} ;; esac
      case "$t" in *'"session_id"'*) ;; *) exit 0 ;; esac
      i=${t#*'"session_id"'}; i=${i#*'"'}; i=${i%%'"'*}
      case "$i" in ''|*[!A-Za-z0-9-]*) exit 0 ;; esac
      printf '%s' "$t" > #{sh_word(status)}/"$i".json
      exit 0
      """

      command = %{"type" => "command", "command" => "#{sh_word(sh)} #{sh_word(script)}"}
      command = Map.put(command, "refreshInterval", @refresh)

      {:ok,
       %{
         settings: %{"statusLine" => command},
         dirs: [Path.dirname(file), status],
         files: [{script, text}]
       }}
    end
  end

  # One sh word: single quotes, with each quote inside closed, escaped and opened again.
  defp sh_word(text), do: "'" <> String.replace(text, "'", ~S('\'')) <> "'"

  defp halt_unless_ok(:ok, :ok), do: {:cont, :ok}
  defp halt_unless_ok(other, :ok), do: {:halt, other}

  defp mkdir(dir) do
    case File.mkdir_p(dir) do
      :ok -> :ok
      {:error, reason} -> {:unknown, {dir, reason}}
    end
  end

  defp write_all(files) do
    Enum.reduce_while(files, :ok, fn {path, text}, :ok ->
      tmp = path <> ".tmp"

      # A compare in a running tree comes with each turn's end, and mostly finds nothing new.
      with false <- File.read(path) == {:ok, text},
           :ok <- File.write(tmp, text),
           :ok <- File.rename(tmp, path) do
        {:cont, :ok}
      else
        true -> {:cont, :ok}
        {:error, reason} -> {:halt, {:unknown, {path, reason}}}
      end
    end)
  end
end
