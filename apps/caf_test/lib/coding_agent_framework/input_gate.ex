defmodule CodingAgentFramework.InputGate do
  @moduledoc """
  Holds back the write of a `Shell.run/4`'s `:input`, so a test forces what comes before it.

  It stands where the reaper does. `Shell` hands the program's group to its reaper after the
  program's start and before that write, in the caller itself. The gate runs the test's function
  there, and `Shell` goes on when it returns.

      wait = fn -> {:ok, _} = await(fn -> File.read(closed) end) end
      Shell.run(host, sh, args, timeout: ms, input: "x", reaper: {:via, InputGate, wait})
  """

  @doc false
  def send(wait, {:"$gen_cast", {:hold, _pgid, _owner}}), do: wait.()
  def send(_wait, {:"$gen_cast", {:drop, _pgid}}), do: :ok
end
