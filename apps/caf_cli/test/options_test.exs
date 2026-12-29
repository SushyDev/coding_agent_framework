defmodule CodingAgentFramework.ClaudeCLI.OptionsTest do
  use ExUnit.Case, async: true

  @subject_tool_timeout 1_000
  alias CodingAgentFramework.{ClaudeCLI, ClaudeCLI.Options, Accounts.Account}

  doctest Options

  @own "/caf/own.settings.json"
  @options %{
    settings: %{"permissions" => %{"deny" => ["Bash(git push *)"]}},
    env: %{"APP_MODE" => "review", "APP_NOTE" => "two\nlines"},
    add_dirs: ["/srv/docs"],
    append_system_prompt: "- Be brief.",
    allowed_tools: ["Read", "Bash(git log *)"],
    disallowed_tools: ["WebFetch"]
  }

  defp launch(role, more) do
    env = %{home: "/h", path: "/bin", term: "dumb", lang: "C.UTF-8"}

    opts =
      more ++
        [
          claude: "/c",
          model: "o",
          name: "u",
          tool_timeout: @subject_tool_timeout,
          prompt: "p",
          env: env
        ]

    account = Account.at("work", "/caf/work")

    if role == :headless,
      do: ClaudeCLI.headless(account, [session_id: "s"] ++ opts),
      else: ClaudeCLI.session(role, account, opts)
  end

  test "each option is its flag after the agent's own settings file, and its env is added" do
    own =
      ["--settings", @own, "--add-dir", "/srv/docs", "--allowedTools", "Read", "Bash(git log *)"] ++
        ["--disallowedTools", "WebFetch", "--append-system-prompt=- Be brief.", "--mcp-config"]

    for role <- [:parent, :delegate, :headless] do
      assert {:ok, %{argv: argv, env: env}} = launch(role, options: @options, settings: @own)
      assert Enum.chunk_every(argv, length(own), 1) |> Enum.member?(own)

      assert [{"APP_MODE", _}, {"APP_NOTE", "two\nlines"}, {"DISABLE_AUTOUPDATER", _}] =
               Enum.take(env, -3)
    end

    assert {:ok, %{argv: plain}} = launch(:headless, options: %{})
    assert "/caf/work/framework/delegate.settings.json" in plain
    assert launch(:headless, options: @options) == {:refused, {:missing, :settings}}
    assert Options.decode(Options.encode(@options)) == {:ok, @options}
  end

  # F-1055: a row written before the key was refused.
  test "stored options lose only the days, and are refused for another reserved key" do
    days = ~s({"settings":{"cleanupPeriodDays":1,"theme":"dark"}})
    assert Options.decode(days) == {:ok, %{settings: %{"theme" => "dark"}}}
    assert Options.names_days?(days)
    refute Options.names_days?(~s({"settings":{"theme":"dark"}}))

    both = ~s({"settings":{"cleanupPeriodDays":1,"hooks":{}}})
    assert Options.decode(both) == {:refused, {:bad_option, :settings, {:reserved, "hooks"}}}
  end

  test "each bad value is refused before a launch, naming the option" do
    for {options, {option, why}} <- [
          {%{"other" => 1}, {"other", :unknown}},
          {%{settings: %{"hooks" => %{}}}, {:settings, {:reserved, "hooks"}}},
          {%{settings: %{"skillOverrides" => %{"auto-mode-setup" => "on"}}},
           {:settings, {:reserved_skill, "auto-mode-setup"}}},
          {%{settings: %{"skillOverrides" => %{"review" => 1}}},
           {:settings, {:bad_skill, {"review", 1}}}},
          {%{settings: %{"skillOverrides" => "off"}}, {:settings, {:bad_skill, "off"}}},
          {%{settings: %{"permissions" => %{"deny" => "Bash"}}},
           {:settings, {:bad_rules, "Bash"}}},
          {%{settings: %{"cleanupPeriodDays" => 9999}},
           {:settings, {:reserved, "cleanupPeriodDays"}}},
          {%{env: %{"PATH" => "/x"}}, {:env, {:reserved, "PATH"}}},
          {%{env: %{"TMUX_PANE" => "%1"}}, {:env, {:reserved, "TMUX_PANE"}}},
          {%{env: %{"CLAUDE_CODE_SIMPLE" => "1"}}, {:env, {:reserved, "CLAUDE_CODE_SIMPLE"}}},
          {%{env: %{"A=B" => "1"}}, {:env, {:bad_name, "A=B"}}},
          {%{add_dirs: ["/srv/../etc"]}, {:add_dirs, {:bad_dir, "/srv/../etc"}}},
          {%{append_system_prompt: String.duplicate("a", 65_537)},
           {:append_system_prompt, {:too_long, 65_536}}},
          {%{allowed_tools: ["--bg"]}, {:allowed_tools, {:bad_pattern, "--bg"}}},
          {%{env: Map.new(1..64, &{"V#{&1}", String.duplicate("v", 5000)})},
           {:options, {:too_long, 262_144}}}
        ] do
      assert launch(:headless, options: options) == {:refused, {:bad_option, option, why}}
    end
  end

  # F-285: an agent's own skill overrides are its own; only the framework's entry is refused.
  test "an agent's skill overrides other than the framework's are kept" do
    settings = %{"skillOverrides" => %{"review" => "off", "notes" => "name-only"}}
    assert Options.check(%{settings: settings}) == {:ok, %{settings: settings}}
  end
end
