defmodule CodingAgentFramework.Real.SwitchTest do
  # F-356's switch against the real Claude Code. F-353's new-5 assumes `/model` and `/effort`
  # are local commands that run no turn, and F-347 that the status line is drawn again after
  # either; neither was seen on a real session. Each switch's screen, answer and time go to the
  # records folder whatever it answers.
  use CodingAgentFramework.RealCase, async: false

  alias CodingAgentFramework.Example.Run
  alias CodingAgentFramework.Mailbox

  @model "haiku"

  test "an idle main session switches its effort and its model, and runs no turn for either" do
    ctx = start_tree!("real3")

    start_main!(
      ctx,
      "You are the main session of a framework test. Reply in one line: ready.",
      @model,
      ~r/ready/i
    )

    mailbox = Run.parts(ctx.run).mailbox

    for {what, switch} <- [
          effort: fn -> Mailbox.set_effort(mailbox, ctx.main, "low") end,
          model: fn -> Mailbox.set_model(mailbox, ctx.main, "sonnet") end
        ] do
      step("switch #{what}", fn ->
        await_state!(ctx, ctx.main, "idle", 60_000)
        {ms, answer} = :timer.tc(switch, :millisecond)
        # A local command starts no turn: the session reads idle right after its answer.
        state = agent(ctx, ctx.main).state
        note = "answer: #{inspect(answer)}\nms: #{ms}\nstate after: #{state}"
        path = record_screen!(ctx, ctx.main, "switch-#{what}", note)

        assert match?({:ok, %{^what => _}}, answer),
               "#{inspect(answer)} after #{ms} ms; the pane is in #{path} (and .ansi)"

        assert state == "idle", "#{state} after the switch; the pane is in #{path}"
      end)
    end

    end_main!(ctx)
  end
end
