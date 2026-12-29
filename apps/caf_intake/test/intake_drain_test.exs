defmodule CodingAgentFramework.IntakeDrainTest do
  @moduledoc """
  A stop's drain (F-335, `model/tla/Hold.tla`'s `Drains`): each held request is answered with a
  pass and its row says `passed`; a request whose plug is gone settles `lost` at once; a hold
  that comes during the drain is passed as it comes, until `Intake.reopen/1`.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.IntakeSetup
  import CodingAgentFramework.TestHost, only: [scaled: 1]

  alias CodingAgentFramework.Intake

  @subject_reopen 100

  setup {CodingAgentFramework.IntakeSetup, :intake}

  defp permission(t), do: body("PermissionRequest", %{"tool_use_id" => t})

  # A request held through `Intake.Plug`, as Claude Code's post is, in a task of its own.
  defp hold(intake, t) do
    task = Task.async(fn -> post(intake, permission(t)) end)
    assert_receive %{topic: "intake:h:work", ids: [id]}, scaled(5_000)
    {task, id}
  end

  # A stand-in plug that holds a request and does what `fun` says with the drain's message.
  defp stand_in(intake, t, fun) do
    me = self()

    pid =
      spawn(fn ->
        {:ok, {:held, id, ref, _wait}} = Intake.post(intake, "work", permission(t))
        send(me, {:held, id})

        receive do
          {^ref, :drain} -> fun.()
        end
      end)

    assert_receive {:held, id}, scaled(5_000)
    {pid, id}
  end

  test "a held request gets the pass body, and its row says passed when the drain returns",
       %{db: db, start: start} do
    intake = start.([])
    {task, id} = hold(intake, "t1")
    assert [%{id: ^id, hold: "held"}] = rows(db)

    assert {:ok, %{passed: 1, lost: 0}} = Intake.drain(intake)
    assert [%{hold: "passed"}] = rows(db)
    assert %{status: 200, resp_body: ""} = Task.await(task, scaled(5_000))
  end

  test "a drain with no held request settles nothing", %{db: db, start: start} do
    intake = start.([])
    assert {:ok, %{passed: 0, lost: 0}} = Intake.drain(intake)
    assert rows(db) == []
  end

  test "a request whose plug ends before it writes the pass settles lost at once",
       %{db: db, start: start} do
    intake = start.([])
    {_pid, id} = stand_in(intake, "t1", fn -> exit(:closed) end)

    assert {:ok, %{passed: 0, lost: 1}} = Intake.drain(intake)
    assert [%{id: ^id, hold: "lost"}] = rows(db)
  end

  test "a pass not written within the drain's bound settles lost", %{db: db, start: start} do
    intake = start.([])
    # It never writes the pass while the test runs.
    {pid, _id} = stand_in(intake, "t1", fn -> Process.sleep(60_000) end)

    assert {:ok, %{passed: 0, lost: 1}} = Intake.drain(intake, timeout: 50)
    assert [%{hold: "lost"}] = rows(db)
    Process.exit(pid, :kill)
  end

  test "a hold that comes during a drain is passed at once, and reopen keeps holds again",
       %{db: db, start: start} do
    intake = start.([])
    assert {:ok, %{passed: 0, lost: 0}} = Intake.drain(intake)

    assert %{status: 200, resp_body: ""} = post(intake, permission("t1"))
    assert_receive %{topic: "intake:h:work", ids: [first]}, scaled(5_000)
    # The plug's write is confirmed by a message, which the `Intake` reads before this call.
    assert {:ok, false} = Intake.waiter?(intake, "work", "s1")
    assert [%{id: ^first, hold: "passed"}] = rows(db)
    # The cue of its pass.
    assert_receive %{topic: "intake:h:work", ids: [^first]}, scaled(5_000)

    assert {:ok, :open} = Intake.reopen(intake)
    {task, id} = hold(intake, "t2")
    assert {:ok, :sent} = Intake.answer(intake, id, :allow)
    assert %{status: 200} = Task.await(task, scaled(5_000))
    assert Enum.map(rows(intake, db), & &1.hold) == ~w(passed answered)
  end

  test "a drained Stop whose callback has not answered is passed", %{db: db, start: start} do
    me = self()

    # The callback does not answer while the test runs.
    stop = fn event ->
      send(me, {:asked, event.blocks})
      Process.sleep(60_000)
    end

    intake = start.(stop: stop)
    task = Task.async(fn -> post(intake, body("Stop")) end)
    assert_receive {:asked, 0}, scaled(5_000)

    assert {:ok, %{passed: 1, lost: 0}} = Intake.drain(intake)
    assert %{status: 200, resp_body: ""} = Task.await(task, scaled(5_000))
    assert [%{event: "Stop", hold: "passed"}] = rows(db)
  end

  test "the drain's child drains when its supervisor stops it", %{db: db, start: start} do
    intake = start.([])
    {:ok, sup} = Supervisor.start_link([{Intake.Drain, intake: intake}], strategy: :one_for_one)
    {task, _id} = hold(intake, "t1")

    :ok = Supervisor.stop(sup)
    assert [%{hold: "passed"}] = rows(db)
    assert %{status: 200, resp_body: ""} = Task.await(task, scaled(5_000))
  end

  # F-721: the reopen runs after the child's start, so an `Intake` that answers late never fails
  # the start; a caller meanwhile reads an explicit timeout, and the reopen runs when read.
  test "the drain's child starts while its Intake answers past the reopen's bound",
       %{start: start} do
    test = self()
    intake = start.([])
    :ok = :sys.suspend(intake)
    child = {Intake.Drain, intake: intake, timeout: @subject_reopen, notify: &send(test, &1)}

    {:ok, sup} = Supervisor.start_link([child], strategy: :one_for_one)
    assert_receive {:reopen, {:unknown, {:timeout, @subject_reopen}}}, scaled(5_000)

    assert {:unknown, {:timeout, @subject_reopen}} =
             Intake.reopen(intake, timeout: @subject_reopen)

    :ok = :sys.resume(intake)
    assert {:ok, :open} = Intake.reopen(intake)
    assert [{_, drain, _, _}] = Supervisor.which_children(sup)
    assert Process.alive?(drain)
    :ok = Supervisor.stop(sup)
  end
end
