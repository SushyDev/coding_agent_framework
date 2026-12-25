defmodule CodingAgentFramework.Mover.Background do
  @moduledoc """
  The background commands that hold a move, from two reads (F-888): the process groups below the
  session's process, read now, and the rows of its background commands
  (`CodingAgentFramework.Backgrounds.running/3`). Pure.

  The groups say what still runs. The rows say what each one is: its `task`, which
  `stop_background` and `TaskStop` take, and its `owner`, the subagent that started it (nil for
  the session). `only_waits` and `looks_like` are the row's too.
  """

  # As long as a group's command line (`StuckBackgrounds.Groups`).
  @command 120

  @doc """
  The blockers as a move's row keeps them, oldest pid first.

  - A group with a row takes the row's words. One with none, such as a command that started before
    its record, keeps its own command line and has no `task`.
  - Left out: the framework's waiter hook, and a group below a command that has a row. A
    command's runner puts its work in groups of its own.
  - A row whose process is not known has `no_pid`, the reason. It is named while a group with no
    row runs, which may be its own, or while `shell?`: Claude Code says that a command runs, and no
    group does.
  - A row whose process has no group below the session is left out: it has ended, or it outlived
    an earlier process of the session and holds nothing.

  Where the groups were not read, every row is named, with `unread`, the reason. With no rows read,
  the groups alone are named.

      iex> alias CodingAgentFramework.Mover.Background
      iex> group = %{pid: 9, command: "bash -c mix", started_at: 5, above: [], waiter: false}
      iex> row = %{pid: 9, task: "b1", owner: "a3f", command: "mix test", started_at: 5,
      ...>   only_waits: false, looks_like: nil, unread: nil}
      iex> Background.blockers({:ok, [group, %{group | pid: 12, above: [9]}]}, {:ok, [row]}, "", false)
      [%{"kind" => "background", "pid" => 9, "command" => "mix test", "started_at" => 5,
        "task" => "b1", "owner" => "a3f", "only_waits" => false, "looks_like" => nil}]
  """
  @spec blockers(term, term, String.t(), boolean) :: [map]
  def blockers(groups, rows, unread, shell?) do
    rows = with {:ok, rows} <- rows, do: rows, else: (_not_read -> [])
    known = for %{pid: pid} = row when pid != nil <- rows, into: %{}, do: {pid, row}

    case groups do
      {:ok, groups} ->
        left = Enum.reject(groups, &(&1.waiter or Enum.any?(&1.above, fn p -> known[p] end)))
        named = for g <- left, do: if(known[g.pid], do: row(known[g.pid]), else: group(g))
        unnamed? = Enum.any?(left, &(known[&1.pid] == nil)) or (shell? and left == [])
        named ++ for(%{pid: nil} = row <- rows, unnamed?, do: row(row))

      _not_read ->
        for row <- rows, do: Map.put(row(row), "unread", unread)
    end
  end

  defp group(g) do
    %{
      "kind" => "background",
      "pid" => g.pid,
      "command" => g.command,
      "started_at" => g.started_at
    }
  end

  defp row(row) do
    blocker = %{
      "kind" => "background",
      "command" => String.slice(row.command || "", 0, @command),
      "started_at" => row.started_at,
      "task" => row.task,
      "owner" => row.owner,
      "only_waits" => row.only_waits,
      "looks_like" => row.looks_like
    }

    if row.pid,
      do: Map.put(blocker, "pid", row.pid),
      else: Map.put(blocker, "no_pid", row.unread)
  end
end
