defmodule CodingAgentFramework.Deploy.Service do
  @moduledoc """
  What a node must hold to run in its host's service (F-891, unit 6a): that a stop of the service ends
  none of its agents.

  The service is `caf-node.service` of the user's systemd (`nix/host/module/node.nix`). At its end systemd
  kills all that is left in it. An agent is held with a `systemd-run --user --scope` of its own when the
  node's config has `scope: :systemd_user`, and a scope that cannot be made refuses that agent's start
  (`CodingAgentFramework.Holder`). With `scope: :none` the agent would run in the service and end with
  it, so a node with that config is refused there.
  """

  @unit "caf-node.service"

  @doc """
  Whether a node with this `scope` may start: `:ok`, or `{:refused, {:bad, :scope, {:in_service, unit}}}`
  when this process runs in the node's service and its agents would too. `file` says which service that
  is, as Linux tells it. A host without that file, a Mac, has no such service.

      iex> alias CodingAgentFramework.Deploy.Service
      iex> Service.agents_leave(:systemd_user)
      :ok
      iex> Service.agents_leave(:none, "/nonexistent")
      :ok
  """
  @spec agents_leave(atom, Path.t()) ::
          :ok | {:refused, {:bad, :scope, {:in_service, String.t()}}}
  def agents_leave(scope, file \\ "/proc/self/cgroup")
  def agents_leave(:systemd_user, _file), do: :ok

  def agents_leave(:none, file) do
    with {:ok, text} <- File.read(file),
         true <- @unit in String.split(text, ["/", "\n"]) do
      {:refused, {:bad, :scope, {:in_service, @unit}}}
    else
      _ -> :ok
    end
  end
end
