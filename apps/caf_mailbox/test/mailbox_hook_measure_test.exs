defmodule CodingAgentFramework.MailboxHookMeasureTest do
  # What a tool call waits for when its hook brings a `now` row to a headless agent (F-950): the
  # whole take, and in it `Stream.hook/4`, which first reads the session's log to its end. The
  # session is a real held one, with its turn at a tool call, and its log is filled to a size.
  # Not a gate: `mix test --only measure apps/caf_mailbox/test/mailbox_hook_measure_test.exs`.
  use ExUnit.Case, async: false

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Grants, Mailbox, Sessions, SessionsSetup, Stream}

  @moduletag :measure
  @moduletag timeout: 600_000

  @rounds 30
  # What a turn may write between two reads of its log, in bytes.
  @unread 64 * 1024

  setup {SessionsSetup, :sessions}

  setup ctx do
    tree = [
      %{name: "main", project: "app", parent: nil},
      %{name: "d1", project: "app", parent: "main"}
    ]

    db = Path.join(ctx.dir, "caf.db")
    opts = [db: db, grants: Grants.new(fn -> tree end), stream: ctx.stream]
    mailbox = start_supervised!({Mailbox, opts ++ [sessions_db: db, host: "test"]})
    File.write!(Path.join(ctx.dir, "hold"), "")
    launch = SessionsSetup.headless(ctx, :on_message)
    {:ok, %{session_id: sid}} = Sessions.start(ctx.sessions, "d1", ctx.account, launch)
    SessionsSetup.stream_until(ctx, sid, &(map_size(&1.requests) == 1), scaled(10_000))
    {:ok, mailbox: mailbox, sid: sid, log: Stream.log(ctx.dir, sid)}
  end

  for mb <- [1, 50] do
    @tag mb: mb
    test "a take with a log of #{mb} MB", ctx do
      fill(ctx, ctx.mb * 1024 * 1024)
      size = File.stat!(ctx.log).size
      {first, {:ok, :in}} = ms(fn -> hook(ctx, "first") end)
      IO.puts("\nlog #{size} bytes; the first hook, none of it read: #{first} ms")

      times("Stream.hook, all read", fn n -> hook(ctx, "read-#{n}") end)

      times("Stream.hook, #{@unread} bytes unread", fn n ->
        fill(ctx, @unread)
        fn -> hook(ctx, "unread-#{n}") end
      end)

      {:ok, {:queued, id}} = Mailbox.message(ctx.mailbox, "main", "d1", "now this", mode: :now)

      times("Mailbox.tool_context, #{@unread} bytes unread", fn n ->
        if n > 1, do: {:ok, [^id]} = Mailbox.settle_tool_context(ctx.mailbox, [id], :put_back)
        fill(ctx, @unread)

        fn ->
          until = System.os_time(:millisecond) + 30_000
          {:ok, %{ids: [^id]}} = Mailbox.tool_context(ctx.mailbox, "d1", ctx.sid, 10_000, until)
        end
      end)
    end
  end

  defp hook(ctx, uuid), do: Stream.hook(ctx.stream, ctx.sid, [uuid], timeout: scaled(60_000))

  # `round` answers what is timed, or does it at once when nothing goes before it.
  defp times(what, round) do
    took =
      for n <- 1..@rounds do
        {ms, answer} = ms(fn -> round.(n) end)
        if is_function(answer), do: elem(ms(answer), 0), else: ms
      end

    [least, median, most] =
      for at <- [0, div(@rounds, 2), @rounds - 1], do: Enum.at(Enum.sort(took), at)

    IO.puts("#{what}: least #{least}, median #{median}, most #{most} ms (#{@rounds} rounds)")
  end

  defp ms(fun) do
    began = System.monotonic_time(:microsecond)
    answer = fun.()
    {Float.round((System.monotonic_time(:microsecond) - began) / 1000, 1), answer}
  end

  # Whole lines of an assistant's text of some 4 KB each, `bytes` in all or a little more.
  defp fill(ctx, bytes) do
    text = String.duplicate("word ", 800)
    message = %{role: "assistant", content: [%{type: "text", text: text}]}
    line = JSON.encode!(%{type: "assistant", session_id: ctx.sid, message: message}) <> "\n"
    lines = List.duplicate(line, div(bytes, byte_size(line)) + 1)
    File.write!(ctx.log, lines, [:append])
  end
end
