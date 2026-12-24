defmodule CodingAgentFramework.IntakeReplaceSecretTest do
  # F-878, `model/tla/HookSecret.tla`'s Link and Swap: each is asked again after a stop at each of
  # its file steps, and the next start serves by what the stop left on disk.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Intake
  alias CodingAgentFramework.Intake.Secrets

  @until ~U[2027-01-02 00:00:00Z]
  @before ~U[2027-01-01 00:00:00Z]
  @old "former-secret-1"

  setup do
    dir = test_dir()
    path = file!(dir, "intake.secret", @old)
    {:ok, dir: dir, path: path, kept: Path.join(dir, "intake.secret.previous")}
  end

  describe "keep_previous" do
    test "gives the secret a second name of mode 0600, and says so again", c do
      for _ <- 1..2 do
        assert Intake.keep_previous(c.path, c.kept) == {:ok, :kept}
        assert File.read!(c.kept) == @old
        assert File.read!(c.path) == @old
        assert {mode(c.kept), mode(c.path)} == {0o600, 0o600}
      end
    end

    test "stopped after each file step, is asked again", c do
      for step <- [:linked, :synced] do
        File.rm(c.kept)
        stopped(step, &Intake.keep_previous(c.path, c.kept, step: &1))
        # The link is there, not declared or declared: the one secret serves.
        assert {File.read!(c.path), File.read!(c.kept)} == {@old, @old}
        assert serves(c, nil) == {@old, %{@old => {:ok, :current}}}
        assert serves(c, @before) == {@old, %{@old => {:ok, :current}}}
        assert Intake.keep_previous(c.path, c.kept) == {:ok, :kept}
      end
    end

    test "refuses what it cannot keep, by its path, and changes nothing", c do
      {:ok, other} = {:ok, file!(c.dir, "other", "another-secret-1")}
      link = Path.join(c.dir, "link")
      File.ln_s!(c.path, link)
      gone = Path.join(c.dir, "gone")
      open = file!(c.dir, "open", "open-secret-1", 0o640)
      bad = file!(c.dir, "bad", "bad secret-1")
      # The same place under another spelling.
      File.ln_s!(c.dir, Path.join(c.dir, "again"))
      twin = Path.join([c.dir, "again", "intake.secret"])
      far = Path.join([c.dir, "none", "kept"])

      for {from, to, why} <- [
            {c.path, other, {:previous_exists, other}},
            {c.path, link, {:not_a_file, link}},
            {c.path, c.path, {:same_file, c.path}},
            {c.path, twin, {:same_file, twin}},
            {c.path, far, {:secret, far, :enoent}},
            {link, c.kept, {:not_a_file, link}},
            {gone, c.kept, {:secret, gone, :enoent}},
            {open, c.kept, {:secret_readable, open}},
            {bad, c.kept, {:bad_secret, bad}}
          ] do
        before = files(c.dir)
        assert Intake.keep_previous(from, to) == {:refused, why}
        refute_secret(inspect(why))
        assert files(c.dir) == before
      end
    end
  end

  describe "replace_secret" do
    setup c do
      {:ok, :kept} = Intake.keep_previous(c.path, c.kept)
      :ok
    end

    test "puts a new secret in place, keeps the old one, and never does it twice", c do
      assert replace(c) == {:ok, :replaced}
      new = File.read!(c.path)
      assert new != @old
      assert File.read!(c.kept) == @old
      assert {mode(c.kept), mode(c.path)} == {0o600, 0o600}
      assert files(c.dir) |> Map.keys() |> Enum.sort() == [c.path, c.kept]
      assert serves(c, @before) == {new, %{new => {:ok, :current}, @old => {:ok, :previous}}}

      assert replace(c) == {:refused, {:secrets_differ, c.kept}}
      assert File.read!(c.path) == new
    end

    test "stopped once the new file is written, leaves the old secret in place", c do
      stopped(:written, &replace(c, step: &1))
      # The new secret is whole in a file of its own, which nothing reads.
      assert [{left, new}] = c.dir |> files() |> Map.drop([c.path, c.kept]) |> Map.to_list()
      assert mode(left) == 0o600
      assert new =~ ~r/\A[A-Za-z0-9_-]{32}\z/
      assert {File.read!(c.path), File.read!(c.kept)} == {@old, @old}
      assert serves(c, @before) == {@old, %{@old => {:ok, :current}, new => :refused}}

      assert replace(c) == {:ok, :replaced}
      refute File.read!(c.path) in [@old, new]
      assert File.read!(c.kept) == @old
    end

    test "stopped once the new file is renamed, is done", c do
      for step <- [:renamed, :synced] do
        File.rm!(c.path)
        File.ln!(c.kept, c.path)
        stopped(step, &replace(c, step: &1))
        new = File.read!(c.path)
        assert new != @old
        assert mode(c.path) == 0o600
        assert files(c.dir) == %{c.path => new, c.kept => @old}
        assert serves(c, @before) == {new, %{new => {:ok, :current}, @old => {:ok, :previous}}}

        # Asked again it changes nothing, and names no secret.
        assert {:refused, {:secrets_differ, _} = why} = replace(c)
        assert why == {:secrets_differ, c.kept}
        assert files(c.dir) == %{c.path => new, c.kept => @old}
      end
    end

    test "refuses past the end, or with files it cannot take, and changes nothing", c do
      refused = fn why, opts ->
        before = files(c.dir)
        assert replace(c, opts) == {:refused, why}
        refute_secret(inspect(why))
        assert files(c.dir) == before
      end

      refused.({:previous_ended, @until}, clock: fn -> @until end)
      File.chmod!(c.path, 0o644)
      refused.({:secret_readable, c.path}, [])
      File.chmod!(c.path, 0o600)
      File.rm!(c.kept)
      refused.({:secret, c.kept, :enoent}, [])
      # A symbolic link would follow the new secret, and the old one would be lost.
      File.ln_s!(c.path, c.kept)
      refused.({:not_a_file, c.kept}, [])
      File.rm!(c.kept)
      file!(c.dir, "intake.secret.previous", "two secret-1")
      refused.({:bad_secret, c.kept}, [])
    end

    test "that cannot write leaves both files and no other", c do
      File.chmod!(c.dir, 0o500)
      on_exit(fn -> File.chmod(c.dir, 0o700) end)
      before = files(c.dir)
      assert replace(c) == {:refused, {:secret, c.path, :eacces}}
      assert files(c.dir) == before
    end
  end

  defp replace(c, opts \\ []) do
    opts = Keyword.put_new(opts, :clock, fn -> @before end)
    Intake.replace_secret(c.path, %{file: c.kept, until: @until}, opts)
  end

  # Runs `ask` in a process killed right after its file step `at`, as a crash would.
  defp stopped(at, ask) do
    step = fn
      ^at -> Process.exit(self(), :kill)
      _ -> :ok
    end

    {pid, ref} = spawn_monitor(fn -> ask.(step) end)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, scaled(5_000)
  end

  # What the next start serves with: its current secret, and its answer for each secret on disk.
  # `now` nil is a config that declares no previous one.
  defp serves(c, now) do
    clock = fn -> now || @before end
    previous = if now, do: %{file: c.kept, until: @until}
    {:ok, secrets} = Intake.secrets(c.path, previous, clock)

    answers =
      for {_file, text} <- files(c.dir),
          into: %{},
          do: {text, Secrets.check(secrets, text, clock)}

    {Secrets.current(secrets), answers}
  end

  defp files(dir) do
    for path <- Path.wildcard(Path.join(dir, "*")), File.regular?(path), into: %{} do
      {path, File.read!(path)}
    end
  end

  defp file!(dir, name, text, mode \\ 0o600) do
    path = Path.join(dir, name)
    File.write!(path, text)
    File.chmod!(path, mode)
    path
  end

  defp mode(path), do: Bitwise.band(File.stat!(path).mode, 0o777)

  defp refute_secret(text), do: refute(text =~ "secret-1", "a secret is shown")
end
