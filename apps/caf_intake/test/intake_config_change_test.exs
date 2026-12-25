defmodule CodingAgentFramework.IntakeConfigChangeTest do
  @moduledoc """
  `ConfigChange` (F-384): every account's settings post it, its post is a row like any
  record-only hook's, and `Table.config_changes/6` reads a session's posts since a time,
  bounded. The stand-in's own post, from a real watch of its local settings, is
  `RefusalsAllowTest`'s.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.IntakeSetup

  alias CodingAgentFramework.Intake
  alias CodingAgentFramework.Intake.Table

  setup {CodingAgentFramework.IntakeSetup, :intake}

  defp change(session, file),
    do:
      JSON.encode!(%{
        "hook_event_name" => "ConfigChange",
        "session_id" => session,
        "transcript_path" => "",
        "cwd" => "/w",
        "permission_mode" => "default",
        "source" => "local_settings",
        "file_path" => file
      })

  test "every account's settings post ConfigChange, as a hook that waits on nothing" do
    [%{"hooks" => [hook]}] = Intake.hooks(4790, "work", "s3")["ConfigChange"]

    assert %{"type" => "http", "url" => "http://127.0.0.1:4790/hooks/work", "timeout" => 10} =
             hook
  end

  # F-884, Compaction.tla's Break_Compaction_Hooks and Break_Compaction_HooksEnd: a compaction is
  # read from the pane or the stream. No session is asked to post one, and a post that comes all
  # the same is no known event.
  test "no hook of a compaction is asked for, and a post of one is no event" do
    hooks = Intake.hooks(4790, "work", "s3", [:pre_tool_use, :post_tool_use, :stop])

    for name <- ["PreCompact", "PostCompact"] do
      refute Map.has_key?(hooks, name)
      body = JSON.encode!(%{hook_event_name: name, session_id: "s", trigger: "auto"})
      assert %{problem: problem} = Intake.Event.parse(body)
      assert problem != nil
    end
  end

  test "a session's posts are rows, read since a time, oldest first and bounded",
       %{db: db, start: start} do
    intake = start.([])
    {:ok, reader} = Table.open(db)
    # Read once the intake has started: none yet, not unread (the doctest's case).
    assert Table.config_changes(reader, "h", "work", "s1", 0) == {:ok, []}

    for {session, file} <-
          [{"s1", "/w/.claude/a.json"}, {"s2", "/x/.claude/a.json"}] ++
            [{"s1", "/w/.claude/b.json"}, {"s1", "/w/.claude/c.json"}] do
      assert %{status: 200, resp_body: ""} = post(intake, change(session, file))
    end

    # Not held, and no problem: a row as a Stop's is.
    assert rows(db) |> Enum.map(&{&1.event, &1.hold, &1.problem}) |> Enum.uniq() ==
             [{"ConfigChange", nil, nil}]

    assert {:ok, [a, b, c]} = Table.config_changes(reader, "h", "work", "s1", 0)

    assert %{session_id: "s1", source: "local_settings", file_path: "/w/.claude/a.json"} = a
    assert {b.file_path, c.file_path} == {"/w/.claude/b.json", "/w/.claude/c.json"}
    assert is_integer(a.at) and a.at <= b.at and b.at <= c.at

    # Since a time: only what was written after it.
    assert {:ok, [^a | _]} = Table.config_changes(reader, "h", "work", "s1", a.at - 1)
    assert {:ok, later} = Table.config_changes(reader, "h", "work", "s1", c.at - 1)
    assert List.last(later) == c and Enum.all?(later, &(&1.at >= c.at))
    assert {:ok, []} = Table.config_changes(reader, "h", "work", "s1", c.at)
    assert {:ok, [_]} = Table.config_changes(reader, "h", "work", "s2", 0)
    assert {:ok, []} = Table.config_changes(reader, "h", "other", "s1", 0)

    # Bounded, oldest first; a bound or a time out of shape is refused.
    assert {:ok, [^a, ^b]} = Table.config_changes(reader, "h", "work", "s1", 0, 2)
    assert Table.config_changes(reader, "h", "work", "s1", 0, 201) == {:refused, {:bad, :limit}}
    assert Table.config_changes(reader, "h", "work", "s1", nil) == {:refused, {:bad, :since}}
  end

  # Intake.tla's EachChangeRow (F-385, from F-384's new-1): two changes of one file in one turn
  # post the same body, and each is a row of its own.
  test "two posts of the same body are two changes, two rows", %{db: db, start: start} do
    intake = start.([])
    {:ok, reader} = Table.open(db)
    body = change("s1", "/w/.claude/settings.local.json")
    assert %{status: 200} = post(intake, body)
    assert {:ok, [first]} = Table.config_changes(reader, "h", "work", "s1", 0)
    assert %{status: 200} = post(intake, body)
    assert {:ok, [^first, second]} = Table.config_changes(reader, "h", "work", "s1", 0)
    assert second.id != first.id and second.file_path == first.file_path
  end

  test "a post with no source or path reads them nil, never a guess", %{db: db, start: start} do
    intake = start.([])
    assert %{status: 200} = post(intake, body("ConfigChange", %{"source" => 3}))
    {:ok, reader} = Table.open(db)

    assert {:ok, [%{source: nil, file_path: nil}]} =
             Table.config_changes(reader, "h", "work", "s1", 0)
  end
end
