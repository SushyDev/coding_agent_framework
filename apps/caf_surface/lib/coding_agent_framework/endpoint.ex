defmodule CodingAgentFramework.Endpoint do
  @moduledoc """
  The intake's port, as the tree serves it on 127.0.0.1: `POST /runs` goes to
  `CodingAgentFramework.Runs.Plug` (a heavy command's wrapper asking for its lease, F-171),
  and everything else to `CodingAgentFramework.Intake.Plug` (the hooks). Options: `intake:`
  and `secret:`, as `Intake.Plug` takes them, and `runs:`, `Runs.Plug`'s own but the secret.
  The tree gives `secret:` as `Intake.Secrets.checker/2` makes it, so both plugs judge a post
  by the same secrets and the same clock (F-878). `refused:` is `Intake.Plug`'s, or nil: a run's
  post names no account. A node gives `node_runs:` in place of `runs:`, the options of
  `CodingAgentFramework.Runs.NodePlug` but the secret (F-891).

      iex> opts = CodingAgentFramework.Endpoint.init(intake: self(), secret: "s3",
      ...>   runs: [scheduler: fn -> nil end, units: fn _, _, _ -> {:ok, %{}} end])
      iex> Plug.Test.conn(:get, "/runs") |> CodingAgentFramework.Endpoint.call(opts) |> Map.get(:status)
      405
  """

  @behaviour Plug

  alias CodingAgentFramework.{Intake, Runs}

  @impl true
  def init(opts) do
    secret = Keyword.fetch!(opts, :secret)

    {runs, own} =
      if own = opts[:node_runs],
        do: {Runs.NodePlug, own},
        else: {Runs.Plug, Keyword.fetch!(opts, :runs)}

    %{
      intake: Intake.Plug.init([secret: secret] ++ Keyword.take(opts, [:intake, :refused])),
      runs: {runs, runs.init(own ++ [secret: secret])}
    }
  end

  @impl true
  def call(%Plug.Conn{path_info: ["runs"]} = conn, %{runs: {runs, opts}}),
    do: runs.call(conn, opts)

  def call(conn, opts), do: Intake.Plug.call(conn, opts.intake)
end
