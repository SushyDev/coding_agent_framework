defmodule CodingAgentFramework.CliCase do
  @moduledoc """
  The case of the CLI tier (`mix test.cli`, tag `:cli`): the example app's tree, as
  `CodingAgentFramework.RealCase` starts it, running the Claude Code `devenv.nix` pins against a
  scripted model (`CodingAgentFramework.ScriptedApi`), never a real model or a real account.

  Each test has a home of its own under the test VM's directory, outside every repository, with
  its own tmux server. Accounts `one` and `two` are throwaway config directories: the onboarding
  marked done, and a credentials file of placeholder tokens with the profile scope, so the CLI
  runs as on a subscription and makes its account calls (`docs/cli-screens.md`, Endpoints).
  `launch.claude` is a script in the home that adds the server's variables and turns telemetry
  and error reports off, then runs the pinned CLI. caf's own launch adds the updater's switch.
  The CLI's `HOME` is a folder in the test's home too (`cli_home/1`), so no path of the host's
  reaches it; its settings are its account's, caf's `--settings` file and the test's checkout.

  The launch script also puts `CodingAgentFramework.KeychainStandIn` first on the CLI's `PATH`,
  so a session that runs `security` by name does not reach macOS's keychain. Every session of the
  tier starts through that script (`start_cli_home!/2`'s `claude`), those a test starts with no
  tree too. On macOS a home is refused before any session starts when its sessions would find
  another `security`, or run a release not known to call it by name
  (`CodingAgentFramework.KeychainStandIn.guard!/3`).

  At its end, each test ends every session in its home, whatever state its tree is in
  (`RealCase.end_run/1`): its held programs, and so their dtach masters, and its tmux server. To
  read a failed test's sessions, run it again with `CAF_KEEP_SESSIONS=1`; it prints where they
  are, and the test VM keeps its directory.

  A test that asserts a reading caf gets wrong today asserts the right one, and is tagged
  `cli: :known_gap` and `known_gap: "<finding>"`, so `mix test.cli` (`--only cli:true`) leaves
  it out and `mix test.cli --include known_gap` runs it.
  """

  use ExUnit.CaseTemplate

  alias CodingAgentFramework.Example.Run
  alias CodingAgentFramework.Sessions.Limit
  alias CodingAgentFramework.{KeychainStandIn, RealCase, ScriptedApi, Screen, TestHost, Usage}

  # The release `devenv.nix` pins, whose screens the scenarios read (F-506; 2.1.358 since F-1061).
  @pinned "2.1.358"

  using do
    quote do
      import CodingAgentFramework.RealCase
      import CodingAgentFramework.CliCase
      @moduletag :cli
      # A limit's own wait runs about 90 s past its reset (F-506); each test bounds its waits.
      @moduletag timeout: 900_000
    end
  end

  @doc """
  Starts the scripted server with `script` and the example app's tree against it, as
  `RealCase.start_tree!/3` does, in a new home. Answers `RealCase`'s context with `api` added.
  Options: `accounts:`, the server's account answers that differ, `compact:`, its steps for the
  compaction requests, `env:`, more variables for the CLI's environment (`API_TIMEOUT_MS`,
  `CLAUDE_CODE_MAX_RETRIES`), and `adjust:`, a function that changes the tree's `Config` before
  it starts.

  With `CAF_CLI_RECORDS` set, the test's records folder (`RealCase.record_screen!/4`) is copied
  there at its end, so its captures outlive the test VM's directory and can become fixtures.
  """
  def start_cli_tree!(name, script, opts \\ []) do
    %{home: home, api: api, claude: claude} = start_cli_home!(script, opts)
    person = cli_home(%{home: home})
    File.mkdir_p!(person)
    launch = %{"user" => TestHost.user(), "claude" => claude, "home" => person}
    adjust = opts[:adjust] || (& &1)
    ctx = RealCase.start_tree!(name, adjust, %{"home" => home, "launch" => launch})

    if keep = System.get_env("CAF_CLI_RECORDS") do
      ExUnit.Callbacks.on_exit(fn -> File.cp_r(RealCase.records_dir(ctx), keep) end)
    end

    Map.put(ctx, :api, api)
  end

  @doc """
  Starts the scripted server with `script` and makes a new home for the pinned CLI, with no
  tree: accounts `one` and `two` seeded, and `bin/claude` the launch script. Answers
  `%{home:, api:, claude:}`, `claude` that script's path. `script` may be a function of the
  home, for a script that names paths in it. Options as `start_cli_tree!/3`'s, `sent: true`,
  which keeps each model request's body in `<home>/sent` (`ScriptedApi`'s `sent:`), and `program:`,
  what the launch script runs instead of the pinned CLI, which is then no Claude Code.
  """
  def start_cli_home!(script, opts \\ []) do
    home = TestHost.test_dir()

    server = [
      dir: Path.join(home, "api"),
      script: if(is_function(script, 1), do: script.(home), else: script),
      compact: opts[:compact] || [],
      sent: if(opts[:sent], do: Path.join(home, "sent")),
      accounts: opts[:accounts] || %{}
    ]

    {:ok, api} = ExUnit.Callbacks.start_supervised({ScriptedApi, server})

    for account <- ~w(one two), do: seed!(Path.join([home, "accounts", account, "claude"]))
    vars = ScriptedApi.env(api) ++ Keyword.get(opts, :env, [])
    KeychainStandIn.write!(home)
    # devenv's pinned CLI, the example config's own default for `launch.claude`.
    program = opts[:program] || System.fetch_env!("CAF_CLAUDE")
    release = if opts[:program], do: :none, else: KeychainStandIn.release(program)
    guard_keychain!(home, vars, release)
    %{home: home, api: api, claude: wrapper!(home, "claude", vars, program)}
  end

  @doc "The CLI's `HOME` in a tree `start_cli_tree!/3` started: a folder in the test's home."
  def cli_home(ctx), do: Path.join(ctx.home, "person")

  @doc "Account `account`'s config directory in the test's home."
  def config_dir(ctx, account), do: Path.join([ctx.home, "accounts", account, "claude"])

  @doc """
  Types `text` into agent `name`'s pane and presses Enter, as a person at the pane does: for a
  command caf has no call for, such as `/compact`.
  """
  def type!(ctx, name, text) do
    tmux = TestHost.program!(:tmux)
    socket = ["-S", Path.join(ctx.home, "tmux.sock"), "send-keys", "-t", "=#{name}:"]
    {_, 0} = System.cmd(tmux, socket ++ ["-l", text])
    {_, 0} = System.cmd(tmux, socket ++ ["Enter"])
    :ok
  end

  @doc """
  What the scripted model was asked, for a recording's end: one line a Messages API request, with
  the scenario it was answered as and its messages after the last answer (`ScriptedApi.requests/1`).
  """
  def asked(ctx) do
    lines =
      for %{asked: asked} = request <- ScriptedApi.requests(ctx.api) do
        shapes = Enum.map_join(asked, " | ", &"#{&1.role} #{&1.size} #{inspect(&1.head)}")
        "#{request.status} #{request.scenario}: #{shapes}"
      end

    Enum.join(["what the model was asked:" | lines], "\n")
  end

  defp seed!(dir) do
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, ".claude.json"), JSON.encode!(%{hasCompletedOnboarding: true}))

    oauth = %{
      accessToken: "sk-ant-oat01-cli-tier-placeholder",
      refreshToken: "sk-ant-ort01-cli-tier-placeholder",
      expiresAt: System.os_time(:millisecond) + 30 * 86_400_000,
      scopes: ~w(user:inference user:profile user:sessions:claude_code),
      subscriptionType: "max"
    }

    File.write!(Path.join(dir, ".credentials.json"), JSON.encode!(%{claudeAiOauth: oauth}))
  end

  # Asks a launch script like the CLI's own what `security` is, which runs none.
  defp guard_keychain!(home, vars, release) do
    ask = Path.join(home, "which-security")
    File.write!(ask, "#!/bin/sh\ncommand -v security || :\n")
    File.chmod!(ask, 0o755)
    {found, 0} = System.cmd(wrapper!(home, "which-security", vars, ask), [])
    KeychainStandIn.guard!(if(found != "", do: String.trim(found)), release)
  end

  defp wrapper!(home, name, vars, program) do
    vars = vars ++ [{"DISABLE_TELEMETRY", "1"}, {"DISABLE_ERROR_REPORTING", "1"}]
    words = Enum.map(vars, fn {k, v} -> "'#{k}=#{v}'" end)
    words = [~s("PATH=#{KeychainStandIn.dir(home)}:$PATH") | words]
    path = Path.join([home, "bin", name])
    File.mkdir_p!(Path.dirname(path))
    env = TestHost.program!(:env)
    File.write!(path, "#!/bin/sh\nexec #{env} #{Enum.join(words, " ")} '#{program}' \"$@\"\n")
    File.chmod!(path, 0o755)
    path
  end

  @doc "The release whose screens the scenarios read: the one `devenv.nix` pins, or a trial's own."
  def release, do: System.get_env("CAF_TRY_RELEASE", @pinned)

  @doc "What caf's `Screen` reads of agent `name`'s pane now."
  def reading(ctx, name), do: Screen.read(RealCase.capture(ctx, name, true), release())

  @doc "Agent `name`'s limit mark, its row's `usage_limit` field (`Sessions.Limit.of/1`)."
  def mark(ctx, name), do: Limit.of(RealCase.row(ctx, name))

  @doc """
  Waits until the healer has read the main's usage limit menu: its mark holds the menu's
  options, "Stop and wait for limit to reset" first. Answers the mark.
  """
  def await_menu_read!(ctx, ms \\ 120_000) do
    await_reading!(
      ctx,
      ctx.main,
      "the healer read the limit menu",
      fn ->
        case mark(ctx, ctx.main) do
          %{"options" => ["Stop and wait for limit to reset" | _]} = read -> {:ok, read}
          other -> {:not_yet, other}
        end
      end,
      ms
    )
  end

  @doc """
  Records the first capture of agent `name`'s pane that shows `text`, as `record_screen!/4`
  does, with caf's reading of it: for a screen that lasts only moments, such as the limit menu
  the healer presses. A capture that shows `instead` without `text` means the screen passed
  unseen, or never came. Answers `{:ok, reading}`, or `{:not_seen, reading}` with the reading
  of that capture. A capture of neither within `ms` fails the test.
  """
  def record_shown(ctx, name, {text, instead}, what, ms) do
    {seen, plain, ansi} =
      RealCase.await!(
        ctx,
        "a capture showing #{inspect(text)} or #{inspect(instead)}",
        fn ->
          # Two captures, one after the other: the record holds both only when both show it.
          ansi = RealCase.capture(ctx, name, true)
          plain = RealCase.capture(ctx, name)

          cond do
            ansi =~ text and plain =~ text -> {:ok, {:ok, plain, ansi}}
            ansi =~ instead and not (ansi =~ text) -> {:ok, {:not_seen, plain, ansi}}
            true -> {:not_yet, nil}
          end
        end,
        ms,
        name
      )

    read = Screen.read(ansi, release())

    if seen == :ok do
      base = Path.join(RealCase.records_dir(ctx), "#{ctx.project}-#{what}")
      File.mkdir_p!(Path.dirname(base))
      File.write!(base <> ".txt", plain)
      File.write!(base <> ".ansi", ansi)
      File.write!(base <> ".meta", "agent: #{name}\n#{inspect(read)}\n")
    end

    {seen, read}
  end

  @doc "Account `account`'s row as `Usage` reads it, or nil."
  def usage(ctx, account) do
    case Usage.readings(Run.parts(ctx.run).usage) do
      {:ok, %{readings: readings}} -> readings[account]
      _ -> nil
    end
  end

  @doc """
  Waits until `check` answers `{:ok, value}`, then answers it. A failure names `what`, the
  agent's screen and caf's three readings of it.
  """
  def await_reading!(ctx, name, what, check, ms) do
    RealCase.await!(ctx, "#{what} (#{readings(ctx, name)})", check, ms, name)
  end

  @doc "caf's readings of agent `name`, in one line: the screen, the mark, the account's row."
  def readings(ctx, name) do
    row = RealCase.row(ctx, name)
    account = row && row.account

    "screen #{inspect(reading(ctx, name), limit: 8)}; mark #{inspect(mark(ctx, name))}; " <>
      "usage of #{account} #{inspect(account && usage(ctx, account))}"
  end
end
