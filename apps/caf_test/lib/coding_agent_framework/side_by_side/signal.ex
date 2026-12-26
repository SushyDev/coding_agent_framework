defmodule CodingAgentFramework.SideBySide.Signal do
  @moduledoc """
  Turns the command's TERM into a `:stop` message to its loop (F-916), in place of the VM's
  default, which stops the VM at once and would leave the apps' VMs to their own end of stdin.
  Only `mix caf.test`, a VM of its own, installs it; a test VM never does.
  """
  @behaviour :gen_event

  @doc "Sends `:stop` to `pid` at the VM's TERM."
  @spec forward(pid) :: :ok
  def forward(pid) do
    :ok =
      :gen_event.swap_handler(:erl_signal_server, {:erl_signal_handler, []}, {__MODULE__, pid})

    # The root's alias leaves TERM to the OS's default during its compile. Swapped first, a TERM
    # between the two still ends the VM, and never stops it with exit 0.
    :ok = :os.set_signal(:sigterm, :handle)
  end

  @impl :gen_event
  def init(pid) when is_pid(pid), do: {:ok, pid}
  def init({pid, _swapped}) when is_pid(pid), do: {:ok, pid}

  @impl :gen_event
  def handle_event(:sigterm, pid) do
    send(pid, :stop)
    {:ok, pid}
  end

  def handle_event(_signal, pid), do: {:ok, pid}

  @impl :gen_event
  def handle_call(_request, pid), do: {:ok, :ok, pid}
end
