defmodule CodingAgentFramework.PromptsOwnersTest do
  # F-860c: the inbox reads the live agent rows, then each prompt's owner they lack, by name or
  # by session. A prompt whose owner has ended still shows that owner, as when every row was
  # read. The test is every owner process, as in `PromptsReaderTest`: the owners are mains, so
  # no notice is sent, and the hold is a permission request, so `Intake` is not asked.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Acts, Intake, Mailbox, Prompts, Sessions, Store, Watch}

  setup do
    db = Path.join(test_dir(), "caf.db")
    {:ok, idb} = Intake.Table.open(db)
    {:ok, sdb} = Sessions.Table.open(db)
    {:ok, mdb} = Mailbox.Table.open(db)
    {:ok, _} = Watch.Table.open(db)
    {:ok, _} = Acts.Table.open(db)
    acts = start_supervised!({Acts, db: db, start_id: "s1", host: "test", instance: "t"})
    paths = for key <- ~w(intake_db sessions_db mailbox_db watch_db acts_db)a, do: {key, db}
    me = self()
    opts = [host: "test", intake: me, sessions: me, mailbox: me, watch: me, acts: acts]
    %{idb: idb, sdb: sdb, mdb: mdb, start: {Prompts, opts ++ paths}}
  end

  defp agent(c, name, status, session) do
    fields = [host: "test", name: name, kind: "main", project: "project-#{name}"]
    fields = fields ++ [socket: "/tmp/#{name}.sock", account: "work", status: status]
    fields = fields ++ [session_id: session, cwd: "/work/#{name}", started_at: 1]
    Store.insert(c.sdb, "agents", fields ++ [updated_at: 1])
  end

  test "an ended owner is found by name for its ask and by session for its hold", c do
    agent(c, "app-live", "running", "s-live")
    agent(c, "app-asker", "ended", "s-asker")
    agent(c, "app-holder", "ended", "s-holder")

    questions = JSON.encode!([%{"header" => "Scope", "question" => "Which files?"}])
    ask = [from_agent: "app-asker", to_agent: "operator", text: questions, uuid: "u-1"]
    Store.insert(c.mdb, "messages", ask ++ [status: "queued", kind: "ask"] ++ times())

    data = JSON.encode!(%{"tool_name" => "Bash", "tool_input" => %{"command" => "ls"}})
    hold = [host: "test", account: "work", key: "k-1", event: "PermissionRequest"]
    hold = hold ++ [session_id: "s-holder", data: data, hold: "held", written_at: 1]
    Store.insert(c.idb, "intake_events", hold ++ [held_at: 1])

    inbox = start_supervised!(c.start)
    {:ok, prompts} = Prompts.read(inbox)

    assert %{agent: "app-asker", project: "project-app-asker"} =
             Enum.find(prompts, &(&1.kind == "ask"))

    assert %{agent: "app-holder", project: "project-app-holder"} =
             Enum.find(prompts, &(&1.kind == "permission"))

    assert {:ok, [%{kind: "ask"}]} = Prompts.read(inbox, subtree: "app-asker")
  end

  defp times, do: [created_at: 1, updated_at: 1]
end
