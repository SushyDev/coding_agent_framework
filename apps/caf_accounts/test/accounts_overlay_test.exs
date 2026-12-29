defmodule CodingAgentFramework.AccountsOverlayTest do
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestLog

  alias CodingAgentFramework.{Accounts, TestHost}

  test "an agent's rules add to the account's; its other settings replace them; bad is refused" do
    home = Path.join(TestHost.test_dir(), "overlay-#{System.unique_integer([:positive])}")
    {:ok, accounts} = Accounts.new(home, ["work"])
    rules = %{"deny" => ["Bash(rm *)"], "allow" => ["Read"], "defaultMode" => "default"}
    data = %{settings: %{"permissions" => rules, "model" => "opus", "theme" => "dark"}}
    {:ok, account} = Accounts.prepare(accounts, "work", data)
    own = %{"permissions" => %{"deny" => ["Bash(x *)", "Bash(rm *)"], "defaultMode" => "plan"}}

    assert {:ok, path, _} =
             Accounts.overlay(account, :delegate, "a-1", Map.put(own, "model", "m"))

    assert path == Path.join(account.config_dir, "framework/agents/a-1.settings.json")
    deny = ["Bash(rm *)", "Bash(x *)"]

    assert %{
             "permissions" => %{
               "deny" => ^deny,
               "allow" => ["Read", "Artifact", "mcp__caf__screen"],
               "defaultMode" => "plan"
             }
           } =
             %{"model" => "m", "theme" => "dark", "remoteControlAtStartup" => false} =
             JSON.decode!(File.read!(path))

    # The role's file is the base, and it stays as it was.
    assert {:ok, main, _} = Accounts.overlay(account, :parent, "main", %{})
    assert %{"remoteControlAtStartup" => true} = JSON.decode!(File.read!(main))
    assert JSON.decode!(File.read!(account.settings.delegate))["model"] == "opus"
    assert Accounts.overlay(account, :delegate, "../x", %{}) == {:refused, {:bad, :name}}
    gone = %{account | name: "gone", settings: %{delegate: Path.join(home, "none.json")}}
    assert Accounts.overlay(gone, :delegate, "a", %{}) == {:refused, {:not_prepared, "gone"}}
  end

  # F-200: a default is only what nobody said; the account's file and then the agent's win.
  test "an overlay's defaults sit under the account's file and the agent's own settings" do
    home = Path.join(TestHost.test_dir(), "overlay-#{System.unique_integer([:positive])}")
    {:ok, accounts} = Accounts.new(home, ["work"])
    {:ok, account} = Accounts.prepare(accounts, "work", %{settings: %{"theme" => "dark"}})
    defaults = %{"includeGitInstructions" => false, "theme" => "light"}
    written = &JSON.decode!(File.read!(elem(&1, 1)))

    # Nobody said: the default stands. The account's file wins over a default it names.
    assert %{"includeGitInstructions" => false, "theme" => "dark"} =
             written.(Accounts.overlay(account, :delegate, "d-1", %{}, defaults))

    # The agent's own value wins over both.
    own = %{"includeGitInstructions" => true, "theme" => "own"}

    assert %{"includeGitInstructions" => true, "theme" => "own"} =
             written.(Accounts.overlay(account, :delegate, "d-2", own, defaults))

    # No defaults, as before: nothing is added.
    refute Map.has_key?(
             written.(Accounts.overlay(account, :delegate, "d-3", %{})),
             "includeGitInstructions"
           )

    assert Accounts.overlay(account, :delegate, "d-4", %{}, :none) == {:refused, {:bad, :overlay}}
  end

  # F-285: the offer to set up auto mode is off in every file; the app's other entries are kept.
  test "skill overrides merge per entry, and the framework's auto-mode-setup entry wins" do
    home = Path.join(TestHost.test_dir(), "overlay-#{System.unique_integer([:positive])}")
    {:ok, accounts} = Accounts.new(home, ["work"])
    app = %{"auto-mode-setup" => "on", "review" => "off", "notes" => "user-invocable-only"}

    {:ok, account} =
      Accounts.prepare(accounts, "work", %{settings: %{"skillOverrides" => app}})

    account_wide = %{
      "auto-mode-setup" => "off",
      "review" => "off",
      "notes" => "user-invocable-only"
    }

    for file <- [account.settings.parent, account.settings.delegate],
        do: assert(JSON.decode!(File.read!(file))["skillOverrides"] == account_wide)

    own = %{"skillOverrides" => %{"notes" => "off", "draw" => "name-only"}}
    assert {:ok, path, _} = Accounts.overlay(account, :delegate, "d-1", own)

    assert JSON.decode!(File.read!(path))["skillOverrides"] ==
             %{
               "auto-mode-setup" => "off",
               "review" => "off",
               "notes" => "off",
               "draw" => "name-only"
             }

    # Even an overlay given the framework's own entry keeps it off.
    off = %{"skillOverrides" => %{"auto-mode-setup" => "on"}}
    assert {:ok, path, _} = Accounts.overlay(account, :parent, "main", off)
    assert JSON.decode!(File.read!(path))["skillOverrides"] == account_wide

    # An account file written before F-285 has no entry; its overlay gets one.
    File.write!(account.settings.delegate, JSON.encode!(%{"theme" => "dark"}))
    assert {:ok, path, _} = Accounts.overlay(account, :delegate, "d-2", %{})
    assert JSON.decode!(File.read!(path))["skillOverrides"] == %{"auto-mode-setup" => "off"}

    assert Accounts.prepare(accounts, "work", %{settings: %{"skillOverrides" => ["x"]}}) ==
             {:refused, {:bad, {:skillOverrides, ["x"]}}}
  end

  # F-298, F-447: every file allows the Artifact and screen tools; the app's and the agent's own
  # rules are kept.
  test "every settings file allows the framework's tools, added to the caller's own rules" do
    home = Path.join(TestHost.test_dir(), "overlay-#{System.unique_integer([:positive])}")
    {:ok, accounts} = Accounts.new(home, ["work"])
    app = %{"allow" => ["Read", "Artifact"], "deny" => ["WebFetch"]}

    {:ok, account} = Accounts.prepare(accounts, "work", %{settings: %{"permissions" => app}})

    for file <- [account.settings.parent, account.settings.delegate],
        do:
          assert(
            JSON.decode!(File.read!(file))["permissions"] ==
              %{"allow" => ["Read", "Artifact", "mcp__caf__screen"], "deny" => ["WebFetch"]}
          )

    own = %{"permissions" => %{"allow" => ["Bash(mix test)"]}}

    for {role, name} <- [delegate: "d-1", parent: "main"] do
      assert {:ok, path, _} = Accounts.overlay(account, role, name, own)

      assert JSON.decode!(File.read!(path))["permissions"]["allow"] ==
               ["Read", "Artifact", "mcp__caf__screen", "Bash(mix test)"]
    end

    # An account file written before F-298 has no rule; its overlay gets one.
    File.write!(account.settings.delegate, JSON.encode!(%{"theme" => "dark"}))
    assert {:ok, path, _} = Accounts.overlay(account, :delegate, "d-2", %{})
    assert JSON.decode!(File.read!(path))["permissions"] == %{"allow" => Accounts.allowed_tools()}

    assert Accounts.prepare(accounts, "work", %{settings: %{"permissions" => ["x"]}}) ==
             {:refused, {:bad, {:permissions, ["x"]}}}
  end

  # F-447: a tree's start prepares each account again, and an agent's file an earlier build wrote
  # gets this build's entries in place: renamed over whole, its other entries kept.
  test "a prepare rewrites an agent's existing file with the framework's entries, atomically" do
    home = Path.join(TestHost.test_dir(), "refresh-#{System.unique_integer([:positive])}")
    {:ok, accounts} = Accounts.new(home, ["work"])
    {:ok, account} = Accounts.prepare(accounts, "work", %{})
    dir = Path.join(account.config_dir, "framework/agents")

    # As a build before F-447 wrote it: the Artifact rule alone, beside the agent's own.
    old = %{
      "permissions" => %{"allow" => ["Bash(mix test)", "Artifact"], "deny" => ["WebFetch"]},
      "hooks" => %{"Stop" => [%{"hooks" => [%{"type" => "command", "command" => "waiter"}]}]},
      "model" => "opus",
      "skillOverrides" => %{"notes" => "off"}
    }

    File.mkdir_p!(dir)
    old_path = Path.join(dir, "d-1.settings.json")
    File.write!(old_path, JSON.encode!(old))
    before = File.stat!(old_path).inode

    # One this build wrote already is left as it is.
    {:ok, current_path, _} = Accounts.overlay(account, :delegate, "d-2", %{"model" => "m"})
    current = File.read!(current_path)
    current_inode = File.stat!(current_path).inode

    assert {:ok, _} = Accounts.prepare(accounts, "work", %{})

    assert JSON.decode!(File.read!(old_path)) == %{
             old
             | "permissions" => %{
                 "allow" => ["Bash(mix test)", "Artifact", "mcp__caf__screen"],
                 "deny" => ["WebFetch"]
               },
               "skillOverrides" => %{"notes" => "off", "auto-mode-setup" => "off"}
           }

    # Renamed over, so a launch reading it saw the old file or the new one, never a part.
    assert File.stat!(old_path).inode != before
    assert File.ls!(dir) |> Enum.sort() == ["d-1.settings.json", "d-2.settings.json"]
    assert File.read!(current_path) == current
    assert File.stat!(current_path).inode == current_inode

    # A file that is not a settings object never stops a prepare: it is skipped, and logged.
    File.write!(old_path, "[1]")
    log = capture_log(fn -> assert {:ok, _} = Accounts.prepare(accounts, "work", %{}) end)
    assert log =~ "#{old_path} skipped"
    assert File.read!(old_path) == "[1]"
  end

  # F-447: an old agent file is rebuilt as `overlay/5` builds it now, keeping what only it has
  # but its hooks.
  test "refresh_overlay rebuilds an agent's old file from its launch's settings" do
    home = Path.join(TestHost.test_dir(), "rebuild-#{System.unique_integer([:positive])}")
    {:ok, accounts} = Accounts.new(home, ["work"])
    shared = %{"permissions" => %{"deny" => ["WebFetch"]}, "theme" => "dark"}
    {:ok, account} = Accounts.prepare(accounts, "work", %{settings: shared})
    path = Path.join(account.config_dir, "framework/agents/old-main.settings.json")
    File.mkdir_p!(Path.dirname(path))
    stop = [%{"hooks" => [%{"type" => "command", "command" => "waiter"}]}]
    old = %{"hooks" => %{"Stop" => stop}, "model" => "opus", "theme" => "light"}
    File.write!(path, JSON.encode!(old))
    own = %{"permissions" => %{"allow" => ["Bash(mix test)"]}}

    assert Accounts.refresh_overlay(account, :parent, "old-main", own, %{}) == {:ok, path}

    assert %{
             "permissions" => %{
               "allow" => ["Artifact", "mcp__caf__screen", "Bash(mix test)"],
               "deny" => ["WebFetch"]
             },
             "model" => "opus",
             "theme" => "dark",
             "remoteControlAtStartup" => true
           } = JSON.decode!(File.read!(path))

    # The old hooks are gone: a launch now writes none here, and an old one names an old port.
    refute Map.has_key?(JSON.decode!(File.read!(path)), "hooks")

    # Again: nothing changes, nothing is written. An agent with no file gets none.
    inode = File.stat!(path).inode
    assert Accounts.refresh_overlay(account, :parent, "old-main", own, %{}) == {:ok, path}
    assert File.stat!(path).inode == inode
    assert Accounts.refresh_overlay(account, :delegate, "none", %{}, %{}) == {:ok, :absent}
    refute File.exists?(Path.join(Path.dirname(path), "none.settings.json"))
  end

  # F-446: a kind's settings reach its own file only, over the shared ones, under the framework's.
  test "a kind's settings go into its own file only; its rules add to the shared ones" do
    home = Path.join(TestHost.test_dir(), "kinds-#{System.unique_integer([:positive])}")
    {:ok, accounts} = Accounts.new(home, ["work"])
    shared = %{"permissions" => %{"allow" => ["Read"]}, "theme" => "dark"}
    stop = %{"permissions" => %{"allow" => ["mcp__caf__stop"]}, "theme" => "light"}
    wait = %{"permissions" => %{"allow" => ["Bash(ci-wait *)"], "deny" => ["WebFetch"]}}

    for {kind, own, other} <- [{:main, stop, :delegate}, {:delegate, wait, :main}] do
      data = %{settings: shared, by_kind: %{kind => own}}
      {:ok, account} = Accounts.prepare(accounts, "work", data)
      file = fn kind -> JSON.decode!(File.read!(account.settings[role(kind)])) end
      rules = Enum.uniq(["Read"] ++ own["permissions"]["allow"] ++ Accounts.allowed_tools())

      assert %{"permissions" => %{"allow" => ^rules}, "autoContinueAtUsageLimit" => true} =
               file.(kind)

      assert file.(kind)["theme"] == Map.get(own, "theme", "dark")
      assert file.(kind)["permissions"]["deny"] == own["permissions"]["deny"]

      assert %{
               "permissions" => %{"allow" => ["Read", "Artifact", "mcp__caf__screen"]},
               "theme" => "dark"
             } =
               file.(other)

      refute Map.has_key?(file.(other)["permissions"], "deny")
      assert file.(:main)["remoteControlAtStartup"] == true
      assert file.(:delegate)["remoteControlAtStartup"] == false

      # An agent's own file builds on its kind's file, so the kind's rule reaches it.
      assert {:ok, path, _} = Accounts.overlay(account, role(kind), "a-1", %{})
      assert JSON.decode!(File.read!(path))["permissions"]["allow"] == rules
    end

    # A shared key set to nil for delegates is dropped from their file alone.
    off = %{settings: shared, by_kind: %{delegate: %{"theme" => nil}}}
    {:ok, account} = Accounts.prepare(accounts, "work", off)
    refute Map.has_key?(JSON.decode!(File.read!(account.settings.delegate)), "theme")
    assert JSON.decode!(File.read!(account.settings.parent))["theme"] == "dark"

    for bad <- [%{interactive: %{}}, %{main: []}, []] do
      assert Accounts.prepare(accounts, "work", %{by_kind: bad}) ==
               {:refused, {:bad, :by_kind}}
    end
  end

  # F-446: without kind settings the files are byte for byte what `prepare/3` wrote before
  # them (these texts were written by the module as it stood on main at c1fe118, with F-447's rule).
  test "a prepare with no kind settings writes the same bytes as before them" do
    home = Path.join(TestHost.test_dir(), "bytes-#{System.unique_integer([:positive])}")
    {:ok, accounts} = Accounts.new(home, ["work"])
    settings = %{"autoCompactWindow" => 300_000, "permissions" => %{"deny" => ["WebFetch"]}}

    file = fn remote ->
      ~s({"autoCompactWindow":300000,"autoContinueAtUsageLimit":true,) <>
        ~s("permissions":{"allow":["Artifact","mcp__caf__screen"],"deny":["WebFetch"]},) <>
        ~s("remoteControlAtStartup":#{remote},"skillOverrides":{"auto-mode-setup":"off"}})
    end

    for kinds <- [nil, %{}, %{main: %{}, delegate: %{}}] do
      data = if kinds, do: %{settings: settings, by_kind: kinds}, else: %{settings: settings}
      {:ok, account} = Accounts.prepare(accounts, "work", data)
      assert File.read!(account.settings.parent) == file.(true)
      assert File.read!(account.settings.delegate) == file.(false)
      assert File.read!(account.mcp_config) == ~s({"mcpServers":{}})
    end
  end

  defp role(:main), do: :parent
  defp role(:delegate), do: :delegate

  test "an overlay's hooks add to the account's per event; they never replace them" do
    home = Path.join(TestHost.test_dir(), "overlay-#{System.unique_integer([:positive])}")
    {:ok, accounts} = Accounts.new(home, ["work"])
    stop = %{"hooks" => [%{"type" => "command", "command" => "own-stop"}]}
    intake = %{port: 4790, secret: "s3"}

    {:ok, account} =
      Accounts.prepare(accounts, "work", %{hooks: %{"Stop" => [stop]}, intake: intake})

    base = JSON.decode!(File.read!(account.settings.parent))["hooks"]
    waiter = %{"hooks" => [%{"type" => "command", "command" => "waiter", "asyncRewake" => true}]}

    assert {:ok, path, _} =
             Accounts.overlay(account, :parent, "main", %{"hooks" => %{"Stop" => [waiter]}})

    hooks = JSON.decode!(File.read!(path))["hooks"]
    # The account's own Stop and Intake's, then the overlay's; every other event as it was.
    assert hooks["Stop"] == base["Stop"] ++ [waiter]
    assert [^stop, %{"hooks" => [%{"type" => "http"}]}, ^waiter] = hooks["Stop"]
    assert Map.delete(hooks, "Stop") == Map.delete(base, "Stop")
  end
end
