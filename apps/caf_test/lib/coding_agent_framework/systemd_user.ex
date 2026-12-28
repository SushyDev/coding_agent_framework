defmodule CodingAgentFramework.SystemdUser do
  @moduledoc """
  Test aids for the host's own user systemd (F-274): its `systemd-run`, `systemctl` and
  `busctl`, and whether it starts a scope here. Each program is found as the example's config file finds it:
  from `CAF_SYSTEMD_RUN`, `CAF_SYSTEMCTL` or `CAF_BUSCTL` when that names an absolute path, else on the host's
  `PATH`, each on its own, since devenv brings neither and a host may keep them apart.

  A test VM's environment may lack `XDG_RUNTIME_DIR`, which `systemd-run --user` finds the user
  bus by, so each run names it: the VM's own when it has one, else `/run/user/<uid>`.

      {:ok, systemd} = SystemdUser.find()
      SystemdUser.run(systemd, systemd.ctl, ["--user", "stop", "caf-test-app-1"])
  """

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Programs, Shell}

  @enforce_keys [:run, :ctl, :bus, :runtime]
  defstruct [:run, :ctl, :bus, :runtime]

  @doc """
  This host's `systemd-run`, `systemctl` and `busctl`, and the runtime directory. Answers `{:ok, systemd}`
  or the refusal of the search.
  """
  def find do
    with :linux <- Programs.local_os(),
         {:ok, run} <- program(:systemd_run, "CAF_SYSTEMD_RUN"),
         {:ok, ctl} <- program(:systemctl, "CAF_SYSTEMCTL"),
         {:ok, bus} <- program(:busctl, "CAF_BUSCTL"),
         {:ok, runtime} <- runtime() do
      {:ok, %__MODULE__{run: run, ctl: ctl, bus: bus, runtime: runtime}}
    else
      os when is_atom(os) -> {:refused, {:os, os}}
      other -> other
    end
  end

  @doc "Runs `program` with `args` and the user bus's runtime directory, as `Shell.run/4` answers."
  def run(%__MODULE__{runtime: runtime}, program, args),
    do:
      Shell.run(host(), program!(:env), ["XDG_RUNTIME_DIR=" <> runtime, program | args],
        timeout: scaled(10_000)
      )

  @doc """
  The tags a `test_helper.exs` excludes: none when this host's user systemd starts a scope
  (`systemd-run --user --scope` runs `true` and exits 0), else `[:systemd_user]`. A skip prints
  its reason, so a host that should run these tests and does not is seen in the log.
  """
  def excludes do
    with {:ok, systemd} <- find(),
         {:ok, %{status: 0}} <-
           run(systemd, systemd.run, ["--user", "--scope", "--collect", "--quiet", program!(true)]) do
      []
    else
      reason ->
        IO.puts("excluded :systemd_user, no user systemd starts a scope here: #{inspect(reason)}")
        [:systemd_user]
    end
  end

  defp program(name, var) do
    case System.get_env(var) do
      "/" <> _ = path ->
        {:ok, path}

      _ ->
        with {:ok, programs} <- Programs.find(host(), [name]), do: Programs.fetch(programs, name)
    end
  end

  defp runtime do
    case System.get_env("XDG_RUNTIME_DIR") do
      "/" <> _ = dir ->
        {:ok, dir}

      _ ->
        case Shell.run(host(), program!(:id), ["-u"], timeout: scaled(5_000)) do
          {:ok, %{status: 0, output: uid}} -> {:ok, "/run/user/" <> String.trim(uid)}
          other -> {:refused, {:uid, other}}
        end
    end
  end
end
