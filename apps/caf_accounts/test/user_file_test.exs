defmodule CodingAgentFramework.Accounts.UserFileTest do
  # F-895: `settings.json` has a second writer and no shared lock, so a change between the read
  # and the rename must be seen (`LiveSettings.tla`'s Check, and its break BlindRename).
  use ExUnit.Case, async: true

  alias CodingAgentFramework.Accounts.UserFile
  alias CodingAgentFramework.TestHost

  doctest UserFile

  setup do
    dir = Path.join(TestHost.test_dir(), "file-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    {:ok, dir: dir, path: Path.join(dir, "settings.json")}
  end

  defp write!(path, settings), do: File.write!(path, JSON.encode!(settings))
  defp read!(path), do: JSON.decode!(File.read!(path))
  defp ours(settings), do: {:ok, Map.put(settings, "ours", false)}

  # Another writer, who writes just before the reads whose numbers `at` names; the first is 1.
  defp reader(at, change) do
    count = :counters.new(1, [])

    fn path ->
      :counters.add(count, 1, 1)
      n = :counters.get(count, 1)
      if n in at, do: change.(n)
      File.read(path)
    end
  end

  test "a change between the read and the rename is seen, and nothing of it is lost", ctx do
    write!(ctx.path, %{"theme" => "dark"})
    read = reader([2], fn _ -> write!(ctx.path, %{"theme" => "light", "model" => "opus"}) end)

    assert {:ok, :written} = UserFile.update(ctx.path, &ours/1, read: read)
    assert read!(ctx.path) == %{"theme" => "light", "model" => "opus", "ours" => false}
    assert File.ls!(ctx.dir) == ["settings.json"]
  end

  test "a file that changes at each try is busy and left as the other writer left it", ctx do
    write!(ctx.path, %{"n" => 0})
    read = reader([2, 4, 6], &write!(ctx.path, %{"n" => &1}))

    assert UserFile.update(ctx.path, &ours/1, read: read) == {:unknown, :file_busy}
    assert read!(ctx.path) == %{"n" => 6}
    assert File.ls!(ctx.dir) == ["settings.json"]
  end

  test "a file made or linked between the two reads is not replaced", ctx do
    made = fn settings ->
      if settings == %{}, do: write!(ctx.path, %{"theme" => "dark"})
      ours(settings)
    end

    assert {:ok, :written} = UserFile.update(ctx.path, made)
    assert read!(ctx.path) == %{"theme" => "dark", "ours" => false}

    target = Path.join(ctx.dir, "elsewhere.json")

    linked = fn settings ->
      File.rename!(ctx.path, target)
      File.ln_s!(target, ctx.path)
      {:ok, Map.put(settings, "ours", true)}
    end

    assert UserFile.update(ctx.path, linked) == {:skip, {:symlink, ctx.path}}
    assert read!(target) == %{"theme" => "dark", "ours" => false}
  end

  test "a file that is no JSON object is never rewritten, and the mode is kept", ctx do
    for text <- ["", "[1]", ~s({"a":)] do
      File.write!(ctx.path, text)
      assert UserFile.update(ctx.path, &ours/1) == {:refused, {:not_settings, ctx.path}}
      assert File.read!(ctx.path) == text
    end

    write!(ctx.path, %{"theme" => "dark"})
    File.chmod!(ctx.path, 0o640)
    before = File.stat!(ctx.path)
    assert {:ok, :written} = UserFile.update(ctx.path, &ours/1)

    assert %{uid: before.uid, gid: before.gid, mode: before.mode} ==
             Map.take(File.stat!(ctx.path), [:uid, :gid, :mode])
  end
end
