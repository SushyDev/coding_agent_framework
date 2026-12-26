# Loaded first by each app's test VM that `CodingAgentFramework.SideBySide` starts (F-916), with
# `elixir -r`, before Mix runs. It ends the VM when the command can no longer end it: at TERM,
# which the command sends to the VM's group, and at the end of stdin, a pipe only the command
# holds, so a KILL of the command ends every VM too. Either way the VM first runs its own cleanup,
# `TestHost.end_vm/0` when the app's tests loaded it, which ends what the VM started outside its
# group (tmux, dtach, sshd, PostgreSQL), and halts after `CAF_TEST_STOP_MS` whatever happens.
defmodule CodingAgentFramework.SideBySide.Watch do
  @moduledoc false
  @behaviour :gen_event

  def start do
    :ok = :gen_event.swap_handler(:erl_signal_server, {:erl_signal_handler, []}, {__MODULE__, []})
    # The VM's own CPU time, for the measurement that chooses how many VMs run at once. Its
    # line starts with `caf.test:`, so no reader of results counts it.
    System.at_exit(fn _ ->
      IO.puts("caf.test: vm cpu #{elem(:erlang.statistics(:runtime), 0)} ms")
    end)

    spawn(fn -> read_stdin() end)
    :ok
  end

  defp read_stdin do
    case IO.read(:stdio, :line) do
      data when is_binary(data) -> read_stdin()
      _eof_or_error -> stop()
    end
  end

  def stop do
    spawn(fn ->
      bound = String.to_integer(System.get_env("CAF_TEST_STOP_MS", "30000"))
      {:ok, _} = :timer.apply_after(bound, :erlang, :halt, [143])
      host = CodingAgentFramework.TestHost

      if Code.ensure_loaded?(host) and function_exported?(host, :end_vm, 0),
        do: apply(host, :end_vm, [])

      :erlang.halt(143)
    end)
  end

  @impl :gen_event
  def init(_), do: {:ok, nil}

  @impl :gen_event
  def handle_event(:sigterm, state) do
    stop()
    {:ok, state}
  end

  def handle_event(_signal, state), do: {:ok, state}

  @impl :gen_event
  def handle_call(_request, state), do: {:ok, :ok, state}
end

CodingAgentFramework.SideBySide.Watch.start()
