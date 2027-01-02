defmodule CodingAgentFramework.ConfigTest do
  use ExUnit.Case, async: true

  alias CodingAgentFramework.{Config, Host}

  @subject_timeout 10_000
  @subject_wait 30_000
  @subject_timeout_bound 60_000
  @subject_setup_timeout 1_000
  @subject_default_restart_wait 5_000
  @subject_restart_wait 200
  @subject_hold_bound 5_000
  @subject_load_timeout 5_000

  @fields [
    home: "/srv/caf",
    instance: "a",
    programs: %{},
    accounts: [],
    ports: %{intake: 1, mcp: 2},
    claude: "/bin/claude",
    env: %{home: "/srv/caf", path: "/bin", term: "dumb", lang: "C.UTF-8"}
  ]

  # F-173
  test "the user is passed on in the launch env, and on macOS it is required" do
    assert {:ok, %Config{user: "me", env: %{user: "me"}}} = Config.new([user: "me"] ++ @fields)

    for bad <- ["", "a\nb", :me],
        do: assert(Config.new([user: bad] ++ @fields) == {:refused, {:bad, :user}})

    case :os.type() do
      {:unix, :darwin} -> assert Config.new(@fields) == {:refused, {:bad, :user}}
      _ -> assert {:ok, %Config{user: nil}} = Config.new(@fields)
    end
  end

  # F-312: a niceness per class and a default, each 0 to 19; 10 when the app names none.
  test "each class's niceness is 0 to 19, and a class left out takes the default" do
    fields = [user: "me"] ++ @fields
    assert {:ok, c} = Config.new(fields)
    assert Config.nices(c) == %{default: 10, main: 10, landing: 10, delegate: 10, heavy: 10}

    assert {:ok, c} = Config.new([nice: %{default: 0, heavy: 19}] ++ fields)
    assert {Config.nice(c, :heavy), Config.nice(c, :delegate), Config.nice(c, nil)} == {19, 0, 0}

    for bad <- [%{default: 20}, %{heavy: -1}, %{web: 5}, %{main: 1.5}, 10],
        do: assert(Config.new([nice: bad] ++ fields) == {:refused, {:bad, :nice}})
  end

  # F-1004: a weight for a run that holds a lease; none when the app names none.
  test "a weight is a heavy or a landing's run's, needs busctl, and a node takes none" do
    fields = [user: "me"] ++ @fields
    assert {:ok, c} = Config.new(fields)
    assert Config.weights(c) == {:ok, %{}}

    for bad <- [
          %{heavy: 100},
          %{heavy: 10_001},
          %{delegate: 200},
          %{landing: 100},
          %{heavy: 1.5},
          200
        ],
        do: assert(Config.new([weight: bad] ++ fields) == {:refused, {:bad, :weight}})

    assert {:ok, c} = Config.new([weight: %{heavy: 200}] ++ fields)
    assert Config.weights(c) == {:unsupported, {:scope, :none}}

    programs = Map.merge(fields[:programs], %{systemd_run: "/r", systemctl: "/c"})

    scoped =
      Keyword.merge(fields,
        scope: :systemd_user,
        programs: programs,
        weight: %{heavy: 200, landing: 300}
      )

    assert Config.new(scoped) == {:refused, {:bad, :weight, {:no_program, :busctl}}}
    scoped = Keyword.put(scoped, :programs, Map.put(programs, :busctl, "/b"))
    assert {:ok, c} = Config.new(scoped)
    assert Config.weights(c) == {:ok, %{heavy: 200, landing: 300}}
  end

  # F-552: the lease class `builder` is `delegate`, with no alias. Each option keyed by class,
  # and a heavy entry's class, refuses the old name and names the new one.
  test "the old class builder is refused by the option that names it" do
    fields = [user: "me"] ++ @fields
    renamed = {:renamed, :builder, :delegate}
    all = %{main: 1, landing: 1, heavy: 1}

    for {opt, at} <- [
          {[nice: %{builder: 5}], :nice},
          {[job_lease: %{builder: %{"slot" => 1}}], :job_lease},
          {[heavy: [%{match: "^x", class: :builder}]], :heavy},
          {[parts: %{scheduler: %{max_wait: Map.put(all, :builder, 1)}}],
           {:parts, :scheduler, :max_wait}},
          {[parts: %{scheduler: %{queue_bound: Map.put(all, :builder, 1)}}],
           {:parts, :scheduler, :queue_bound}}
        ],
        do: assert(Config.new(opt ++ fields) == {:refused, {:bad, at, renamed}})

    assert {:ok, c} =
             Config.new(
               [nice: %{delegate: 5}, heavy: [%{match: "^x", class: :delegate}]] ++ fields
             )

    assert Config.nice(c, :delegate) == 5
  end

  # F-156: a checkout's directory is its repository's name, or the project's `dir:`, and two
  # projects never share one.
  test "each project's checkout has a directory of its own" do
    project = %{origin: "git@github.com:me/app_repo.git", trunk: "main"}
    fields = [user: "me"] ++ @fields

    assert {:ok, %Config{projects: %{"app" => %{dir: "app_repo", repo: repo}}}} =
             Config.new([projects: %{"app" => project}] ++ fields)

    assert repo == "/srv/caf/checkouts/app_repo"

    twice = %{"app" => project, "web" => Map.put(project, :dir, "app_repo")}

    assert Config.new([projects: twice] ++ fields) ==
             {:refused, {:bad, :projects, {:same_dir, "app_repo", ["app", "web"]}}}

    apart = %{"app" => project, "web" => Map.put(project, :dir, "web")}

    assert {:ok, %Config{projects: %{"web" => %{dir: "web"}}}} =
             Config.new([projects: apart] ++ fields)
  end

  # F-617: a project's copy setup steps are checked at start, each refusal naming the project.
  test "a project's copy setup is checked, and one out of shape is refused by name" do
    step = %{dir: "e2e", argv: ["/usr/bin/npm", "ci"], key: ["e2e/package-lock.json"]}
    project = %{origin: "git@github.com:me/app_alpha.git", trunk: "main"}
    fields = [user: "me"] ++ @fields
    with_setup = &Config.new([projects: %{"app" => Map.put(project, :copy_setup, &1)}] ++ fields)

    setup = %{timeout: 600_000, own: [step], beside: %{"lib_beta" => [step]}}
    assert {:ok, %Config{projects: %{"app" => %{copy_setup: ^setup}}}} = with_setup.(setup)

    for {bad, why} <- [
          {%{own: [step]}, :shape},
          {%{timeout: 600_000, own: step}, :shape},
          {%{timeout: 600_000, other: []}, :shape},
          {%{timeout: 0, own: [step]}, :timeout},
          {%{timeout: 600_000, beside: %{"app_alpha" => [step]}}, {:tree, "app_alpha"}},
          {%{timeout: 600_000, beside: %{"../x" => [step]}}, {:tree, "../x"}},
          {%{timeout: 600_000, own: [Map.put(step, :env, [])]}, {:step, :own, 0, :shape}},
          {%{timeout: 600_000, own: [step, %{step | dir: "/abs"}]}, {:step, :own, 1, :dir}},
          {%{timeout: 600_000, own: [%{step | argv: ["npm", "ci"]}]}, {:step, :own, 0, :argv}},
          {%{timeout: 600_000, beside: %{"lib_beta" => [%{step | key: []}]}},
           {:step, "lib_beta", 0, :key}},
          {%{timeout: 600_000, own: [%{step | key: ["../package-lock.json"]}]},
           {:step, :own, 0, :key}}
        ],
        do: assert(with_setup.(bad) == {:refused, {:bad, :copy_setup, {"app", why}}})
  end

  test "what stays in a project's copies is checked, and a bad path is refused by name" do
    project = %{origin: "git@github.com:me/app_alpha.git", trunk: "main"}
    fields = [user: "me"] ++ @fields
    with_keep = &Config.new([projects: %{"app" => Map.put(project, :copy_keep, &1)}] ++ fields)

    keep = %{own: ["_build", ".x/s/hex"], drop: [".x/s"], beside: %{"lib_beta" => ["deps"]}}
    assert {:ok, %Config{projects: %{"app" => %{copy_keep: ^keep}}}} = with_keep.(keep)

    for {bad, why} <- [
          {%{own: "_build"}, :shape},
          {%{own: [1]}, :shape},
          {%{keep: []}, :shape},
          {%{own: ["/abs"]}, {:path, "/abs"}},
          {%{own: ["a/../b"]}, {:path, "a/../b"}},
          {%{own: ["*.o"]}, {:path, "*.o"}},
          {%{own: ["!deps"]}, {:path, "!deps"}},
          {%{own: ["a"], drop: ["a/b/"]}, {:path, "a/b/"}},
          {%{own: ["a/b"], drop: ["a/b"]}, {:own_and_drop, "a/b"}},
          {%{beside: %{"app_alpha" => []}}, {:tree, "app_alpha"}},
          {%{beside: %{"lib_beta" => [".git"]}}, {:path, ".git"}}
        ],
        do: assert(with_keep.(bad) == {:refused, {:bad, :copy_keep, {"app", why}}})
  end

  test "a project's number of copies is one or more, and is refused by name" do
    project = %{origin: "git@github.com:me/app_alpha.git", trunk: "main"}
    fields = [user: "me"] ++ @fields
    with_number = &Config.new([projects: %{"app" => Map.put(project, :copies, &1)}] ++ fields)

    assert {:ok, %Config{projects: %{"app" => %{copies: 3}}}} = with_number.(3)

    for bad <- [0, -1, "3", 1.5],
        do: assert(with_number.(bad) == {:refused, {:bad, :copies, {"app", bad}}})
  end

  # F-188: every setting the tree reads is a key, checked here, each refusal naming it.
  defmodule Board do
    @behaviour CodingAgentFramework.Extension

    @impl true
    def bundle(opts, part) do
      tool = %{
        name: "board_cards",
        description: "The board's cards.",
        schema: %{type: "object"},
        call: fn caller, _args ->
          {:ok, %{caller: caller, board: opts[:board], mcp: part.(:mcp)}}
        end
      }

      %{name: Keyword.get(opts, :name, "board"), tools: [tool]}
    end
  end

  defmodule Raising do
    @behaviour CodingAgentFramework.Extension

    @impl true
    def bundle(_opts, _part), do: raise("no board")
  end

  defp new(more), do: Config.new([user: "me"] ++ @fields ++ more)

  test "dialogs: a kind's label is pressed when the dialog shows it, else a person answers" do
    trust = "Yes, I trust this folder"
    assert {:ok, c} = new(dialogs: %{trust: trust})
    assert Config.dialog(c, :trust, ["No, exit", trust]) == {:answer, trust}
    assert Config.dialog(c, :trust, ["No, exit", "Yes"]) == :ask
    assert Config.dialog(c, :imports, ["Yes", "No"]) == :ask

    assert {:ok, %Config{dialogs: %{}} = c} = new([])
    assert Config.dialog(c, :trust, ["No, exit", trust]) == :ask

    for bad <- [[], %{permission: "Yes"}, %{trust: ""}, %{trust: "a\nb"}, %{trust: :yes}],
        do: assert(new(dialogs: bad) == {:refused, {:bad, :dialogs}})
  end

  # F-478: the app's widget rules, data as `usable` is: a module with both callbacks, and opts.
  defmodule Shows do
    @behaviour CodingAgentFramework.WidgetRules
    def rules(_pair, _context, _opts), do: {:ok, []}
    def version(opts), do: opts[:version]
  end

  # F-492: a records repo's acts are data the tree checks before any part starts.
  test "repo_acts is refused by the repo and the reason out of shape" do
    assert {:ok, %Config{repo_acts: %{}}} = new([])
    act = %{argv: ["bin/kb", "land", {:arg, "files"}], args: %{"files" => {:list, :string}}}

    repo = %{
      path: "/srv/kb",
      remote_branch: "main",
      timeout: @subject_timeout,
      wait: @subject_wait,
      hold: 3_600_000,
      projects: ["app"],
      acts: %{"land" => act}
    }

    assert {:ok, %Config{repo_acts: %{"kb" => ^repo}}} = new(repo_acts: %{"kb" => repo})

    assert new(repo_acts: %{"kb" => %{repo | path: "kb"}}) ==
             {:refused, {:bad, :repo_acts, {"kb", :path}}}

    assert new(repo_acts: %{"kb" => %{repo | acts: %{"land" => %{act | argv: "bin/kb land"}}}}) ==
             {:refused, {:bad, :repo_acts, {"kb", {"land", :argv}}}}
  end

  test "node_build is checked whole by the build's own check, and names a declared project" do
    assert {:ok, %Config{node_build: nil}} = new([])
    times = %{timeout: @subject_timeout_bound, sync: 60_000, lease_wait: @subject_timeout_bound}
    build = Map.merge(times, %{project: "app", command: ["make"], out: "rel", cores: 2})

    app = %{
      origin: "/src/app",
      trunk: "main",
      setup: [],
      setup_timeout: @subject_setup_timeout,
      env: %{}
    }

    assert {:ok, %Config{node_build: ^build}} = new(node_build: build, projects: %{"app" => app})

    assert new(node_build: %{build | out: "/rel"}, projects: %{"app" => app}) ==
             {:refused, {:bad, :node_build, {:bad, :out}}}

    assert new(node_build: build) == {:refused, {:bad, :node_build, {:unknown_project, "app"}}}
  end

  test "handover is checked whole by the queue's own check, and there is none by default" do
    assert {:ok, %Config{handover: nil}} = new([])
    handover = %{release: "2.1.322", agents: %{"app-main" => %{model: "m-1"}}}
    assert {:ok, %Config{handover: ^handover}} = new(handover: handover)

    assert new(handover: %{handover | release: ""}) ==
             {:refused, {:bad, :handover, {:release, ""}}}

    assert new(handover: Map.put(handover, :first, ["x-main"])) ==
             {:refused, {:bad, :handover, {:not_in_agents, :first, "x-main"}}}
  end

  test "widget_rules names a module with the rules' callbacks and data options, or none" do
    assert {:ok, %Config{widget_rules: nil}} = new([])

    assert {:ok, %Config{widget_rules: {Shows, [version: 2]}}} =
             new(widget_rules: {Shows, version: 2})

    rules = fn _pair, _context -> {:ok, []} end

    for bad <- [rules, {Enum, []}, {NoSuchModule, []}, %{}] do
      assert new(widget_rules: bad) == {:refused, {:bad, :widget_rules, {:not_widget_rules, bad}}}
    end

    assert new(widget_rules: {Shows, version: rules}) ==
             {:refused, {:bad, :widget_rules, {:not_data, Shows}}}

    # The version is the module's, so no key names it apart.
    assert new(widget_rules_version: fn -> 1 end) == {:refused, {:bad, :widget_rules_version}}
  end

  # F-227: each role's permission mode, any of the pinned release's; a role left out keeps its
  # default (which `Sessions` holds).
  test "permission_modes names roles and the modes the pinned Claude Code takes" do
    assert {:ok, %Config{permission_modes: %{}}} = new([])

    assert {:ok, %Config{permission_modes: %{headless: "auto"}}} =
             new(permission_modes: %{headless: "auto"})

    for bad <- [[], %{headless: "default"}, %{delegate: "auto"}, %{main: :auto}],
        do: assert(new(permission_modes: bad) == {:refused, {:bad, :permission_modes}})
  end

  # F-1054: `ClaudeCLI`'s doctests have each shape that is refused.
  test "replaced_models are whole ids, and the config's own models are none of the old ones" do
    assert {:ok, %Config{replaced_models: map}} = new([])
    assert map == %{}
    replaced = %{"claude-opus-5-5" => "claude-opus-5-6"}
    assert {:ok, %Config{replaced_models: ^replaced}} = new(replaced_models: replaced)

    for {bad, why} <- [
          {nil, :not_a_map},
          {%{"m-1" => "m-1"}, {:same, "m-1"}},
          {%{"m-1" => "m-2", "m-2" => "m-1"}, {:chain, "m-1", "m-2"}},
          {%{"m-1" => "fable-2"}, {:model_refused, "fable-2"}}
        ],
        do:
          assert(
            new(refused_models: ["fable"], replaced_models: bad) ==
              {:refused, {:bad, :replaced_models, why}}
          )

    {old, new} = {"claude-opus-5-5", "claude-opus-5-6"}

    assert new(replaced_models: replaced, main_model: old) ==
             {:refused, {:bad, :main_model, {:model_replaced, old, new}}}

    handover = %{release: "2.1.322", agents: %{"app-main" => %{model: old}}}

    assert new(replaced_models: replaced, handover: handover) ==
             {:refused, {:bad, :handover, {:model_replaced, old, new}}}
  end

  # F-915: words, none by default; a model the config itself names is judged with them.
  test "refused_models are words, and the config's own models are none of them" do
    assert {:ok, %Config{refused_models: []}} = new([])
    assert {:ok, %Config{refused_models: ["fable"]}} = new(refused_models: ["fable"])

    for bad <- ["fable", nil],
        do: assert(new(refused_models: bad) == {:refused, {:bad, :refused_models, :not_a_list}})

    # A word that could never match a part of a name, so it would refuse nothing.
    for word <- ["opus-5", "fable[1m]", "fable ", "", :fable] do
      assert new(refused_models: ["fable", word]) ==
               {:refused, {:bad, :refused_models, {:not_letters_and_digits, word}}}
    end

    assert new(refused_models: ["fable"], main_model: "Fable") ==
             {:refused, {:bad, :main_model, {:model_refused, "Fable"}}}

    # The default model is one the config names too.
    assert new(refused_models: ["opus"]) ==
             {:refused, {:bad, :main_model, {:model_refused, "opus"}}}

    handover = %{release: "2.1.322", agents: %{"app-main" => %{model: "claude-fable-5-2"}}}

    assert new(refused_models: ["fable"], handover: handover) ==
             {:refused, {:bad, :handover, {:model_refused, "claude-fable-5-2"}}}
  end

  test "secret_file: an absolute path, by default in the home" do
    assert {:ok, %Config{secret_file: "/run/caf/secret"}} = new(secret_file: "/run/caf/secret")
    assert {:ok, %Config{secret_file: "/srv/caf/intake.secret"}} = new([])

    for bad <- ["secret", "", :secret, ~c"/run/caf/secret"],
        do: assert(new(secret_file: bad) == {:refused, {:bad, :secret_file}})
  end

  # F-878: only the path and the end; a secret put in the path's place is refused, never named.
  test "previous_secret: another file and a UTC end, none by default" do
    until = ~U[2027-01-02 00:00:00Z]
    good = %{file: "/run/caf/old", until: until}
    assert {:ok, %Config{previous_secret: nil}} = new([])
    assert {:ok, %Config{previous_secret: ^good}} = new(previous_secret: good)
    # An end that passed is taken: the field is taken out after it.
    assert {:ok, _} = new(previous_secret: %{good | until: ~U[2020-01-01 00:00:00Z]})

    zoned = %{until | time_zone: "Europe/Berlin", zone_abbr: "CET", utc_offset: 3_600}

    for bad <- [
          "/run/caf/old",
          %{file: "/run/caf/old"},
          %{until: until},
          %{good | file: "old"},
          %{good | file: nil},
          %{good | until: ~N[2027-01-02 00:00:00]},
          %{good | until: "2027-01-02T00:00:00Z"},
          %{good | until: zoned},
          Map.put(good, :secret, "s"),
          %{good | file: "/srv/caf/intake.secret"},
          %{good | file: "/srv/caf/../caf/intake.secret"},
          [file: "/run/caf/old", until: until]
        ],
        do: assert(new(previous_secret: bad) == {:refused, {:bad, :previous_secret}})

    assert new(secret_file: "/run/caf/old", previous_secret: good) ==
             {:refused, {:bad, :previous_secret}}

    # A tree that runs no agent serves no hook.
    assert new(agents: false, previous_secret: good) == {:refused, {:bad, :previous_secret}}
  end

  # F-195: the tool hooks as data, a module and its options, as an extension is.
  defmodule Hooks do
    @behaviour CodingAgentFramework.ToolHooks

    @impl true
    def pre_tool_use(_event, opts, part), do: {:deny, "#{opts[:why]} #{inspect(part.(:mcp))}"}

    @impl true
    def stop(_event, _opts, _part), do: :pass
  end

  test "tool_hooks: a module's hooks with plain options; the old functions refused" do
    assert {:ok, %Config{tool_hooks: {Hooks, [why: "no"]}} = c} =
             new(tool_hooks: {Hooks, why: "no"})

    # The settings name the hooks the module has; each gets its options and the lookup.
    assert Config.hooks(c) == [:pre_tool_use, :stop]
    hooks = CodingAgentFramework.ToolHooks.callbacks(c.tool_hooks, fn :mcp -> :live end)
    assert Enum.sort(Map.keys(hooks)) == [:pre_tool_use, :stop]
    assert hooks.pre_tool_use.(%{tool_name: "Read"}) == {:deny, "no :live"}

    assert {:ok, %Config{tool_hooks: nil} = none} = new([])
    assert Config.hooks(none) == []

    old = %{pre_tool_use: fn _ -> :pass end}

    for {bad, why} <- [
          {old, {:not_tool_hooks, old}},
          {{Enum, []}, {:not_tool_hooks, {Enum, []}}},
          {{NoSuchModule, []}, {:not_tool_hooks, {NoSuchModule, []}}},
          {{Hooks, to: self()}, {:not_data, Hooks}},
          # F-201: the config itself, handed as an option, was a raise; it is refused by name.
          {{Hooks, config: c}, {:not_data, Hooks, {:struct, Config}}},
          {{Hooks, [%{at: [MapSet.new([1])]}]}, {:not_data, Hooks, {:struct, MapSet}}},
          {Hooks, {:not_tool_hooks, Hooks}}
        ],
        do: assert(new(tool_hooks: bad) == {:refused, {:bad, :tool_hooks, why}})

    # An extension's options are checked the same way.
    assert new(extensions: [{Board, config: c}]) ==
             {:refused, {:bad, :extensions, {:not_data, Board, {:struct, Config}}}}
  end

  # F-207: which accounts the app lets a start use, as data, a module and its options.
  defmodule Flagged do
    @behaviour CodingAgentFramework.Usable

    @impl true
    def usable?(account, opts, _part),
      do: if(account in opts[:flagged], do: {false, "flagged"}, else: true)
  end

  test "usable: a module's check with plain options; a function and the rest refused" do
    assert {:ok, %Config{usable: {Flagged, [flagged: ["side"]]}}} =
             new(usable: {Flagged, flagged: ["side"]})

    assert {:ok, %Config{usable: nil}} = new([])

    fun = fn account -> account != "side" end

    for {bad, why} <- [
          {fun, {:not_usable, fun}},
          {{fun, []}, {:not_usable, {fun, []}}},
          {{Enum, []}, {:not_usable, {Enum, []}}},
          {{NoSuchModule, []}, {:not_usable, {NoSuchModule, []}}},
          {Flagged, {:not_usable, Flagged}},
          {%{usable?: fun}, {:not_usable, %{usable?: fun}}},
          {{Flagged, flagged: [fun]}, {:not_data, Flagged}},
          {{Flagged, to: self()}, {:not_data, Flagged}},
          {{Flagged, config: elem(new([]), 1)}, {:not_data, Flagged, {:struct, Config}}}
        ],
        do: assert(new(usable: bad) == {:refused, {:bad, :usable, why}})
  end

  defmodule Reviewed do
    @behaviour CodingAgentFramework.Merge

    @impl true
    def merge_check(%{pr: pr}, opts, _part),
      do: if(pr in opts[:approved], do: :ok, else: {:refused, :not_approved})
  end

  defmodule Landing do
    @behaviour CodingAgentFramework.Waits.Kind
    @impl true
    def needs, do: []
    @impl true
    def take(%{"landing" => stack}, _opts), do: {:ok, stack}
    @impl true
    def read(marks, _opts), do: Map.new(marks, fn {stack, _mark} -> {stack, :open} end)
  end

  defmodule BadNeeds do
    def needs, do: ["since", "landing"]
    def take(_on, _opts), do: {:ok, "x"}
    def read(_marks, _opts), do: %{}
  end

  # F-888.
  test "wait_kinds: modules by name with plain options; none by default; the rest refused" do
    kinds = %{"landing" => {Landing, db: "/srv/app.db"}}
    assert {:ok, %Config{wait_kinds: ^kinds}} = new(wait_kinds: kinds)
    assert {:ok, %Config{wait_kinds: none}} = new([])
    assert none == %{}
    fun = fn _ -> :open end

    for {bad, why} <- [
          {%{landing: {Landing, []}}, {:landing, :name}},
          {%{"pid" => {Landing, []}}, {"pid", :taken}},
          {%{"x" => fun}, {"x", {:not_wait_kind, fun}}},
          {%{"x" => {Enum, []}}, {"x", {:not_wait_kind, Enum}}},
          {%{"x" => {Landing, db: fun}}, {"x", {:not_data, Landing}}},
          {Map.put(kinds, "x", {BadNeeds, []}), {"x", {:needs, BadNeeds, ["landing"]}}},
          {[Landing], {:not_wait_kinds, [Landing]}}
        ],
        do: assert(new(wait_kinds: bad) == {:refused, {:bad, :wait_kinds, why}})
  end

  defmodule Suites do
    @behaviour CodingAgentFramework.Backgrounds.Cuts
    @impl true
    def cut(_command, _opts), do: :works
  end

  # F-888.
  test "cuts: a module with plain options; none by default; the rest refused" do
    assert {:ok, %Config{cuts: {Suites, [bin: "suite"]}}} = new(cuts: {Suites, bin: "suite"})
    assert {:ok, %Config{cuts: nil}} = new([])
    fun = fn _ -> :works end

    for {bad, why} <- [
          {fun, {:not_cuts, fun}},
          {{Enum, []}, {:not_cuts, Enum}},
          {{Suites, bin: fun}, {:not_data, Suites}}
        ],
        do: assert(new(cuts: bad) == {:refused, {:bad, :cuts, why}})
  end

  test "merge_check: a module's check with plain options; none by default; the rest refused" do
    assert {:ok, %Config{merge_check: {Reviewed, [approved: [7]]}}} =
             new(merge_check: {Reviewed, approved: [7]})

    assert {:ok, %Config{merge_check: nil}} = new([])
    fun = fn _args -> :ok end

    for {bad, why} <- [
          {fun, {:not_merge_check, fun}},
          {{Enum, []}, {:not_merge_check, {Enum, []}}},
          {{Reviewed, to: self()}, {:not_data, Reviewed}}
        ],
        do: assert(new(merge_check: bad) == {:refused, {:bad, :merge_check, why}})
  end

  defmodule Signed do
    @behaviour CodingAgentFramework.AccountCheck

    @impl true
    def check(%{account: account}, opts, _part),
      do: if(account in opts[:signed], do: :ok, else: {:refused, :unsigned})
  end

  # F-849: the app's account check, as data; none by default; anything else refused.
  test "account_check: a module's check with plain options; none by default; the rest refused" do
    assert {:ok, %Config{account_check: {Signed, [signed: ["work"]]}}} =
             new(account_check: {Signed, signed: ["work"]})

    assert {:ok, %Config{account_check: nil}} = new([])
    fun = fn _request -> :ok end

    for {bad, why} <- [
          {fun, {:not_account_check, fun}},
          {{Enum, []}, {:not_account_check, {Enum, []}}},
          {{Signed, to: self()}, {:not_data, Signed}}
        ],
        do: assert(new(account_check: bad) == {:refused, {:bad, :account_check, why}})
  end

  # F-433: the shared Claude Code settings, the decided defaults with the config's keys over
  # them, and never a key the framework writes.
  test "claude_settings: defaults, a value overridden or dropped, a framework key refused" do
    assert {:ok, %Config{claude_settings: defaults}} = new([])

    assert defaults == %{
             "autoCompactWindow" => 300_000,
             "workflowKeywordTriggerEnabled" => false,
             "feedbackSurveyRate" => 0,
             "awaySummaryEnabled" => false,
             "cleanupPeriodDays" => 3650
           }

    own = %{
      "cleanupPeriodDays" => nil,
      "autoCompactWindow" => 500_000,
      "awaySummaryEnabled" => nil,
      "spinnerTipsEnabled" => false
    }

    assert {:ok, %Config{claude_settings: shared}} = new(claude_settings: own)

    assert shared == %{
             "autoCompactWindow" => 500_000,
             "workflowKeywordTriggerEnabled" => false,
             "feedbackSurveyRate" => 0,
             "spinnerTipsEnabled" => false
           }

    for key <-
          ~w(autoContinueAtUsageLimit hooks statusLine remoteControlAtStartup env) ++
            ~w(disableAllHooks) do
      assert new(claude_settings: %{key => true}) ==
               {:refused, {:bad, :claude_settings, {:reserved, key}}}
    end

    assert new(claude_settings: %{"skillOverrides" => %{"auto-mode-setup" => "on"}}) ==
             {:refused, {:bad, :claude_settings, {:reserved_skill, "auto-mode-setup"}}}

    assert new(claude_settings: %{"permissions" => %{allow: ["Read"]}}) ==
             {:refused, {:bad, :claude_settings, {:bad_key, {"permissions", :allow}}}}

    for bad <- [99_999, "300000", 3.0e5] do
      assert new(claude_settings: %{"autoCompactWindow" => bad}) ==
               {:refused, {:bad, :claude_settings, {:autoCompactWindow, bad}}}
    end

    # F-1053: how long chats are kept, in the config.
    for bad <- [0, -1, "3650", 30.0, false] do
      why = {:cleanupPeriodDays, bad}
      own = %{"cleanupPeriodDays" => bad}
      assert new(claude_settings: own) == {:refused, {:bad, :claude_settings, why}}
      assert Config.shared_settings(own) == {:refused, {:bad, :claude_settings, why}}
    end

    assert {:ok, %{"cleanupPeriodDays" => 3650}} = Config.shared_settings(%{"theme" => "dark"})
    assert {:ok, dropped} = Config.shared_settings(%{"cleanupPeriodDays" => nil})
    refute Map.has_key?(dropped, "cleanupPeriodDays")

    assert new(claude_settings: %{autoCompactWindow: 300_000}) ==
             {:refused, {:bad, :claude_settings, {:bad_key, :autoCompactWindow}}}

    assert new(claude_settings: [{"autoCompactWindow", 300_000}]) ==
             {:refused, {:bad, :claude_settings, :not_a_map}}

    # A tree that runs no agent reads no session's settings.
    agentless = [home: "/srv/caf", instance: "a", programs: %{}, env: %{path: "/bin"}]

    assert Config.new(agentless ++ [agents: false, claude_settings: %{}]) ==
             {:refused, {:bad, :claude_settings}}
  end

  # F-446: settings for one kind of session, checked as the shared ones are, named with the kind.
  test "claude_settings_by_kind: a kind's settings kept, a reserved key or another kind refused" do
    assert {:ok, %Config{claude_settings_by_kind: none}} = new([])
    assert none == %{}

    main = %{"permissions" => %{"allow" => ["mcp__caf__stop"]}}

    assert {:ok, %Config{claude_settings_by_kind: %{main: ^main}}} =
             new(claude_settings_by_kind: %{main: main})

    for kind <- [:main, :delegate],
        key <- ~w(autoContinueAtUsageLimit hooks statusLine remoteControlAtStartup env) do
      assert new(claude_settings_by_kind: %{kind => %{key => true}}) ==
               {:refused, {:bad, :claude_settings_by_kind, {kind, {:reserved, key}}}}
    end

    assert new(
             claude_settings_by_kind: %{
               delegate: %{"skillOverrides" => %{"auto-mode-setup" => "on"}}
             }
           ) ==
             {:refused,
              {:bad, :claude_settings_by_kind, {:delegate, {:reserved_skill, "auto-mode-setup"}}}}

    # A reserved key is refused whatever its value, nil included.
    for kind <- [:main, :delegate] do
      assert new(claude_settings_by_kind: %{kind => %{"hooks" => nil}}) ==
               {:refused, {:bad, :claude_settings_by_kind, {kind, {:reserved, "hooks"}}}}

      # A nil `permissions` would drop every shared deny rule for the kind.
      assert new(claude_settings_by_kind: %{kind => %{"permissions" => nil}}) ==
               {:refused, {:bad, :claude_settings_by_kind, {kind, :nil_permissions}}}

      assert new(claude_settings_by_kind: %{kind => %{"permissions" => %{allow: ["Read"]}}}) ==
               {:refused,
                {:bad, :claude_settings_by_kind, {kind, {:bad_key, {"permissions", :allow}}}}}
    end

    # A nil turns a shared key off for that kind, so it is not checked as a value.
    off = %{delegate: %{"autoCompactWindow" => nil}}
    assert {:ok, %Config{claude_settings_by_kind: ^off}} = new(claude_settings_by_kind: off)

    # F-1055: only the shared settings may say how long chats are kept, any number of days.
    assert {:ok, %Config{claude_settings: %{"cleanupPeriodDays" => 1}}} =
             new(claude_settings: %{"cleanupPeriodDays" => 1})

    for kind <- [:main, :delegate], days <- [1, 9999, 0, nil] do
      assert new(claude_settings_by_kind: %{kind => %{"cleanupPeriodDays" => days}}) ==
               {:refused,
                {:bad, :claude_settings_by_kind, {kind, {:reserved, "cleanupPeriodDays"}}}}
    end

    assert new(claude_settings_by_kind: %{main: %{"autoCompactWindow" => 99_999}}) ==
             {:refused, {:bad, :claude_settings_by_kind, {:main, {:autoCompactWindow, 99_999}}}}

    assert new(claude_settings_by_kind: %{main: %{model: "opus"}}) ==
             {:refused, {:bad, :claude_settings_by_kind, {:main, {:bad_key, :model}}}}

    assert new(claude_settings_by_kind: %{interactive: %{}}) ==
             {:refused, {:bad, :claude_settings_by_kind, {:kind, :interactive}}}

    assert new(claude_settings_by_kind: %{main: []}) ==
             {:refused, {:bad, :claude_settings_by_kind, {:main, :not_a_map}}}

    assert new(claude_settings_by_kind: []) ==
             {:refused, {:bad, :claude_settings_by_kind, :not_a_map}}

    agentless = [home: "/srv/caf", instance: "a", programs: %{}, env: %{path: "/bin"}]

    assert Config.new(agentless ++ [agents: false, claude_settings_by_kind: %{}]) ==
             {:refused, {:bad, :claude_settings_by_kind}}
  end

  # F-207's new-1 of F-205: a home no service can start in is refused here, not at each start.
  test "home: at most 69 bytes for a tree that runs services, 93 for one that does not" do
    home = fn n -> "/" <> String.duplicate("h", n - 1) end
    assert byte_size(home.(69)) == 69

    assert {:ok, %Config{}} = new(home: home.(69))
    assert new(home: home.(70)) == {:refused, {:bad, :home, {:longer_than, 69}}}
    # Over 93 it is still the nearer bound that says so.
    assert new(home: home.(94)) == {:refused, {:bad, :home, {:longer_than, 69}}}

    # An agentless tree starts no service and no tmux server: its bound is the old one.
    agentless = [home: home.(93), instance: "a", programs: %{}, env: %{path: "/bin"}]
    assert {:ok, %Config{}} = Config.new([agents: false] ++ agentless)

    assert Config.new([agents: false, home: home.(94)] ++ Keyword.delete(agentless, :home)) ==
             {:refused, {:bad, :home, {:longer_than, 93}}}

    assert new(home: "caf") == {:refused, {:bad, :home}}
  end

  # F-201: a config with `agents: false` needs only what that tree reads.
  test "an agentless config needs only home, instance, programs and env's path" do
    fields = [home: "/srv/caf", instance: "a", programs: %{}, agents: false]

    assert {:ok, %Config{accounts: [], ports: nil, claude: nil, user: nil}} =
             Config.new(fields ++ [env: %{path: "/bin"}])

    for bad <- [%{}, %{path: nil}, nil],
        do: assert(Config.new(fields ++ [env: bad]) == {:refused, {:bad, :env}})

    assert Config.new(fields) == {:refused, {:bad, :env}}
    # A user given is still checked; the agents' keys stay required where agents run.
    assert Config.new(fields ++ [env: %{path: "/bin"}, user: ""]) == {:refused, {:bad, :user}}
    assert Config.new(Keyword.delete(@fields, :ports)) == {:refused, {:bad, :ports}}
    assert Config.new(Keyword.delete(@fields, :claude)) == {:refused, {:bad, :claude}}
    assert Config.new(Keyword.delete(@fields, :accounts)) == {:refused, {:bad, :accounts}}
  end

  # F-209, from F-207's new-3: no part of an agentless tree reads these, so each is refused
  # there, a well-formed value and an empty one alike; a tree that runs agents takes each.
  test "an agentless config refuses each key only an agent's part reads" do
    agentless = [home: "/srv/caf", instance: "a", programs: %{}, env: %{path: "/bin"}]

    keys = [
      usable: [{Flagged, flagged: ["side"]}, nil],
      tool_hooks: [{Hooks, why: "no"}, nil],
      extensions: [[{Board, board: "web"}], []],
      dialogs: [%{trust: "Yes, I trust this folder"}, %{}]
    ]

    for {key, values} <- keys, value <- values do
      assert Config.new([{:agents, false}, {key, value}] ++ agentless) == {:refused, {:bad, key}}
      assert {:ok, %Config{}} = new([{key, value}])
    end

    assert {:ok, %Config{agents: false}} = Config.new([agents: false] ++ agentless)
  end

  # F-203, from F-201's new-2: a tree that runs agents reads `env.path` at its start, so a config
  # without one is refused, never a crash of the tree's `init`.
  test "an env without a path is refused for a tree that runs agents too" do
    for bad <- [%{}, %{path: nil}, %{home: "/srv/caf"}],
        do: assert(new(env: bad) == {:refused, {:bad, :env}})
  end

  test "heavy: an entry's host is the workstation or a declared host (F-296)" do
    mac = Host.ssh("mac", "/usr/bin/ssh", "me@mac.local", "/bin/kill")
    hosts = %{"mac" => %{host: mac, dir: "/Users/me/caf"}}
    heavy = [%{match: "^mix test", class: :heavy, host: "mac"}]

    assert {:ok, %Config{}} = new(hosts: hosts, heavy: heavy)
    assert {:ok, %Config{}} = new(heavy: [%{match: "^make", class: :heavy, host: "ws"}])
    assert new(heavy: heavy) == {:refused, {:bad, :heavy, {:no_host, "mac"}}}

    assert new(heavy: [%{match: "^make", class: :heavy, host: ""}]) ==
             {:refused, {:bad, :heavy, {:host, 0}}}

    # Hosts in order (F-304): each declared, each named once.
    listed = [%{match: "^mix test", class: :heavy, host: ["mac", "ws"]}]
    assert {:ok, %Config{}} = new(hosts: hosts, heavy: listed)
    assert new(heavy: listed) == {:refused, {:bad, :heavy, {:no_host, "mac"}}}
    twice = [%{match: "^make", class: :heavy, host: ["ws", "ws"]}]
    assert new(heavy: twice) == {:refused, {:bad, :heavy, {:host, 0}}}

    # F-348: a pattern not anchored at the command's start names its entry.
    unanchored = [%{match: "^make", class: :heavy}, %{match: "mix test", class: :heavy}]
    assert new(heavy: unanchored) == {:refused, {:bad, :heavy, {:unanchored, 1}}}

    # F-349: every refusal of `Runs.heavy/1` passes through with its entry's index.
    ok = %{match: "^make", class: :heavy}
    forwards = Map.put(ok, :forwards, [%{unix: "rel.sock", env: []}])

    for {entry, reason} <- [
          {%{match: "^make"}, :entry},
          {%{match: "(", class: :heavy}, :regex},
          {%{match: "make", class: :heavy}, :unanchored},
          {Map.put(ok, :host, ""), :host},
          {forwards, :forwards},
          {Map.put(ok, :needs, %{cores: 0}), :needs},
          {Map.put(ok, :name, 7), :name}
        ],
        do: assert(new(heavy: [ok, entry]) == {:refused, {:bad, :heavy, {reason, 1}}})

    assert new(heavy: :none) == {:refused, {:bad, :heavy}}
  end

  # F-398, from F-396's new-1: a pool entry with no pool host would be refused at every run.
  test "heavy: a pool entry needs a pool host to grant it" do
    mac = Host.ssh("mac", "/usr/bin/ssh", "me@mac.local", "/bin/kill")
    plain = %{"mac" => %{host: mac, dir: "/Users/me/caf"}}
    pooled = %{"mac" => %{host: mac, dir: "/Users/me/caf", pool: true}}
    heavy = [%{match: "^make", class: :heavy}, %{match: "^mix test", class: :heavy, pool: true}]

    assert new(heavy: heavy) == {:refused, {:bad, :heavy, {:no_pool_host, 1}}}
    assert new(hosts: plain, heavy: heavy) == {:refused, {:bad, :heavy, {:no_pool_host, 1}}}

    assert {:ok, %Config{}} = new(hosts: pooled, pool: %{revision: "abc"}, heavy: heavy)
    assert {:ok, %Config{}} = new(hosts: plain, heavy: [hd(heavy)])
  end

  # F-624, from F-623's new-1: a pool host takes only pool requests, so a host order or a
  # host's resource naming one would be refused `pool_host` at every lease.
  test "heavy and resources: a host order or a host's resource may not name a pool host" do
    host_a = Host.ssh("host_a", "/usr/bin/ssh", "me@host_a", "/bin/kill")
    host_b = Host.ssh("host_b", "/usr/bin/ssh", "me@host_b", "/bin/kill")

    hosts = %{
      "host_a" => %{host: host_a, dir: "/srv/caf"},
      "host_b" => %{host: host_b, dir: "/srv/caf", pool: true}
    }

    pooled = [hosts: hosts, pool: %{revision: "abc"}]
    ok = %{match: "^make", class: :heavy, host: ["host_a", "ws"]}

    assert {:ok, %Config{}} = new(pooled ++ [heavy: [ok], resources: %{{"slot", "host_a"} => 1}])

    for order <- [["host_b", "ws"], ["host_a", "host_b"], "host_b"] do
      heavy = [ok, %{ok | host: order}]

      assert new(pooled ++ [heavy: heavy]) ==
               {:refused, {:bad, :heavy, {:pool_host, "host_b", 1}}}
    end

    assert new(pooled ++ [resources: %{"slot" => 1, {"slot", "host_b"} => 1}]) ==
             {:refused, {:bad, :resources, {:pool_host, {"slot", "host_b"}}}}
  end

  # F-613: a label is met by some pool host's `has:`, or the config is refused at start, as no
  # run of the entry could ever be granted.
  test "heavy: a needed label is declared by a pool host, and labels are in shape" do
    mac = Host.ssh("mac", "/usr/bin/ssh", "me@mac.local", "/bin/kill")
    box = Host.ssh("box", "/usr/bin/ssh", "me@box", "/bin/kill")

    at = fn mac_has ->
      [
        pool: %{revision: "abc"},
        hosts: %{
          "mac" => Map.merge(%{host: mac, dir: "/Users/me/caf", pool: true}, mac_has),
          "box" => %{host: box, dir: "/srv/caf", pool: true, has: ["postgres"]}
        }
      ]
    end

    entry = fn has -> %{match: "^mix test", class: :heavy, pool: true, needs: %{has: has}} end
    heavy = [%{match: "^make", class: :heavy}, entry.(["postgres", "browser"])]

    assert new(at.(%{}) ++ [heavy: heavy]) == {:refused, {:bad, :heavy, {:unmet, "browser", 1}}}

    # Each label is declared by some host; one host declares them all (F-618 refuses a split).
    assert {:ok, %Config{}} = new(at.(%{has: ["browser", "postgres"]}) ++ [heavy: heavy])
    assert {:ok, %Config{}} = new(at.(%{has: []}) ++ [heavy: [entry.(["postgres"])]])

    # A label on a host's own entry out of shape, or on a host outside the pool.
    for has <- [[""], "browser", [:browser]] do
      assert new(at.(%{has: has}) ++ [heavy: []]) == {:refused, {:bad, :hosts, {"mac", :has}}}
    end

    plain = %{"mac" => %{host: mac, dir: "/Users/me/caf", has: ["browser"]}}
    assert new(hosts: plain) == {:refused, {:bad, :hosts, {"mac", :has}}}

    # A label out of shape in the needs is the entry's own refusal.
    assert new(at.(%{}) ++ [heavy: [entry.([""])]]) == {:refused, {:bad, :heavy, {:needs, 0}}}

    assert new(at.(%{}) ++ [heavy: [entry.("postgres")]]) ==
             {:refused, {:bad, :heavy, {:needs, 0}}}
  end

  # F-820: a pool host's most runs at once is a positive integer, on a pool host only.
  test "hosts: a pool entry's runs is a positive integer" do
    mac = Host.ssh("mac", "/usr/bin/ssh", "me@mac.local", "/bin/kill")
    at = fn more -> %{"mac" => Map.merge(%{host: mac, dir: "/Users/me/caf"}, more)} end
    pooled = fn more -> [pool: %{revision: "abc"}, hosts: at.(Map.put(more, :pool, true))] end

    assert {:ok, %Config{}} = new(pooled.(%{runs: 4}))
    assert {:ok, %Config{}} = new(pooled.(%{}))

    for runs <- [0, -1, 1.5, "4", nil] do
      assert new(pooled.(%{runs: runs})) == {:refused, {:bad, :hosts, {"mac", :runs}}}
    end

    assert new(hosts: at.(%{runs: 4})) == {:refused, {:bad, :hosts, {"mac", :runs}}}
  end

  # F-618: every label is declared by some pool host, yet no one host meets the entry's static
  # needs together, so no run of it could be granted: refused at start, as one explicit reason.
  # The config checks only what a host declares (its name and `has`); its OS, cores and memory
  # come from its beat, so the grant alone judges them.
  test "heavy: one pool host meets a pool entry's declared needs together" do
    mac = Host.ssh("mac", "/usr/bin/ssh", "me@mac.local", "/bin/kill")
    box = Host.ssh("box", "/usr/bin/ssh", "me@box", "/bin/kill")

    at = fn mac_has, box_has ->
      [
        pool: %{revision: "abc"},
        hosts: %{
          "mac" => %{host: mac, dir: "/Users/me/caf", pool: true, has: mac_has},
          "box" => %{host: box, dir: "/srv/caf", pool: true, has: box_has}
        }
      ]
    end

    entry = fn needs -> %{match: "^mix test", class: :heavy, pool: true, needs: needs} end
    both = %{has: ["browser", "postgres"]}

    # Split labels: each is declared, no host declares both.
    assert new(at.(["browser"], ["postgres"]) ++ [heavy: [entry.(both)]]) ==
             {:refused, {:bad, :heavy, {:no_fit, %{host: nil, has: ["browser", "postgres"]}, 0}}}

    # The reason names the first such entry by its index, and the needs the config judged.
    heavy = [%{match: "^make", class: :heavy}, entry.(%{has: ["browser"]}), entry.(both)]

    assert new(at.(["browser"], ["postgres"]) ++ [heavy: heavy]) ==
             {:refused, {:bad, :heavy, {:no_fit, %{host: nil, has: ["browser", "postgres"]}, 2}}}

    # One host covers them all: it passes, whichever host that is.
    assert {:ok, %Config{}} = new(at.(["browser", "postgres"], []) ++ [heavy: [entry.(both)]])

    assert {:ok, %Config{}} =
             new(at.(["postgres"], ["postgres", "browser"]) ++ [heavy: [entry.(both)]])

    # A label no host declares keeps its own reason, ahead of this one.
    assert new(at.(["browser"], ["postgres"]) ++ [heavy: [entry.(%{has: ["gpu", "browser"]})]]) ==
             {:refused, {:bad, :heavy, {:unmet, "gpu", 0}}}

    # `os` is a need the config cannot judge, so it neither refuses nor saves an entry: labels
    # split across hosts are still refused, and labels one host covers still pass.
    split_os = Map.put(both, :os, "darwin")

    assert new(at.(["browser"], ["postgres"]) ++ [heavy: [entry.(split_os)]]) ==
             {:refused, {:bad, :heavy, {:no_fit, %{host: nil, has: ["browser", "postgres"]}, 0}}}

    assert {:ok, %Config{}} = new(at.(["browser", "postgres"], []) ++ [heavy: [entry.(split_os)]])

    # A named host must itself declare the labels, though another host does.
    named = Map.put(%{has: ["browser"]}, :host, "box")

    assert new(at.(["browser"], ["postgres"]) ++ [heavy: [entry.(named)]]) ==
             {:refused, {:bad, :heavy, {:no_fit, %{host: "box", has: ["browser"]}, 0}}}

    assert {:ok, %Config{}} = new(at.([], ["browser"]) ++ [heavy: [entry.(named)]])

    # A named host outside the pool never takes a run.
    ghost = %{host: "ghost"}

    assert new(at.([], []) ++ [heavy: [entry.(ghost)]]) ==
             {:refused, {:bad, :heavy, {:no_fit, %{host: "ghost", has: []}, 0}}}
  end

  # F-619: the workstation as a pool member names labels too, which meet a run's needs, and it
  # needs a pool host beside it.
  test "workstation_pool: its labels meet a run's needs, beside a pool host" do
    host_b = Host.ssh("host_b", "/usr/bin/ssh", "me@host_b", "/bin/kill")

    pooled = [
      pool: %{revision: "abc"},
      hosts: %{"host_b" => %{host: host_b, dir: "/srv/caf", pool: true}}
    ]

    heavy = [%{match: "^mix test", class: :heavy, pool: true, needs: %{has: ["gpu"]}}]

    assert new(pooled ++ [heavy: heavy]) == {:refused, {:bad, :heavy, {:unmet, "gpu", 0}}}

    assert {:ok, %Config{workstation_pool: %{has: ["gpu"]}}} =
             new(pooled ++ [heavy: heavy, workstation_pool: %{has: ["gpu"]}])

    assert {:ok, %Config{}} = new(pooled ++ [workstation_pool: %{}])

    for {ws, why} <- [{%{has: [""]}, :has}, {%{dir: "/x"}, :shape}, {[], :shape}] do
      assert new(pooled ++ [workstation_pool: ws]) == {:refused, {:bad, :workstation_pool, why}}
    end

    assert new(workstation_pool: %{}) == {:refused, {:bad, :workstation_pool, :no_pool_host}}

    # F-891: such a run's `PATH` is this machine's own, which the config must name.
    others = [workstation_pool: %{other_hosts: true}]
    assert {:ok, %Config{workstation_pool: %{other_hosts: true}}} = new(pooled ++ others)

    assert new(pooled ++ [workstation_pool: %{other_hosts: "yes"}]) ==
             {:refused, {:bad, :workstation_pool, :other_hosts}}

    assert new(pooled ++ others ++ [env: %{path: ""}]) ==
             {:refused, {:bad, :workstation_pool, :no_path}}

    assert new(pooled ++ others ++ [env: %{}]) == {:refused, {:bad, :env}}

    # F-618's fit check counts the workstation as a member: only it may cover an entry's needs
    # together, and with neither it nor any one remote host covering them the entry is refused.
    labeled = put_in(pooled, [:hosts, "host_b", :has], ["browser"])
    both = [%{match: "^mix test", class: :heavy, pool: true, needs: %{has: ["gpu", "browser"]}}]

    assert {:ok, %Config{}} =
             new(labeled ++ [heavy: both, workstation_pool: %{has: ["gpu", "browser"]}])

    assert new(labeled ++ [heavy: both, workstation_pool: %{has: ["gpu"]}]) ==
             {:refused, {:bad, :heavy, {:no_fit, %{host: nil, has: ["gpu", "browser"]}, 0}}}

    # An entry may name the workstation as its host, by the config's name for it.
    named = [%{match: "^mix test", class: :heavy, pool: true, needs: %{host: "ws", has: ["gpu"]}}]
    assert {:ok, %Config{}} = new(labeled ++ [heavy: named, workstation_pool: %{has: ["gpu"]}])
  end

  # F-621: a pool member's quiet windows, the workstation's too, are checked with the zone
  # database the tree passes the `Scheduler`, so a zone it cannot resolve stops the start.
  test "quiet: a member's windows are checked, their zones by the tree's database" do
    host_a = Host.ssh("host_a", "/usr/bin/ssh", "me@host_a", "/bin/kill")
    host_b = Host.ssh("host_b", "/usr/bin/ssh", "me@host_b", "/bin/kill")
    night = %{from: "00:00", to: "08:30", tz: "Asia/Tokyo"}

    at = fn quiet, pool ->
      [
        pool: %{revision: "abc"},
        hosts: %{
          "host_a" => %{host: host_a, dir: "/srv/caf", pool: true},
          "host_b" => %{host: host_b, dir: "/srv/caf", pool: pool, quiet: quiet}
        }
      ]
    end

    assert {:ok, %Config{hosts: %{"host_b" => %{quiet: [^night]}}}} = new(at.([night], true))

    assert {:ok, %Config{workstation_pool: %{quiet: [^night]}}} =
             new(at.([], true) ++ [workstation_pool: %{quiet: [night]}])

    cases = [
      {[%{night | tz: "Nowhere/Zone"}], {:unknown_tz, "Nowhere/Zone"}},
      {[%{night | from: "25:00"}], :time},
      {[%{night | to: "00:00"}], :empty},
      {[Map.delete(night, :tz)], :shape},
      {night, :shape}
    ]

    for {quiet, why} <- cases do
      assert new(at.(quiet, true)) == {:refused, {:bad, :quiet, {"host_b", why}}}

      assert new(at.([], true) ++ [workstation_pool: %{quiet: quiet}]) ==
               {:refused, {:bad, :quiet, {"ws", why}}}
    end

    assert new(at.([night], false)) == {:refused, {:bad, :quiet, {"host_b", :not_member}}}
  end

  # F-375, F-380's new-5: caf writes only in its home, so a pool entry reached as caf keeps its
  # dir there; an entry that names another user, or is no pool host, is not caf's.
  test "a pool entry reached as caf is refused a dir outside caf's home" do
    box = Host.ssh("box", "/usr/bin/ssh", "box", "/bin/kill")
    me = Host.ssh("box", "/usr/bin/ssh", "me@box", "/bin/kill")
    at = fn host, dir, pool -> [hosts: %{"box" => %{host: host, dir: dir, pool: pool}}] end
    pool = [pool: %{revision: "abc"}]

    for dir <- ["/srv/caf", "/var/lib/caf/../srv", "/var/lib/cafe"] do
      assert new(at.(box, dir, true) ++ pool) ==
               {:refused, {:bad, :hosts, {"box", {:dir_outside_caf_home, dir}}}}
    end

    for dir <- ["/var/lib/caf", "/var/lib/caf/caf", "/Users/caf/caf"],
        do: assert({:ok, %Config{}} = new(at.(box, dir, true) ++ pool))

    assert {:ok, %Config{}} = new(at.(me, "/srv/caf", true) ++ pool)
    assert {:ok, %Config{}} = new(at.(box, "/srv/caf", false))
  end

  test "agents and restart_wait: an agentless tree on request; a bounded wait" do
    assert {:ok, %Config{agents: true, restart_wait: @subject_default_restart_wait}} = new([])

    assert {:ok, %Config{agents: false, restart_wait: @subject_restart_wait}} =
             new(agents: false, restart_wait: @subject_restart_wait)

    for bad <- [nil, "false", 0], do: assert(new(agents: bad) == {:refused, {:bad, :agents}})

    for bad <- [:infinity, 0, -1, 1.5, nil],
        do: assert(new(restart_wait: bad) == {:refused, {:bad, :restart_wait}})
  end

  test "run_timeout_bound: the longest caf-run --timeout, a day by default (F-734)" do
    assert {:ok, %Config{run_timeout_bound: 86_400_000}} = new([])
    assert {:ok, %Config{run_timeout_bound: 14_400_000}} = new(run_timeout_bound: 14_400_000)

    for bad <- [0, -1, :infinity, 1.5e7, "1"],
        do: assert(new(run_timeout_bound: bad) == {:refused, {:bad, :run_timeout_bound}})
  end

  test "hold_bound: how long a run nobody works for keeps its copy (F-923)" do
    assert {:ok, %Config{hold_bound: 1_800_000}} = new([])
    assert {:ok, %Config{hold_bound: @subject_hold_bound}} = new(hold_bound: @subject_hold_bound)

    for bad <- [0, -1, 1.5, "60000", :infinity, nil],
        do: assert(new(hold_bound: bad) == {:refused, {:bad, :hold_bound}})
  end

  test "sync_bound: a run's sync bounds, a first sync's longer, each bounded (F-711)" do
    assert {:ok, %Config{sync_bound: %{usual: 60_000, first: 240_000}}} = new([])
    bound = %{usual: 30_000, first: 120_000}
    assert {:ok, %Config{sync_bound: ^bound}} = new(sync_bound: bound)

    for bad <- [
          %{usual: 60_000, first: :infinity},
          %{usual: :infinity, first: 240_000},
          %{usual: 0, first: 240_000},
          %{usual: 60_000, first: 30_000},
          %{usual: 60_000, first: 240_001},
          %{usual: 60_000, first: 1.5e5},
          %{usual: 60_000},
          %{usual: 60_000, first: 240_000, cut: 1},
          60_000,
          nil
        ],
        do: assert(new(sync_bound: bad) == {:refused, {:bad, :sync_bound}})

    # Only an agent's tree runs the wrapper's plug that reads it.
    assert new(agents: false, sync_bound: bound) == {:refused, {:bad, :sync_bound}}
  end

  test "tidy: an optional retry, in ms, for a pass put off (F-809)" do
    assert {:ok, %Config{tidy: %{retry: 5_000}}} = new(tidy: %{at: :ends, cap: 20, retry: 5_000})
    assert {:ok, %Config{tidy: tidy}} = new(tidy: %{at: :ends, cap: 20})
    refute Map.has_key?(tidy, :retry)

    for bad <- [0, -1, 1.5, "60000"],
        do: assert(new(tidy: %{at: :ends, cap: 20, retry: bad}) == {:refused, {:bad, :tidy}})
  end

  test "viewer: one size for every viewer, {200, 50} by default" do
    assert {:ok, %Config{viewer: {120, 40}}} = new(viewer: {120, 40})
    assert {:ok, %Config{viewer: {200, 50}}} = new([])

    for bad <- [{0, 50}, {200, -1}, [200, 50], {200.0, 50}, nil],
        do: assert(new(viewer: bad) == {:refused, {:bad, :viewer}})
  end

  test "restarts: the tree's budget, OTP's by default" do
    assert {:ok, %Config{restarts: %{max_restarts: 0, max_seconds: 60}}} =
             new(restarts: %{max_restarts: 0, max_seconds: 60})

    assert {:ok, %Config{restarts: %{max_restarts: 3, max_seconds: 5}}} = new([])

    for bad <- [
          %{max_restarts: 3},
          %{max_restarts: -1, max_seconds: 5},
          %{max_restarts: 3, max_seconds: 0},
          %{max_restarts: 3, max_seconds: 5, period: 1},
          [max_restarts: 3, max_seconds: 5]
        ],
        do: assert(new(restarts: bad) == {:refused, {:bad, :restarts}})
  end

  test "loaded: the framework's and the extensions' tool names, checked whole (F-1082)" do
    loaded = %{main: ["message", "board_cards"]}
    assert {:ok, c} = new(extensions: [{Board, board: "web"}], loaded: loaded)
    assert c.loaded == loaded
    assert {:ok, %Config{loaded: none}} = new([])
    assert none == %{}

    for {bad, why} <- [
          {%{main: ["board_cards"]}, {:loaded, "board_cards", :no_tool}},
          {%{delegate: ["end_main"]}, {:loaded, "end_main", {:renamed, "end"}}},
          {%{main: [1]}, {:loaded, :main, :not_names}},
          {%{mains: []}, {:loaded, :mains, :unknown_key}},
          {nil, {:loaded, nil, :not_a_map}}
        ],
        do: assert(new(loaded: bad) == {:refused, {:bad, :loaded, why}})
  end

  test "extensions: a module and its options as data, made into its bundle" do
    assert {:ok, c} = new(extensions: [{Board, board: "web"}])
    assert c.extensions == [{Board, [board: "web"]}]
    assert {:ok, [%{name: "board", tools: [tool]}]} = Config.extensions(c, fn :mcp -> :live end)
    # The part is looked up when the tool is called.
    assert tool.call.("app-main", %{}) == {:ok, %{caller: "app-main", board: "web", mcp: :live}}

    assert {:ok, %Config{extensions: []}} = new([])

    refusals = [
      {[%{name: "board", tools: []}], {:not_an_extension, %{name: "board", tools: []}}},
      {[{Enum, []}], {:not_an_extension, {Enum, []}}},
      {[{Board, board: fn -> "web" end}], {:not_data, Board}},
      {[{Board, board: self()}], {:not_data, Board}},
      {[{Raising, []}], {:raised, Raising, "no board"}},
      {[{Board, name: "message"}], {:extension, "message", :clashes}},
      {[{Board, []}, {Board, []}], {:extensions, :names_twice}},
      {Board, {:not_an_extension, Board}}
    ]

    for {bad, why} <- refusals,
        do: assert(new(extensions: bad) == {:refused, {:bad, :extensions, why}})
  end

  # F-680: `short` and `landing_reserve` on one resource must leave a unit of its declared
  # capacity for a long heavy run. The default's two slots leave none; three leave one. On two
  # resources both pass.
  test "parts: a landing reserve beside a short reserve on the same resource leaves a unit" do
    short = %{resource: "slot", reserve: 1, under: 1_800_000}
    both = %{short: short, landing_reserve: %{resource: "slot", reserve: 1}}

    assert {:ok, _} = new(resources: %{"slot" => 3}, parts: %{scheduler: both})

    assert new(
             parts: %{
               scheduler: %{short: short, landing_reserve: %{resource: "slot", reserve: 1}}
             }
           ) ==
             {:refused, {:bad, :parts, {:scheduler, :landing_reserve}}}

    assert {:ok, _} =
             new(
               parts: %{
                 scheduler: %{short: short, landing_reserve: %{resource: "gpu", reserve: 1}}
               }
             )
  end

  # F-970: the classes the kept units serve leave out one that takes the resource, by `lease` or
  # `job_lease`. An option with no `classes` is not asked, as before.
  test "parts: the classes a landing reserve serves leave its resource a class outside them" do
    parts = fn keep -> %{scheduler: %{landing_reserve: Map.merge(%{reserve: 1}, keep)}} end
    slot = parts.(%{resource: "slot", classes: [:landing, :delegate]})
    refused = {:refused, {:bad, :parts, {:scheduler, :landing_reserve}}}
    jobs = %{landing: %{"slot" => 1}, delegate: %{"slot" => 1}, heavy: %{}}

    assert {:ok, _} = new(parts: slot)
    assert new(parts: slot, job_lease: jobs) == refused
    assert {:ok, _} = new(parts: parts.(%{resource: "slot"}), job_lease: jobs)

    # A person's main session takes a seat, so delegates may be served there.
    assert {:ok, _} = new(parts: parts.(%{resource: "seat", classes: [:landing, :delegate]}))
    assert new(parts: parts.(%{resource: "slot", classes: [:delegate]})) == refused

    # F-1101: a kept unit lent to short heavy runs.
    assert {:ok, _} = new(parts: parts.(%{resource: "slot", lend: %{under: 600_000}}))
    assert new(parts: parts.(%{resource: "slot", lend: %{under: 0}})) == refused
  end

  # Each option of each part: a value of its type is passed over the tree's wiring, none
  # leaves the part's default, and one out of shape is refused naming the part and option.
  test "parts: each part's own options, accepted, defaulted and refused by name" do
    good = %{
      :ms => 1_000,
      :count => 2,
      # 0 keeps no place (F-607).
      :count_or_zero => 0,
      :share => 0.9,
      :path => "/srv/caf/old.db",
      :name => "sam",
      :ms_or_nil => nil,
      :by_class => %{main: 1, landing: 2, delegate: 3, heavy: 4},
      :fd => 0,
      :prefixes => %{"app" => "CAT"},
      :short => %{resource: "slot", reserve: 1, under: 1_800_000},
      :landing_reserve => %{resource: "slot", reserve: 1},
      :open_work => [until_flags: [{"check", "--timeout"}]],
      :status_table => CodingAgentFramework.Records.Status.default(),
      :module_opts => {Enum, []},
      :boolean => false,
      :record_types => ["bug", "task"],
      :key_word => "WORK",
      :key_words => ["WORK"]
    }

    bad = %{:ms => 0, :count => -1, :path => "old.db", :ms_or_nil => "1", :name => " ", :fd => -1}
    bad = Map.merge(bad, %{by_class: %{main: 1}, prefixes: %{"app" => "cat-1"}})
    bad = Map.put(bad, :count_or_zero, -1)
    bad = Map.put(bad, :share, 1.5)
    bad = Map.put(bad, :short, %{resource: "slot", reserve: 0, under: 1})
    bad = Map.put(bad, :landing_reserve, %{resource: "slot", reserve: 1, under: 1})
    bad = Map.put(bad, :open_work, until_flags: [{:check, "--timeout"}])
    bad = Map.put(bad, :boolean, "false")
    bad = Map.merge(bad, %{status_table: %{states: []}, module_opts: "Enum"})
    bad = Map.merge(bad, %{record_types: ["bug", "bug"], key_word: "work", key_words: ["KB"]})

    for {part, options} <- Config.parts(), {option, type} <- options do
      {kind, value} =
        case type do
          {:ms, below} -> {{:ms, below}, below - 1}
          kind -> {kind, good[kind]}
        end

      refused = if match?({:ms, _}, kind), do: elem(kind, 1), else: bad[kind]

      assert {:ok, c} = new(parts: %{part => %{option => value}})
      assert Config.options(c, part, wired: 1) == [{:wired, 1}, {option, value}]

      assert {:ok, c} = new([])
      assert Config.options(c, part, wired: 1) == [wired: 1]

      assert new(parts: %{part => %{option => refused}}) ==
               {:refused, {:bad, :parts, {part, option}}}
    end

    assert new(parts: %{tmux: %{}}) == {:refused, {:bad, :parts, :tmux}}
    assert new(parts: %{intake: [beat: 1]}) == {:refused, {:bad, :parts, :intake}}
    assert new(parts: %{intake: %{db: "/x"}}) == {:refused, {:bad, :parts, {:intake, :db}}}
    assert new(parts: []) == {:refused, {:bad, :parts}}
  end

  # F-731: the Registry's follow, set by the config, its own 1 s default when the config is silent.
  test "parts: the registry's follow is taken up to 60 s, absent by default, else refused" do
    assert {:ok, c} = new(parts: %{registry: %{follow: 50}})
    assert Config.options(c, :registry, db: "caf.db") == [db: "caf.db", follow: 50]
    assert {:ok, c} = new(parts: %{registry: %{follow: 60_000}})
    assert Config.options(c, :registry, [])[:follow] == 60_000
    assert {:ok, c} = new([])
    assert Config.options(c, :registry, db: "caf.db") == [db: "caf.db"]

    for bad <- [0, -1, 60_001, 1.5, "50", nil] do
      assert new(parts: %{registry: %{follow: bad}}) ==
               {:refused, {:bad, :parts, {:registry, :follow}}}
    end
  end

  # F-446: the tracker's open work, every shape the tracker reads and none other.
  test "parts: the tracker's open_work names programs and flags as strings, or is refused" do
    flags = [{"check", "--timeout"}, {"ci-wait", "--wait"}]
    assert {:ok, c} = new(parts: %{tracker: %{open_work: [until_flags: flags]}})

    assert Config.options(c, :tracker, sources: []) == [
             sources: [],
             open_work: [until_flags: flags]
           ]

    assert {:ok, _} = new(parts: %{tracker: %{open_work: []}})
    assert {:ok, c} = new(parts: %{tracker: %{load_timeout: @subject_load_timeout}})

    assert Config.options(c, :tracker, sources: []) == [
             sources: [],
             load_timeout: @subject_load_timeout
           ]

    for bad <- [
          [until_flags: [{"check", :timeout}]],
          [until_flags: [{"check", "--timeout", 1}]],
          [until_flags: [{"", "--t"}]],
          [until_flags: [{"check", ""}]],
          [until_flags: {"check", "--timeout"}],
          [until: [{"check", "--timeout"}]],
          [{"check", "--timeout"}],
          %{until_flags: []}
        ] do
      assert new(parts: %{tracker: %{open_work: bad}}) ==
               {:refused, {:bad, :parts, {:tracker, :open_work}}}
    end

    assert new(parts: %{tracker: %{sources: []}}) ==
             {:refused, {:bad, :parts, {:tracker, :sources}}}
  end
end
