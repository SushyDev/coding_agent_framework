defmodule CodingAgentFramework.ClaudeCLI do
  @moduledoc """
  The command line and environment of one Claude Code session, per role and account. Pure: it
  starts nothing. Its output goes to `CodingAgentFramework.Holder.hold/4`, whose `env -i` keeps
  only the variables listed here.

  The flags are those of Claude Code 2.1.322 (`claude --help`), the version devenv pins:

  - `--model <model>` and `--name <title>`, the main session's `:title` or else the agent's
    `:name`, and `--effort <level>` after them when the launch
    names an `:effort` (`efforts/0`, the levels `claude --help` lists), then
    `--permission-mode <mode>` when it names a `:permission_mode` (`permission_modes/0`, F-227);
  - `--settings <file>` (the kind's settings file: a main session's turns Remote Control on,
    a delegate's turns it off) and `--mcp-config <file>` with
    `--strict-mcp-config`, the files `CodingAgentFramework.Accounts.prepare/3` wrote, and
    after the account's file the agent's own (`mcp:`, from `CodingAgentFramework.MCP.issue/2`),
    which carries who the agent is;
  - the agent's own `:options` (`CodingAgentFramework.ClaudeCLI.Options.argv/1`), and its own
    `:settings` file in the account's place when it has a settings overlay;
  - `--remote-control <title>` for a main session (kind `:main`) only, never a delegate, even
    one that runs Claude Code's terminal interface (role `:parent`): a person looks at a
    delegate through the app's panel, not in their Remote Control list. A delegate's settings
    file sets `remoteControlAtStartup` to false, since no flag turns Remote Control off;
  - `--resume <id>` when given;
  - `--` and the first prompt last, so a prompt that starts with `-` is not read as a flag and
    no flag that takes an optional or repeated value (`--remote-control`, `--mcp-config`)
    swallows it.

  No `--bg`: a background session dies with its daemon and forks on resume.

  The environment is exactly:

  - `CLAUDE_CONFIG_DIR`: the account's own directory, so nothing comes from `~/.claude`;
  - `HOME`: the person's home, where macOS's `security` finds the Keychain; gh, git and ssh
    keep their state in the framework home instead (`:tools` below);
  - `PATH`: how its Bash tool finds the programs a session runs, and on macOS how Claude Code
    finds `security`, which reads its login from the Keychain (in 2.1.322), so the launch's
    `PATH` must hold `/usr/bin`;
  - `TERM`: the terminal type its screen is drawn for, which dtach does not set;
  - `LANG`: a UTF-8 locale, so text past ASCII is read and drawn as it is;
  - `USER`, the launch env's `:user` (the OS user's name, which the app gives), when given: on
    macOS the Keychain item holding the login has the OS user as its account, and Claude Code
    2.1.322 finds it by `USER` with no fallback (`LOGNAME` or the OS user name does not do), so
    without it `claude auth status` answers `loggedIn: false`. A non-empty name with no control
    character, else `{:bad, :user}`. The app requires it on macOS;
  - the CA bundle the embedding app gives as the launch env's `:ca` (a map of variable name to
    an absolute path, such as `NODE_EXTRA_CA_CERTS`), sorted by name: Claude Code runs on Node,
    which reads its own bundle, and a machine whose certificates come from devenv or Nix has them
    in none of the places Node looks, so without it no session reaches the API
    (`UNABLE_TO_GET_ISSUER_CERT_LOCALLY`, F-151). The library never reads its own environment;
  - where the tools a session runs keep their state, the launch env's `:tools`, as the app gives
    them (`{name, value}` pairs in order, from `CodingAgentFramework.ToolHome.env/2`):
    `GH_CONFIG_DIR`, `GIT_CONFIG_GLOBAL`, the `XDG_*_HOME` directories and `GIT_SSH_COMMAND`, all
    under the framework home, so gh, git and ssh write nothing in the person's own folders
    (F-155). None may be a name the launch sets itself;
  - `MCP_TOOL_TIMEOUT` and `CLAUDE_CODE_MCP_TOOL_IDLE_TIMEOUT`, both the launch's
    `:tool_timeout` (ms): how long Claude Code waits on one MCP tool call before it gives up,
    in all and with no byte or progress from the server. Claude Code 2.1.322 reads both from
    its environment as integers; without them it gives an `http` server's call 5 minutes of
    silence and its HTTP request 60 seconds. `CodingAgentFramework.MCP` keeps a
    `run_delegate`'s wait under the same value, less a margin, so the client never gives up
    first;
  - the `env` of the agent's own options, sorted by name;
  - `DISABLE_AUTOUPDATER=1`, last and for every role: devenv pins Claude Code, and a session
    that updates itself runs a version the lock does not name.

  Everything else, such as an inherited `CLAUDECODE`, `CLAUDE_CODE_*` or `TMUX`, stays out.
  `headless/2` has the same environment, and `Holder.hold/4` applies it on a remote host as on
  this one.

      iex> account = CodingAgentFramework.Accounts.Account.at("work", "/caf/accounts/work/claude")
      iex> env = %{home: "/h", path: "/bin", term: "xterm-256color", lang: "C.UTF-8"}
      iex> {:ok, %{argv: argv, env: vars}} = CodingAgentFramework.ClaudeCLI.session(:parent, account,
      ...>   claude: "/run/bin/claude", model: "opus", name: "main", env: env,
      ...>   tool_timeout: 3_600_000)
      iex> argv
      ["/run/bin/claude", "--model", "opus", "--name", "main",
       "--settings", "/caf/accounts/work/claude/framework/parent.settings.json",
       "--mcp-config", "/caf/accounts/work/claude/framework/mcp.json", "--strict-mcp-config",
       "--remote-control", "main"]
      iex> hd(vars)
      {"CLAUDE_CONFIG_DIR", "/caf/accounts/work/claude"}
      iex> List.last(vars)
      {"DISABLE_AUTOUPDATER", "1"}
  """

  alias CodingAgentFramework.Accounts.Account
  alias CodingAgentFramework.ClaudeCLI.Options

  @type role :: :parent | :delegate
  @type launch :: %{argv: [String.t()], env: [{String.t(), String.t()}]}

  @env [home: "HOME", path: "PATH", term: "TERM", lang: "LANG"]

  # What `claude --help` lists for `--effort` in 2.1.322; one list, so a start's refusal and the
  # launch check the same levels.
  @efforts ~w(low medium high xhigh max)

  # What `claude --help` lists for `--permission-mode` in 2.1.322 (F-227). `manual` is the mode
  # whose init reads `"default"`: Claude Code asks before a tool runs.
  @permission_modes ~w(acceptEdits auto bypassPermissions manual dontAsk plan)

  # A title's bound, in characters, as Claude Code caps a session's name (F-427b).
  @title_max 200
  # And a byte cap, so a few characters of many combining marks stay a short argv word.
  @title_bytes 800

  # Set by the framework, not given by the caller, so no launch can leave it out.
  @fixed [{"DISABLE_AUTOUPDATER", "1"}]

  @doc """
  The levels `--effort` takes, as `claude --help` lists them on the pinned release.

      iex> CodingAgentFramework.ClaudeCLI.efforts()
      ["low", "medium", "high", "xhigh", "max"]
  """
  @spec efforts() :: [String.t()]
  def efforts, do: @efforts

  @doc """
  Whether `model` may be passed as a model's name: what a start's `model:` check takes (not
  empty, no leading dash, no control character) and no space, since `/model <m>` typed into a
  session would split it (F-356). No list of models is checked: Claude Code decides.

      iex> CodingAgentFramework.ClaudeCLI.model?("opus")
      true
      iex> CodingAgentFramework.ClaudeCLI.model?("--help")
      false
      iex> CodingAgentFramework.ClaudeCLI.model?("opus now")
      false
  """
  @spec model?(term) :: boolean
  def model?(model) when is_binary(model), do: word?(model) and not (model =~ ~r/\s/u)
  def model?(_model), do: false

  @doc """
  Whether an instance may give `model` to Claude Code (F-915): `refused` is its `refused_models`, a
  list of words. A model is refused when one of the parts of its name is one of them, upper and
  lower case alike. A part ends at each character that is no letter and no digit, so a variant such
  as `[1m]` hides nothing. No model (nil) is not refused: its caller names none.

  `replaced` is its `replaced_models` (F-1054), the old ids to the ones to use. It is read first: a
  model it has is refused with the id to use, `newest/2`'s. A stored name is not refused for it: its
  caller judges what `newest/2` answers.

      iex> alias CodingAgentFramework.ClaudeCLI
      iex> for m <- ["fable", "claude-fable-5-2", "Fable[1m]"],
      ...>   do: ClaudeCLI.allowed(m, ["fable"], %{})
      [refused: {:model_refused, "fable"}, refused: {:model_refused, "claude-fable-5-2"},
       refused: {:model_refused, "Fable[1m]"}]
      iex> for m <- ["claude-opus-5-6", "fables", nil], do: ClaudeCLI.allowed(m, ["fable"], %{})
      [:ok, :ok, :ok]
      iex> ClaudeCLI.allowed("claude-opus-5-5", [], %{"claude-opus-5-5" => "claude-opus-5-6"})
      {:refused, {:model_replaced, "claude-opus-5-5", "claude-opus-5-6"}}
  """
  @spec allowed(String.t() | nil, [String.t()], %{String.t() => String.t()}) ::
          :ok
          | {:refused, {:model_refused, String.t()} | {:model_replaced, String.t(), String.t()}}
  def allowed(model, refused, replaced) do
    case newest(model, replaced) do
      ^model -> unrefused(model, refused)
      new -> {:refused, {:model_replaced, model, new}}
    end
  end

  defp unrefused(model, refused) when is_binary(model) and refused != [] do
    parts = model |> String.downcase() |> String.split(~r/[^\p{L}\p{N}]+/u)

    if Enum.any?(refused, &(String.downcase(&1) in parts)),
      do: {:refused, {:model_refused, model}},
      else: :ok
  end

  defp unrefused(_model, _refused), do: :ok

  @doc """
  The model a stored name launches on (F-1054): the id `replaced` has for it, else the name itself.

  Whole ids are compared, upper and lower case alike, without what may follow an id: a release date
  (`-` or `@` and eight digits), then a variant in brackets. The variant is kept on the new id, the
  date is not, since it is the old model's.

      iex> alias CodingAgentFramework.ClaudeCLI
      iex> map = %{"claude-opus-5-5" => "claude-opus-5-6"}
      iex> for m <- ["Claude-Opus-5-5", "claude-opus-5-5-20261101", "claude-opus-5-5[1m]"],
      ...>   do: ClaudeCLI.newest(m, map)
      ["claude-opus-5-6", "claude-opus-5-6", "claude-opus-5-6[1m]"]
      iex> for m <- ["claude-opus-5-50", "claude-opus-5", "opus", nil], do: ClaudeCLI.newest(m, map)
      ["claude-opus-5-50", "claude-opus-5", "opus", nil]
  """
  @spec newest(String.t() | nil, %{String.t() => String.t()}) :: String.t() | nil
  def newest(model, replaced) when is_binary(model) and replaced != %{} do
    {id, variant} = id(model)

    case Enum.find(replaced, fn {old, _new} -> elem(id(old), 0) == id end) do
      {_old, new} -> new <> variant
      nil -> model
    end
  end

  def newest(model, _replaced), do: model

  # A model's id to compare, without its release date, and its variant as written. No `u`: a name
  # given may be no UTF-8.
  defp id(model) do
    case Regex.run(~r/\A(.+?)(?:[-@]\d{8})?(\[[^\[\]]*\])?\z/s, model) do
      [_, id, variant] -> {String.downcase(id), variant}
      [_, id] -> {String.downcase(id), ""}
      nil -> {model, ""}
    end
  end

  @doc """
  Why `replaced` is no map `newest/2` can use with the words `refused`, or nil. Each entry is two
  names of models with no variant. No two entries name one old model. The new model is another one
  than the old, is not replaced itself (a chain or a cycle), and is not refused.

      iex> alias CodingAgentFramework.ClaudeCLI
      iex> bad = &ClaudeCLI.bad_replaced_models(&1, ["fable"])
      iex> for m <- [%{}, %{"m-1" => "m-2"}, ["m-1"], %{"m-1" => nil}, %{"m-1[1m]" => "m-2"}],
      ...>   do: bad.(m)
      [nil, nil, :not_a_map, {:not_two_ids, "m-1", nil}, {:not_two_ids, "m-1[1m]", "m-2"}]
      iex> for m <- [%{"m-1" => "M-1"}, %{"M-1" => "m-2", "m-1" => "m-3"},
      ...>           %{"m-1" => "m-2", "m-2" => "m-3"}, %{"m-1" => "fable-2"}], do: bad.(m)
      [{:same, "m-1"}, {:twice, "M-1"}, {:chain, "m-1", "m-2"}, {:model_refused, "fable-2"}]
  """
  @spec bad_replaced_models(term, [String.t()]) :: nil | :not_a_map | tuple
  def bad_replaced_models(replaced, refused) when is_map(replaced) and not is_struct(replaced) do
    olds = for {old, _new} <- replaced, is_binary(old), do: elem(id(old), 0)

    Enum.find_value(Enum.sort(replaced), fn {old, new} ->
      if bare_id?(old) and bare_id?(new),
        do: bad_replacement({old, elem(id(old), 0)}, {new, elem(id(new), 0)}, olds, refused),
        else: {:not_two_ids, old, new}
    end)
  end

  def bad_replaced_models(_replaced, _refused), do: :not_a_map

  defp bare_id?(name), do: model?(name) and elem(id(name), 1) == ""

  defp bad_replacement({old, id}, {_new, id}, _olds, _refused), do: {:same, old}

  defp bad_replacement({old, id}, {new, new_id}, olds, refused) do
    cond do
      Enum.count(olds, &(&1 == id)) > 1 -> {:twice, old}
      new_id in olds -> {:chain, old, new}
      true -> with {:refused, why} <- unrefused(new, refused), do: why, else: (_ -> nil)
    end
  end

  @doc """
  Why `words` is no list `allowed/3` can use, or nil. A part of a model's name holds only letters
  and digits, so a word with any other character, such as `opus-5`, would never refuse a model,
  and its app would believe that it does.

      iex> alias CodingAgentFramework.ClaudeCLI
      iex> for w <- [[], ["fable"], ["fable", "opus-5"], "fable"], do: ClaudeCLI.bad_model_words(w)
      [nil, nil, {:not_letters_and_digits, "opus-5"}, :not_a_list]
  """
  @spec bad_model_words(term) :: nil | :not_a_list | {:not_letters_and_digits, term}
  def bad_model_words(words) when is_list(words) do
    Enum.find_value(words, fn word ->
      if not (is_binary(word) and word =~ ~r/\A[\p{L}\p{N}]+\z/u),
        do: {:not_letters_and_digits, word}
    end)
  end

  def bad_model_words(_words), do: :not_a_list

  @doc """
  The modes `--permission-mode` takes, as `claude --help` lists them on the pinned release
  (F-227). `manual` asks before a tool runs (its init reads `"default"`); `auto` lets Claude
  Code's classifier decide.

      iex> "manual" in CodingAgentFramework.ClaudeCLI.permission_modes()
      true
  """
  @spec permission_modes() :: [String.t()]
  def permission_modes, do: @permission_modes

  @doc """
  The argv and environment of a session of `role` on `account` (from
  `CodingAgentFramework.Accounts.ready/2`).

  Options: `:claude` (its absolute path, from `Programs`), `:model`, `:name`, `:kind` (`:main`
  or `:delegate`, the agent's place in the tree, which decides Remote Control; by default
  `:main` for role `:parent` and `:delegate` for role `:delegate`, which only a delegate
  takes), `:env` (a map of
  `:home`, `:path`, `:term`, `:lang` and optionally `:user`), `:tool_timeout` (ms, 1 000 to 2 147 483 647: the MCP
  tool timeout), and optionally `:resume` (a session id), `:prompt` (the first prompt),
  `:effort` (one of `efforts/0`; nil is none), `:options`, `:settings` and a main session's
  `:title` (`title/1`; nil is none), which goes to `--name` and `--remote-control` in the
  name's place. A delegate needs its brief as `:prompt` unless it resumes.

  Returns `{:ok, %{argv: argv, env: env}}` or `{:refused, reason}`: `:no_account_dir` when
  `account` is not an account with a config directory, `{:missing, option}`, `{:bad, option}`,
  `{:bad_role, role}`, `:delegate_without_brief` or `{:bad_option, option, why}`. A title on a
  delegate is `{:bad, :title}`.
  """
  @spec session(role, Account.t() | term, keyword) :: {:ok, launch} | {:refused, term}
  def session(role, account, opts)

  def session(role, _account, _opts) when role not in [:parent, :delegate],
    do: {:refused, {:bad_role, role}}

  def session(role, %Account{config_dir: "/" <> _} = account, opts) do
    with {:ok, claude} <- path(opts, :claude),
         {:ok, model} <- word(opts, :model),
         {:ok, name} <- word(opts, :name),
         {:ok, kind} <- kind(role, opts),
         {:ok, title} <- launch_title(kind, opts),
         {:ok, effort} <- effort(opts),
         {:ok, mode} <- permission_mode(opts),
         {:ok, resume} <- optional_word(opts, :resume),
         {:ok, mcp} <- mcp_configs(account, opts),
         {:ok, prompt} <- prompt(role, opts, resume),
         {:ok, own} <- own(account.settings[settings_of(kind)], opts),
         {:ok, env} <- env(account, opts, own.options) do
      shown = title || name

      argv =
        [claude, "--model", model, "--name", shown] ++
          effort ++
          mode ++
          own.argv ++
          ["--mcp-config" | mcp] ++
          ["--strict-mcp-config"] ++
          if(kind == :main, do: ["--remote-control", shown], else: []) ++
          if(resume, do: ["--resume", resume], else: []) ++
          if(prompt, do: ["--", prompt], else: [])

      {:ok, %{argv: argv, env: env}}
    end
  end

  def session(_role, _account, _opts), do: {:refused, :no_account_dir}

  @doc """
  Checks a main session's display title, which it launches with in `--name` and
  `--remote-control` (Remote Control's list and the screen show it). The agent name stays the
  address other agents message. A title is a word as the other launch words are, so spaces and
  a hyphen inside it are fine, but not a leading hyphen, a control character such as a newline,
  or more than #{@title_max} characters, Claude Code's own bound for a name (F-427b), or
  #{@title_bytes} bytes. It goes
  into the argv as one element, so no shell splits it; over ssh `Shell` quotes it in single
  quotes as it quotes every word.

      iex> CodingAgentFramework.ClaudeCLI.title("Acme - shop")
      {:ok, "Acme - shop"}
      iex> CodingAgentFramework.ClaudeCLI.title("two\\nlines")
      {:refused, {:bad, :title}}
  """
  @spec title(term) :: {:ok, String.t()} | {:refused, {:bad, :title}}
  def title(title) do
    if is_binary(title) and String.valid?(title) and String.length(title) <= @title_max and
         byte_size(title) <= @title_bytes and word?(title),
       do: {:ok, title},
       else: {:refused, {:bad, :title}}
  end

  # Remote Control follows the kind, not the role: an interactive delegate (role `:parent`) is
  # still a delegate. Only a delegate runs headless.
  defp kind(role, opts) do
    case {role, Keyword.get(opts, :kind, if(role == :parent, do: :main, else: :delegate))} do
      {:parent, kind} when kind in [:main, :delegate] -> {:ok, kind}
      {:delegate, :delegate} -> {:ok, :delegate}
      _ -> {:refused, {:bad, :kind}}
    end
  end

  # The account's file whose `remoteControlAtStartup` the kind takes: true only for a main.
  defp settings_of(:main), do: :parent
  defp settings_of(:delegate), do: :delegate

  defp launch_title(kind, opts) do
    case Keyword.get(opts, :title) do
      nil -> {:ok, nil}
      _ when kind == :delegate -> {:refused, {:bad, :title}}
      title -> title(title)
    end
  end

  @doc """
  The argv and environment of `claude auth status --json` on `account`: the same environment a
  session's launch has (options `:claude`, `:env` and `:tool_timeout`, as `session/3`'s), so it
  reads the very login the launch would (`CodingAgentFramework.Logins`). Pure.

      iex> account = CodingAgentFramework.Accounts.Account.at("work", "/caf/accounts/work/claude")
      iex> env = %{home: "/h", path: "/bin", term: "xterm-256color", lang: "C.UTF-8"}
      iex> {:ok, %{argv: argv, env: [first | _]}} = CodingAgentFramework.ClaudeCLI.auth_status(account,
      ...>   claude: "/run/bin/claude", env: env, tool_timeout: 3_600_000)
      iex> {argv, first}
      {["/run/bin/claude", "auth", "status", "--json"], {"CLAUDE_CONFIG_DIR", "/caf/accounts/work/claude"}}
  """
  @spec auth_status(Account.t(), keyword) :: {:ok, launch} | {:refused, term}
  def auth_status(%Account{config_dir: "/" <> _} = account, opts) do
    with {:ok, claude} <- path(opts, :claude),
         {:ok, env} <- env(account, opts, %{}),
         do: {:ok, %{argv: [claude, "auth", "status", "--json"], env: env}}
  end

  def auth_status(_account, _opts), do: {:refused, :no_account_dir}

  @doc """
  The argv and environment of the run that renews `account`'s login when its token nears its end
  and no session asks for one (F-891): `claude plugin list`, which asks the service for the token
  and the profile alone, and the model nothing (`cli_renew_login_test.exs`). `claude auth status`
  leaves such a login as it is. Options as `auth_status/2`'s. Pure.

      iex> account = CodingAgentFramework.Accounts.Account.at("work", "/caf/accounts/work/claude")
      iex> env = %{home: "/h", path: "/bin", term: "xterm-256color", lang: "C.UTF-8"}
      iex> {:ok, %{argv: argv}} = CodingAgentFramework.ClaudeCLI.renew(account,
      ...>   claude: "/run/bin/claude", env: env, tool_timeout: 3_600_000)
      iex> argv
      ["/run/bin/claude", "plugin", "list"]
  """
  @spec renew(Account.t(), keyword) :: {:ok, launch} | {:refused, term}
  def renew(%Account{} = account, opts) do
    with {:ok, %{argv: [claude | _]} = launch} <- auth_status(account, opts),
         do: {:ok, %{launch | argv: [claude, "plugin", "list"]}}
  end

  @doc """
  The argv and environment of `claude auth login` on `account`, with the environment
  `auth_status/2` gives, so the login is written where every launch reads it (F-482). Pure.

      iex> account = CodingAgentFramework.Accounts.Account.at("work", "/caf/accounts/work/claude")
      iex> env = %{home: "/h", path: "/bin", term: "xterm-256color", lang: "C.UTF-8"}
      iex> {:ok, %{argv: argv}} = CodingAgentFramework.ClaudeCLI.auth_login(account,
      ...>   claude: "/run/bin/claude", env: env, tool_timeout: 3_600_000)
      iex> argv
      ["/run/bin/claude", "auth", "login"]
  """
  @spec auth_login(Account.t(), keyword) :: {:ok, launch} | {:refused, term}
  def auth_login(%Account{config_dir: "/" <> _} = account, opts) do
    with {:ok, claude} <- path(opts, :claude),
         {:ok, env} <- env(account, opts, %{}),
         do: {:ok, %{argv: [claude, "auth", "login"], env: env}}
  end

  def auth_login(_account, _opts), do: {:refused, :no_account_dir}

  # The wrapper of "Headless delegates": stdin is the FIFO opened read-write, so the delegate
  # holds a writer itself and never reads end of file; `exec` makes claude the held process.
  # The pid is `Holder.Process`'s record, with its start time, written by the hold around this
  # (F-118's new-4). Each process reads its own FIFO, so a line left waiting for an earlier one
  # never reaches it. The mark `<fifo>.open` says that the FIFO is open, so that a line written now
  # has a reader: a claim waits for it (`Stream.tla`, PipeOpens). With no mark no line would ever go
  # in, so a mark that can't be made ends the wrapper.
  #
  # Each start writes its line in `stderr.log`, so what an earlier process of the session said
  # there is not read as this one's (F-1066).
  #
  # The keeper (F-363): once no process holds the pty, dtach's master reads EIO and waits in
  # wait() for the program, and accepts no connection until it exits, so after 128 checks
  # (`Holder.state`, its socket's queue) every check waits out its shell. The program's own
  # streams leave the pty, so a background shell keeps it, with stdin from /dev/null and the
  # FIFO closed. It ends once the record's pid ($$, which `exec` gives the program) is gone or
  # a zombie, whose state holds a `Z` on Linux's `ps` and on macOS's (no other state letter of
  # either is a `Z`): not by `kill -0`, which is true of a zombie, and the master reaps the
  # program only after its read fails, which this shell's exit makes. Most often it does not
  # poll to its end: the program leads the pty's session, so its exit hangs the pty up and the
  # keeper, in its foreground group, ends at once by SIGHUP. Its `sleep 1` is a poll on the
  # host, not a wait of the framework's: nothing waits on it, and it ends with the program. The
  # socket goes within one poll of the program's end.
  @wrapper ~S"""
  d=$1 f=$2 p=$3 s=$4; shift 4
  exec 3<>"$f" && : > "$f.open" || exit
  printf -- '-- start %s\n' "$$" >> "$d/stderr.log"
  ( while t=$("$p" -o stat= -p $$); do case $t in *Z*) exit;; esac; "$s" 1; done ) </dev/null 3<&- &
  exec "$@" <&3 3<&- >>"$d/events.jsonl" 2>>"$d/stderr.log"
  """

  @doc """
  The argv and environment of a headless delegate on `account`: `-p` with stream-json in and
  out, `--verbose` (without it `-p` with stream-json output exits at once),
  `--replay-user-messages`, `--permission-prompts host` and `--permission-prompt-tool stdio`
  (without it the pinned Claude Code denies what would prompt, `permission_denied`, and sends
  no `can_use_tool`, F-221), then `--session-id <id>` for a start
  or `--resume <id>` in its place. No prompt: the first message is a line on stdin.

  Options: `:claude`, `:model`, `:env`, `:tool_timeout`, `:mcp` and `:effort` as for `session/3`,
  and exactly one of `:session_id` and `:resume`; `:options` and `:settings` as well.

      iex> account = CodingAgentFramework.Accounts.Account.at("work", "/caf/accounts/work/claude")
      iex> env = %{home: "/h", path: "/bin", term: "dumb", lang: "C.UTF-8"}
      iex> {:ok, %{argv: argv}} = CodingAgentFramework.ClaudeCLI.headless(account,
      ...>   claude: "/run/bin/claude", model: "opus", resume: "s1", env: env,
      ...>   tool_timeout: 3_600_000)
      iex> Enum.take(argv, -11)
      ["--input-format", "stream-json", "--output-format", "stream-json",
       "--replay-user-messages", "--permission-prompts", "host",
       "--permission-prompt-tool", "stdio", "--resume", "s1"]
  """
  @spec headless(Account.t() | term, keyword) :: {:ok, launch} | {:refused, term}
  def headless(%Account{config_dir: "/" <> _} = account, opts) do
    with {:ok, claude} <- path(opts, :claude),
         {:ok, model} <- word(opts, :model),
         {:ok, effort} <- effort(opts),
         {:ok, mode} <- permission_mode(opts),
         {:ok, id} <- start_or_resume(opts),
         {:ok, mcp} <- mcp_configs(account, opts),
         {:ok, own} <- own(account.settings.delegate, opts),
         {:ok, env} <- env(account, opts, own.options) do
      argv =
        [claude, "-p", "--verbose", "--model", model] ++
          effort ++
          mode ++
          own.argv ++
          ["--mcp-config" | mcp] ++
          [
            "--strict-mcp-config",
            "--input-format",
            "stream-json",
            "--output-format",
            "stream-json"
          ] ++
          ["--replay-user-messages", "--permission-prompts", "host"] ++
          ["--permission-prompt-tool", "stdio" | id]

      {:ok, %{argv: argv, env: env}}
    end
  end

  def headless(_account, _opts), do: {:refused, :no_account_dir}

  @doc """
  `argv` run by the wrapper that holds a headless delegate's log in `dir`
  (`<home>/streams/<session>/`) and its stdin on `fifo`, this process's own FIFO, which
  `Stream.follow/5` made and answered: the host's `sh` (`programs.sh`) runs it, and dtach holds
  that, under `Holder.Process`'s record; `exec` keeps the pid, so it is the held process's.
  The program's streams leave the pty, so a keeper shell holds the pty until the program has
  ended, polling it each second with the host's `ps` and `sleep` (`programs.ps`,
  `programs.sleep`): without it dtach would stop taking connections to the socket (F-363).
  Pure.

      iex> programs = %{sh: "/run/bin/sh", ps: "/run/bin/ps", sleep: "/run/bin/sleep"}
      iex> [sh, "-c", _script, "caf-stream", "/h/streams/s1", "/h/streams/s1/in.0", "/run/bin/ps",
      ...>  "/run/bin/sleep", "/run/bin/claude"] =
      ...>   CodingAgentFramework.ClaudeCLI.wrapper(programs, "/h/streams/s1",
      ...>     "/h/streams/s1/in.0", ["/run/bin/claude"])
      iex> sh
      "/run/bin/sh"
  """
  @spec wrapper(map, String.t(), String.t(), [String.t()]) :: [String.t()]
  def wrapper(%{sh: sh, ps: ps, sleep: sleep}, dir, fifo, argv),
    do: [sh, "-c", @wrapper, "caf-stream", dir, fifo, ps, sleep | argv]

  # The launch's prompt from a file (F-137): read into the last argument, after `--`, so no
  # shell string ever holds it; the file goes once read, and a read that fails starts nothing.
  @prompted ~S"""
  c=$1 r=$2 f=$3; shift 3
  p=$("$c" -- "$f") || exit 1
  "$r" -f -- "$f"
  exec "$@" -- "$p"
  """

  # The longest prompt a launch carries, in bytes, per operating system. macOS takes about 1 MiB
  # of arguments and environment together (`getconf ARG_MAX` is 1 048 576; one argument of
  # 900 000 bytes passed and one of 1 100 000 did not, measured for F-137), so half of it leaves
  # room for the rest. Linux takes more in all but refuses any one argument over
  # `MAX_ARG_STRLEN`, 131 072 bytes with its closing NUL (32 pages of 4 KiB), with E2BIG; 4 KiB
  # under it leaves a margin.
  @prompt_max %{darwin: 524_288, linux: 126_976}

  @doc """
  The longest prompt, in bytes, a launch carries as its argument (`prompted/5`) on a host of
  operating system `os` (`CodingAgentFramework.Programs.os/1`): `{:ok, bytes}`, or
  `{:refused, {:os, os}}` for one whose limit was never measured. A longer first row goes as a
  pointer to its file (`CodingAgentFramework.Mailbox.launch/4`).

      iex> CodingAgentFramework.ClaudeCLI.prompt_max(:linux)
      {:ok, 126_976}
      iex> CodingAgentFramework.ClaudeCLI.prompt_max(:unknown)
      {:refused, {:os, :unknown}}
  """
  @spec prompt_max(atom) :: {:ok, pos_integer} | {:refused, {:os, atom}}
  def prompt_max(os) do
    case Map.fetch(@prompt_max, os) do
      {:ok, max} -> {:ok, max}
      :error -> {:refused, {:os, os}}
    end
  end

  @doc """
  `argv` (a session's, with no prompt) run by a wrapper that reads its first prompt from
  `file`, with the host's `cat`, removes the file, and execs `argv` with `--` and the prompt as
  its last argument. The launch's prompt (Delivery's `launch` transport) goes this way, so a
  long or multi-line text is never part of a shell string. Pure.

      iex> [sh, "-c", _script, "caf-prompt", "/bin/cat", "/bin/rm", "/d/p", "/run/bin/claude"] =
      ...>   CodingAgentFramework.ClaudeCLI.prompted("/bin/sh", "/bin/cat", "/bin/rm", "/d/p",
      ...>     ["/run/bin/claude"])
      iex> sh
      "/bin/sh"
  """
  @spec prompted(String.t(), String.t(), String.t(), String.t(), [String.t()]) :: [String.t()]
  def prompted(sh, cat, rm, file, argv),
    do: [sh, "-c", @prompted, "caf-prompt", cat, rm, file | argv]

  @doc """
  The MCP config files a launch with `opts` names, each one value of `--mcp-config` before
  `--strict-mcp-config` ends the list: the account's servers, then the agent's own (`mcp:`, an
  absolute path) when it has one. `Sessions` keeps the list on the agent row (F-781c).

      iex> account = CodingAgentFramework.Accounts.Account.at("work", "/caf/accounts/work/claude")
      iex> CodingAgentFramework.ClaudeCLI.mcp_configs(account, mcp: "/caf/mcp/agents/app.json")
      {:ok, ["/caf/accounts/work/claude/framework/mcp.json", "/caf/mcp/agents/app.json"]}
  """
  @spec mcp_configs(Account.t(), keyword) :: {:ok, [String.t()]} | {:refused, term}
  def mcp_configs(account, opts) do
    case Keyword.get(opts, :mcp) do
      nil ->
        {:ok, [account.mcp_config]}

      "/" <> _ = path ->
        if word?(path), do: {:ok, [account.mcp_config, path]}, else: {:refused, {:bad, :mcp}}

      _ ->
        {:refused, {:bad, :mcp}}
    end
  end

  defp start_or_resume(opts) do
    case {Keyword.has_key?(opts, :session_id), Keyword.has_key?(opts, :resume)} do
      {true, false} -> with {:ok, id} <- word(opts, :session_id), do: {:ok, ["--session-id", id]}
      {false, true} -> with {:ok, id} <- word(opts, :resume), do: {:ok, ["--resume", id]}
      _ -> {:refused, :session_id_or_resume}
    end
  end

  defp path(opts, key) do
    case Keyword.get(opts, key) do
      "/" <> _ = p -> {:ok, p}
      nil -> {:refused, {:missing, key}}
      _ -> {:refused, {:bad, key}}
    end
  end

  # A value that is read as a flag's argument: never empty, never a flag itself, one line.
  defp word(opts, key) do
    case Keyword.get(opts, key) do
      nil -> {:refused, {:missing, key}}
      v when is_binary(v) -> if word?(v), do: {:ok, v}, else: {:refused, {:bad, key}}
      _ -> {:refused, {:bad, key}}
    end
  end

  # `--permission-mode <mode>` when the launch names one (F-227); nil is none, the account's own.
  defp permission_mode(opts) do
    case Keyword.get(opts, :permission_mode) do
      nil -> {:ok, []}
      mode when mode in @permission_modes -> {:ok, ["--permission-mode", mode]}
      _ -> {:refused, {:bad, :permission_mode}}
    end
  end

  # `--effort <level>` when the launch names one; nil is none.
  defp effort(opts) do
    case Keyword.get(opts, :effort) do
      nil -> {:ok, []}
      level when level in @efforts -> {:ok, ["--effort", level]}
      _ -> {:refused, {:bad, :effort}}
    end
  end

  defp optional_word(opts, key),
    do: if(Keyword.has_key?(opts, key), do: word(opts, key), else: {:ok, nil})

  # A line or paragraph separator breaks a line as a newline does; the match needs UTF-8.
  defp word?(v),
    do:
      String.valid?(v) and v != "" and not String.starts_with?(v, "-") and
        not (v =~ ~r/[[:cntrl:]\x{2028}\x{2029}]/u)

  defp prompt(role, opts, resume) do
    case Keyword.get(opts, :prompt) do
      p when is_binary(p) and p != "" -> {:ok, p}
      nil when role == :delegate and resume == nil -> {:refused, :delegate_without_brief}
      nil -> {:ok, nil}
      _ -> {:refused, {:bad, :prompt}}
    end
  end

  # An overlay's file holds the account's settings too: `--settings` takes one (F-110, new-1).
  defp own(account_settings, opts) do
    with {:ok, options} <- Options.check(Keyword.get(opts, :options)),
         file = Keyword.get(opts, :settings, !options[:settings] && account_settings),
         true <- file != false or {:refused, {:missing, :settings}},
         true <- match?("/" <> _, file) or {:refused, {:bad, :settings}},
         do: {:ok, %{options: options, argv: ["--settings", file] ++ Options.argv(options)}}
  end

  defp env(account, opts, options) do
    with {:ok, given} <- given_env(Keyword.get(opts, :env)),
         {:ok, user} <- user(Map.get(given, :user)),
         {:ok, ca} <- ca(Map.get(given, :ca, %{})),
         {:ok, tools} <- tools(Map.get(given, :tools, [])),
         {:ok, ms} <- tool_timeout(Keyword.get(opts, :tool_timeout)) do
      timeouts = [{"MCP_TOOL_TIMEOUT", ms}, {"CLAUDE_CODE_MCP_TOOL_IDLE_TIMEOUT", ms}]

      {:ok,
       [{"CLAUDE_CONFIG_DIR", account.config_dir}] ++
         Enum.map(@env, fn {k, v} -> {v, given[k]} end) ++
         user ++
         ca ++ tools ++ timeouts ++ Enum.sort(Map.get(options, :env, %{})) ++ @fixed}
    end
  end

  # The names the launch sets itself, which the tools' state may not set again.
  @own ~w(CLAUDE_CONFIG_DIR HOME PATH TERM LANG USER MCP_TOOL_TIMEOUT
          CLAUDE_CODE_MCP_TOOL_IDLE_TIMEOUT DISABLE_AUTOUPDATER)

  # Where the tools an agent runs keep their state (F-155), as the app gives it: `{name, value}`
  # pairs, in order, each name of capitals, digits and `_` and none the launch sets itself.
  defp tools(tools) when is_list(tools) do
    if Enum.all?(tools, fn
         {k, v} when is_binary(k) and is_binary(v) ->
           k =~ ~r/\A[A-Z][A-Z0-9_]*\z/ and k not in @own and not (v =~ ~r/[[:cntrl:]]/)

         _ ->
           false
       end),
       do: {:ok, tools},
       else: {:refused, {:bad, :tools}}
  end

  defp tools(_), do: {:refused, {:bad, :tools}}

  # The OS user's name, as the app gives it: optional here (the app requires it on macOS).
  defp user(nil), do: {:ok, []}

  defp user(name) when is_binary(name) do
    if name != "" and not (name =~ ~r/[[:cntrl:]]/),
      do: {:ok, [{"USER", name}]},
      else: {:refused, {:bad, :user}}
  end

  defp user(_), do: {:refused, {:bad, :user}}

  # The CA bundle's variables, as the app gives them: a name of capitals, digits and `_`, and an
  # absolute path with no control character.
  defp ca(ca) when is_map(ca) do
    if Enum.all?(ca, fn {k, v} ->
         is_binary(k) and k =~ ~r/\A[A-Z][A-Z0-9_]*\z/ and is_binary(v) and
           String.starts_with?(v, "/") and not (v =~ ~r/[[:cntrl:]]/)
       end),
       do: {:ok, Enum.sort(ca)},
       else: {:refused, {:bad, :ca}}
  end

  defp ca(_), do: {:refused, {:bad, :ca}}

  defp given_env(given) when is_map(given) do
    case Enum.reject(@env, fn {key, _} -> is_binary(given[key]) and given[key] != "" end) do
      [] -> {:ok, given}
      missing -> {:refused, {:missing, {:env, Keyword.keys(missing)}}}
    end
  end

  defp given_env(_given), do: {:refused, {:missing, :env}}

  # Claude Code holds a tool timeout in `setTimeout`, which takes at most 2^31 - 1 ms, and reads
  # less than a second as no timeout of the launch's own.
  defp tool_timeout(nil), do: {:refused, {:missing, :tool_timeout}}

  defp tool_timeout(ms) when is_integer(ms) and ms >= 1_000 and ms <= 2_147_483_647,
    do: {:ok, Integer.to_string(ms)}

  defp tool_timeout(_), do: {:refused, {:bad, :tool_timeout}}
end
