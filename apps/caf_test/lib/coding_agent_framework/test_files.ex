defmodule CodingAgentFramework.TestFiles do
  @moduledoc """
  Where a test VM keeps its files: in memory on Linux, else on the disk (F-990). A store waits for
  the disk at each commit, and in memory that wait is nothing.

  `TestHost.start_vm/0` asks `choose/1` once, before the suite, and `TestHost.vm_dir/0` keeps to
  the answer until the suite ends.
  """

  alias CodingAgentFramework.TestHost

  # Where Linux keeps files in memory.
  @memory "/dev/shm"
  # The least bytes free there for a VM to start in memory.
  @room 4 * 1024 * 1024 * 1024

  @doc "The place in memory, `/dev/shm`."
  def memory, do: @memory

  @doc """
  Where a VM that starts now keeps its files: `{:memory, dir}`, or `{:disk, why}`:

    * `:asked`: `CAF_TEST_FILES` is `disk`, to measure the one against the other. Any other value
      raises.
    * `:kept`: `CAF_KEEP_SESSIONS` is set. A later VM's `sweep/2` would remove what was kept in
      memory.
    * `:no_memory`: `memory?/2` does not hold, as on macOS.
    * `{:little_room, free}`: fewer than `room` bytes are free. A place that gets full in the middle
      of a run would read as a red test.

  The options `env`, `dir`, `mounts` and `room` replace what it reads on the host.

      iex> CodingAgentFramework.TestFiles.choose(env: %{"CAF_TEST_FILES" => "disk"})
      {:disk, :asked}
  """
  def choose(opts \\ []) do
    env = Keyword.get_lazy(opts, :env, &System.get_env/0)
    dir = Keyword.get(opts, :dir, @memory)
    files = Map.get(env, "CAF_TEST_FILES", "")

    cond do
      files not in ["", "disk"] ->
        raise ArgumentError, "CAF_TEST_FILES is #{inspect(files)}; the one value it takes is disk"

      files == "disk" ->
        {:disk, :asked}

      Map.get(env, "CAF_KEEP_SESSIONS", "") != "" ->
        {:disk, :kept}

      not memory?(dir, Keyword.get_lazy(opts, :mounts, &mounts/0)) ->
        {:disk, :no_memory}

      true ->
        free = free(dir)

        if free < Keyword.get(opts, :room, @room),
          do: {:disk, {:little_room, free}},
          else: {:memory, dir}
    end
  end

  @doc """
  Whether this user can keep files and run scripts in memory at `dir`: `mounts`, the text of
  `/proc/self/mounts`, has a `tmpfs` mounted there without `noexec`, and the directory can be
  written to. macOS has no such text, so there it does not hold.

      iex> CodingAgentFramework.TestFiles.memory?("/dev/shm", "tmpfs /dev/shm tmpfs rw,noexec 0 0")
      false
  """
  def memory?(dir \\ @memory, mounts \\ mounts()) do
    lines = for line <- String.split(mounts, "\n"), do: String.split(line)

    # A later mount at one place hides the earlier one.
    with [_, _, "tmpfs", options | _] <-
           lines |> Enum.filter(&(Enum.at(&1, 1) == dir)) |> List.last(),
         false <- "noexec" in String.split(options, ","),
         {:ok, %File.Stat{type: :directory, access: :read_write}} <- File.stat(dir) do
      true
    else
      _ -> false
    end
  end

  defp mounts do
    case File.read("/proc/self/mounts") do
      {:ok, text} -> text
      {:error, _} -> ""
    end
  end

  # The bytes a user may still write on the file system of `dir`.
  defp free(dir) do
    {out, 0} = System.cmd(TestHost.program!(:stat), ["-f", "-c", "%a %S", dir])
    [blocks, size] = out |> String.split() |> Enum.map(&String.to_integer/1)
    blocks * size
  end

  @doc """
  Removes from `root` this user's directories `caf-<pid>` whose process is gone, and answers their
  names. A killed VM left them, and in memory they take room until the host restarts.

  It looks at `root`'s direct children alone, and a link is neither followed nor removed. A pid
  that lives again as another program keeps its directory. Several VMs may sweep one `root` at
  once: what another removed first is no failure. Linux only, since it reads `/proc`.

      sweep("/dev/shm") #=> ["caf-4711"]
  """
  def sweep(root, alive? \\ &File.exists?("/proc/#{&1}")) do
    %File.Stat{uid: me} = File.stat!("/proc/self")

    names =
      case File.ls(root) do
        {:ok, names} -> names
        {:error, _} -> []
      end

    for name <- names,
        [_, pid] <- [Regex.run(~r/\Acaf-([1-9][0-9]*)\z/, name)],
        path = Path.join(root, name),
        match?({:ok, %File.Stat{type: :directory, uid: ^me}}, File.lstat(path)),
        not alive?.(pid),
        # What cannot be removed stays for a later VM's sweep.
        match?({:ok, _}, File.rm_rf(path)),
        do: name
  end
end
