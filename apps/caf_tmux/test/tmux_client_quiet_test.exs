defmodule CodingAgentFramework.TmuxClientQuietTest do
  @moduledoc """
  What `list_clients/1`'s `quiet` counts from (F-1103): tmux's `client_activity`, on a real server of
  this test's own. A second server plays the person's terminal: its pane runs `tmux attach`, so what
  is written to that pane is what the terminal sends, and it answers a query as a terminal does.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Shell, Tmux}
  alias CodingAgentFramework.Tmux.{CLI, Fake}

  # Whole seconds without input after which a new one can't be taken for the attach.
  @still 3

  setup do
    dir = test_dir()

    [inner, outer] =
      for name <- ["inner", "outer"] do
        socket = {:socket, Path.join(dir, name)}
        {:ok, server} = CLI.new(programs(), socket, timeout: scaled(5_000))
        on_exit(fn -> Tmux.kill_server(server) end)
        server
      end

    {:ok, inner: inner, outer: outer, dir: dir}
  end

  test "what the framework and the pane's program do is no input", ctx do
    attach(ctx, "alpha")
    still(ctx, ["alpha"])
    pane = pane(ctx.inner, "alpha")

    for input <- [
          {:line, "printf 'by-%s\\n' line"},
          {:paste, "caf-q1", "printf 'by-%s\\n' paste"},
          {:keys, ["Enter"]}
        ],
        do: assert({:ok, :sent} = Tmux.write(ctx.inner, pane, "alpha", input))

    # The program printed, so both the keys and its output have been.
    shows(ctx.inner, "alpha", "by-line")
    shows(ctx.inner, "alpha", "by-paste")
    assert {:ok, :sent} = Tmux.write(ctx.inner, pane, "alpha", {:keys, ["Escape"]})
    assert {:ok, :resized} = Tmux.resize_pane(ctx.inner, pane, "alpha", {70, 20})

    # The terminal's own size is no input either.
    terminal = pane(ctx.outer, "alpha")
    assert {:ok, :resized} = Tmux.resize_pane(ctx.outer, terminal, "alpha", {90, 30})
    assert quiet(ctx, "alpha") >= @still
  end

  test "a key is input, and so is all else the terminal sends", ctx do
    sent = %{
      "key" => "k",
      "focus" => "\e[I",
      "mouse" => "\e[<35;10;10M",
      "reply" => "\e[?62;22c"
    }

    for {name, _} <- sent, do: attach(ctx, name)
    still(ctx, Map.keys(sent))

    for {name, text} <- sent do
      assert {:ok, :sent} = Tmux.write(ctx.outer, pane(ctx.outer, name), name, {:text, text})
      assert {^name, {:ok, _}} = {name, await(fn -> recent(ctx, name) end, scaled(10_000))}
    end
  end

  # A terminal's reply is input, as above. But tmux answers a program's query itself, or not at all.
  test "a program's query of the terminal is no input", ctx do
    asks = %{
      "fg" => "\\033]10;?\\033\\\\",
      "bg" => "\\033]11;?\\033\\\\",
      "palette" => "\\033]4;1;?\\033\\\\",
      "clipboard" => "\\033]52;c;?\\033\\\\",
      "attributes" => "\\033[c",
      "version" => "\\033[>q",
      "theme" => "\\033[?996n\\033[?2031h",
      "focus" => "\\033[?1004h",
      "mouse" => "\\033[?1003h\\033[?1006h"
    }

    for {name, _} <- asks, do: attach(ctx, name)
    still(ctx, Map.keys(asks))

    for {name, ask} <- asks do
      line = "printf '#{ask}'; printf 'as-%s\\n' ked"
      pane = pane(ctx.inner, name)
      assert {:ok, :sent} = Tmux.write(ctx.inner, pane, name, {:line, line})
    end

    for {name, _} <- asks, do: shows(ctx.inner, name, "as-ked")

    # The terminal here does answer: asked from its own side, it replies. By then a reply to any
    # query above would have come too.
    for name <- ["fg", "bg", "palette", "attributes", "version"] do
      ask = "printf '#{asks[name]}'; IFS= read -rsn4 reply; printf 'reply-%q.' \"$reply\""
      control = "control-" <> name
      {:ok, _} = terminal(ctx, control, [program!(:bash), "-c", "read -r; #{ask}; read -r"])
      pane = pane(ctx.outer, control)
      assert {:ok, :sent} = Tmux.write(ctx.outer, pane, control, {:keys, ["Enter"]})
      shows(ctx.outer, control, "reply-$'\\E")
    end

    assert [] == for({name, _} <- asks, quiet(ctx, name) < @still, do: name)
  end

  test "the fake counts from the attach, or as a test sets it" do
    key = {"test", "fake"}
    server = Fake.new(start_supervised!({Fake, key: key}), key)
    {:ok, _} = Tmux.new_session(server, "alpha", [program!(:cat)])
    :ok = Fake.attach(server, "/dev/ttys1", "alpha")
    assert {:ok, [%{tty: "/dev/ttys1", quiet: 0}]} = Tmux.list_clients(server)
    :ok = Fake.quiet(server, "/dev/ttys1", 121)
    assert {:ok, [%{quiet: 121}]} = Tmux.list_clients(server)
  end

  # A session of the server under test, and a terminal attached to it.
  defp attach(ctx, name) do
    shell = [program!(:bash), "--norc", "--noprofile"]
    {:ok, _} = Tmux.new_session(ctx.inner, name, shell, size: {80, 24})
    {:socket, socket} = ctx.inner.server
    tmux = [ctx.inner.tmux, "-u", "-S", socket, "-f", "/dev/null", "attach", "-t", "=#{name}"]
    # tmux refuses to attach inside tmux, which it tells by `TMUX`.
    argv = [program!(:bash), "-c", ~s(unset TMUX; exec "$@"), "bash" | tmux]
    {:ok, _} = terminal(ctx, name, argv)
  end

  # A pane of the second server, with colors of its own, so that it has an answer to a query.
  defp terminal(ctx, name, argv) do
    palette = ~S(printf '\033]4;1;#803020\033\\'; exec "$@")
    argv = [program!(:bash), "-c", palette, "bash" | argv]
    {:ok, pane} = Tmux.new_session(ctx.outer, name, argv, size: {80, 25})
    {:socket, outer} = ctx.outer.server
    style = ["set-option", "-p", "-t", pane, "window-style", "fg=#c0c0c0,bg=#102030"]
    args = ["-S", outer | style]
    {:ok, %{status: 0}} = Shell.run(ctx.outer.host, ctx.outer.tmux, args, timeout: scaled(5_000))
    {:ok, pane}
  end

  defp still(ctx, names) do
    for name <- names do
      found = await(fn -> still?(ctx, name) end, scaled(15_000))
      assert {^name, {:ok, _}} = {name, found}
    end
  end

  defp still?(ctx, name) do
    case quiet(ctx, name) do
      n when is_integer(n) and n >= @still -> {:ok, n}
      other -> {:not_yet, other}
    end
  end

  defp recent(ctx, name) do
    case quiet(ctx, name) do
      n when n < @still -> {:ok, n}
      other -> {:not_yet, other}
    end
  end

  defp quiet(ctx, name) do
    {:ok, clients} = Tmux.list_clients(ctx.inner)
    Enum.find_value(clients, &(&1.session == name && &1.quiet))
  end

  defp pane(server, name) do
    {:ok, panes} = Tmux.list_panes(server)
    Enum.find_value(panes, &(&1.tag == name && &1.pane))
  end

  defp shows(server, name, text) do
    found =
      await(
        fn ->
          {:ok, %{text: screen}} = Tmux.capture(server, pane(server, name), name)
          if screen =~ text, do: {:ok, text}, else: {:not_yet, screen}
        end,
        scaled(15_000)
      )

    assert {:ok, ^text} = found
  end
end
