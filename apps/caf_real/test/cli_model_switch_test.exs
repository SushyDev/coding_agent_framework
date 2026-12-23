defmodule CodingAgentFramework.Cli.ModelSwitchTest do
  # F-796 on the CLI tier: on 2.1.354 a `/model` into a session that has answered a turn draws
  # "Switch model?". `Mailbox.set_model/4` presses its Yes and reads the switch back. Either
  # switch saves its value as the account's default; `/effort` draws no dialog.
  use CodingAgentFramework.CliCase, async: true

  alias CodingAgentFramework.Example.Run
  alias CodingAgentFramework.Mailbox
  alias CodingAgentFramework.Sessions.Agents

  test "a /model into a warm session is pressed through its dialog and read back" do
    ctx = start_cli_tree!("msw", %{"ms" => [{:text, "Ready."}]})
    op(ctx, :start_main, [ctx.project, ctx.main, "go ms", "sonnet"])
    answer_trust(ctx, ctx.main)
    await_screen!(ctx, ctx.main, "Ready.", 180_000)
    account = Agents.get(Run.info(ctx.run).agents, ctx.main).account
    settings = Path.join(config_dir(ctx, account), "settings.json")
    mailbox = Run.parts(ctx.run).mailbox

    assert {:ok, %{model: "haiku"}} = Mailbox.set_model(mailbox, ctx.main, "haiku")
    assert capture(ctx, ctx.main) =~ "Set model to Haiku 5.5 and saved as your default"
    assert %{"model" => "haiku"} = settings |> File.read!() |> JSON.decode!()

    assert {:ok, %{effort: "high"}} = Mailbox.set_effort(mailbox, ctx.main, "high")
    refute capture(ctx, ctx.main) =~ "Switch model?"
  end
end
