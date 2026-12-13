defmodule Mix.Tasks.Caf.Move.Snapshot do
  @shortdoc "Takes a snapshot of a move's trees, for a dry run that never reads them"

  @moduledoc """
  Takes a snapshot of the trees a move names (`CodingAgentFramework.HomeMove.Snapshot`), so the
  move's dry run can run on it: `mix caf.move --config FILE --snapshot DIR`. The operator's user
  runs it, with the tree running or not; it writes only under `--out`.

      mix caf.move.snapshot --config move.json --out /tmp/caf-move-snapshot

  It takes the same move as `mix caf.move` (`--config FILE`, or the same flags) and `--out DIR`,
  an absolute folder outside every tree, absent or empty. It prints the mapping from each real
  place to its place in the snapshot, and how many entries it made of each kind. The snapshot
  holds real paths: keep it outside every repository.
  """

  use Mix.Task

  alias CodingAgentFramework.HomeMove
  alias CodingAgentFramework.HomeMove.Snapshot

  @switches [
    old_home: :string,
    new_home: :string,
    tree: :keep,
    private_tree: :keep,
    rename: :keep,
    user: :string,
    group: :string,
    config: :string,
    out: :string
  ]

  @impl Mix.Task
  def run(args) do
    {opts, rest, invalid} = OptionParser.parse(args, strict: @switches)

    if rest != [] or invalid != [] or !opts[:out],
      do: Mix.raise("caf.move.snapshot: needs --out DIR, got #{inspect(rest ++ invalid)}")

    with {:ok, fields} <- Mix.Tasks.Caf.Move.fields(opts),
         {:ok, programs} <- Mix.Tasks.Caf.Move.programs(),
         {:ok, move} <- HomeMove.new(fields ++ [programs: programs]),
         {micros, {:ok, facts}} <- :timer.tc(fn -> Snapshot.take(move, opts[:out]) end) do
      Mix.shell().info("mapping (real place -> snapshot place):")

      for tree <- facts.trees do
        Mix.shell().info("  #{tree.old} -> #{tree.snap_old}")
        Mix.shell().info("  #{tree.new} -> #{tree.snap_new}")
      end

      made = facts.made |> Enum.sort() |> Enum.map_join(", ", fn {kind, n} -> "#{n} #{kind}" end)
      Mix.shell().info("made: " <> made)
      Mix.shell().info("snapshot: #{opts[:out]} (manifest.jsonl, snapshot.json)")
      Mix.shell().info("took #{div(micros, 1000)} ms")
    else
      other -> Mix.raise("caf.move.snapshot: #{inspect(other)}")
    end
  end
end
