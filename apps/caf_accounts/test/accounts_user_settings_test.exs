defmodule CodingAgentFramework.AccountsUserSettingsTest do
  # F-447: each account's own `settings.json` is the one file a running session reads again,
  # so a prepare adds the managed rules to it, keeps the rest, and never removes a rule.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestLog

  alias CodingAgentFramework.{Accounts, TestHost}

  setup do
    home = Path.join(TestHost.test_dir(), "user-#{System.unique_integer([:positive])}")
    {:ok, accounts} = Accounts.new(home, ["work", "spare"])
    {:ok, accounts: accounts}
  end

  defp user_path(accounts, name) do
    {:ok, dir} = Accounts.config_dir(accounts, name)
    Path.join(dir, "settings.json")
  end

  defp write!(path, settings) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, JSON.encode!(settings))
    File.chmod!(path, 0o600)
  end

  test "a prepare adds the framework's allow rules and keeps every other key and rule", ctx do
    path = user_path(ctx.accounts, "work")
    own = %{"allow" => ["Bash(ls)", "Artifact"], "deny" => ["WebFetch"], "defaultMode" => "auto"}
    write!(path, %{"permissions" => own, "theme" => "dark", "model" => "opus"})

    assert {:ok, _} = Accounts.prepare(ctx.accounts, "work", %{})

    assert JSON.decode!(File.read!(path)) == %{
             "permissions" => %{own | "allow" => ["Bash(ls)", "Artifact", "mcp__caf__screen"]},
             "theme" => "dark",
             "model" => "opus"
           }

    assert Bitwise.band(File.stat!(path).mode, 0o777) == 0o600
    refute File.exists?(path <> ".framework.tmp")

    # A second start finds every entry there and writes nothing: the same file, unrenamed.
    %{inode: inode, mtime: mtime} = File.stat!(path, time: :posix)
    bytes = File.read!(path)
    assert {:ok, _} = Accounts.prepare(ctx.accounts, "work", %{})
    assert %{inode: ^inode, mtime: ^mtime} = File.stat!(path, time: :posix)
    assert File.read!(path) == bytes
  end

  test "two accounts end with the same managed rules and keep their own extras", ctx do
    work = user_path(ctx.accounts, "work")
    spare = user_path(ctx.accounts, "spare")
    hand = %{"allow" => ["Artifact", "Bash(make)"], "ask" => ["Bash(rm *)"]}
    write!(work, %{"permissions" => hand, "theme" => "light"})

    shared = %{
      "permissions" => %{"allow" => ["Read"], "deny" => ["WebFetch"], "ask" => ["Bash(git push)"]}
    }

    # A main-only rule stays in the kind's settings: it never reaches the user settings.
    data = %{settings: shared, by_kind: %{main: %{"permissions" => %{"allow" => ["Stop"]}}}}

    for name <- ["work", "spare"],
        do: assert({:ok, _} = Accounts.prepare(ctx.accounts, name, data))

    assert JSON.decode!(File.read!(work)) == %{
             "permissions" => %{
               "allow" => ["Artifact", "Bash(make)", "Read", "mcp__caf__screen"],
               "ask" => ["Bash(rm *)", "Bash(git push)"],
               "deny" => ["WebFetch"]
             },
             "theme" => "light"
           }

    # A missing file is made with only the managed rules.
    assert JSON.decode!(File.read!(spare)) == %{
             "permissions" => %{
               "allow" => ["Read", "Artifact", "mcp__caf__screen"],
               "ask" => ["Bash(git push)"],
               "deny" => ["WebFetch"]
             }
           }

    # A rule dropped from the config stays: the merge never removes one.
    assert {:ok, _} = Accounts.prepare(ctx.accounts, "spare", %{})
    assert JSON.decode!(File.read!(spare))["permissions"]["deny"] == ["WebFetch"]
  end

  test "a user settings file that is not a JSON object is left as it is, and named", ctx do
    path = user_path(ctx.accounts, "work")
    File.mkdir_p!(Path.dirname(path))

    for text <- ["[1]", ~s({"token": "s3cret"), ~s({"permissions":{"allow":"Read"}})] do
      File.write!(path, text)
      log = capture_log(fn -> assert {:ok, _} = Accounts.prepare(ctx.accounts, "work", %{}) end)
      assert log =~ "work: {:not_settings, #{inspect(path)}}"
      refute log =~ "s3cret"
      assert File.read!(path) == text
    end
  end

  test "a linked user settings file is never replaced: it is skipped and logged", ctx do
    path = user_path(ctx.accounts, "work")
    target = Path.join(Path.dirname(Path.dirname(path)), "shared-settings.json")
    write!(target, %{"theme" => "dark"})
    File.mkdir_p!(Path.dirname(path))
    File.ln_s!(target, path)

    log = capture_log(fn -> assert {:ok, _} = Accounts.prepare(ctx.accounts, "work", %{}) end)

    assert log =~ "{:symlink, #{inspect(path)}}"
    assert {:ok, %{type: :symlink}} = File.lstat(path)
    assert JSON.decode!(File.read!(target)) == %{"theme" => "dark"}
  end
end
