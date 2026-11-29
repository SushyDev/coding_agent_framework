defmodule CodingAgentFramework.Copies.GitConfig do
  @moduledoc """
  The git config a job on another host reads (F-358): this machine's global config, flattened,
  never the host user's own. Pure.

  `flatten/2` takes what `git config --global --list --includes -z` printed here, so every
  include is resolved on this machine and the host never needs its files, and writes it as one
  config file, a `[section "subsection"]` per run of keys, every value quoted. It leaves out:

    * every `credential.*` key: a helper here names this machine's programs and logins;
    * every `include.*` and `includeIf.*` key: the includes are resolved already, and the host
      would read its own file at the path, or a condition about this machine's repositories;
    * every key whose value names a path under one of `homes` (this machine's home, the
      framework home) or starts with `~`, which git reads as the home of the host's user: a
      path here means nothing there.

  When it leaves out a signing key (`user.signingkey`, `gpg.ssh.allowedSignersFile`, a
  `gpg.*program`), signing goes off on the host: `commit.gpgsign` and `tag.gpgsign`, and
  `push.gpgSign` when it was set, are written `false`, and the report names each as `"<key>:
  signing off: its key is this machine's"`. A test that commits in a repository of its own then
  succeeds there as it does here.

      iex> listing = "user.signingkey\\n/home/me/key\\0commit.gpgsign\\ntrue\\0push.gpgsign\\nif-asked\\0"
      iex> {text, left} = CodingAgentFramework.Copies.GitConfig.flatten(listing, ["/home/me"])
      iex> left
      ["user.signingkey", "commit.gpgsign: signing off: its key is this machine's",
       "tag.gpgsign: signing off: its key is this machine's",
       "push.gpgsign: signing off: its key is this machine's"]
      iex> text |> IO.iodata_to_binary() |> String.split("\\n", trim: true) |> tl()
      ["[commit]", "\\tgpgsign = \\"false\\"", "[tag]", "\\tgpgsign = \\"false\\"", "[push]",
       "\\tgpgsign = \\"false\\""]

  A key that names a program (`diff.external`, `core.pager`) is copied as it is: the host is not
  checked for it, and a tool that runs it there fails as it would here without it.

      iex> listing = "user.name\\nwork-user\\0credential.helper\\nstore\\0" <>
      ...>   "url.git@box:.insteadof\\ngh:\\0core.excludesfile\\n/home/me/.ignore\\0core.bare\\0"
      iex> {text, left} = CodingAgentFramework.Copies.GitConfig.flatten(listing, ["/home/me"])
      iex> left
      ["credential.helper", "core.excludesfile"]
      iex> text |> IO.iodata_to_binary() |> String.split("\\n", trim: true) |> tl()
      ["[user]", "\\tname = \\"work-user\\"", "[url \\"git@box:\\"]", "\\tinsteadof = \\"gh:\\"",
       "[core]", "\\tbare"]
  """

  @head "# This machine's git config, written by the framework (F-358).\n"
  @sections ~w(credential include includeif)
  # What names the key a signature is made or checked with; `--list` writes keys in lower case.
  @signing_keys ~w(user.signingkey gpg.program gpg.openpgp.program gpg.x509.program
                   gpg.ssh.program gpg.ssh.allowedsignersfile gpg.ssh.defaultkeycommand
                   gpg.ssh.revocationfile)
  @switches ~w(commit.gpgsign tag.gpgsign)

  @doc """
  The file for the `-z` listing `listing`, and the keys left out, in the listing's order (a key
  given twice is named twice).
  """
  @spec flatten(binary, [String.t()]) :: {iodata, [String.t()]}
  def flatten(listing, homes) do
    homes = for h <- homes, is_binary(h), h = String.trim_trailing(h, "/"), h != "", do: h

    {kept, left} =
      listing
      |> String.split(<<0>>, trim: true)
      |> Enum.map(&entry/1)
      |> Enum.split_with(&keep?(&1, homes))

    {kept, off} = signing(kept, left)
    {[@head | render(kept)], Enum.map(left, & &1.key) ++ off}
  end

  # A signing key left out leaves the host nothing to sign with, so signing goes off there:
  # `commit.gpgsign` and `tag.gpgsign`, and `push.gpgsign` when it was set, written false in
  # place of their own values. A commit a test makes there then succeeds as it does here.
  defp signing(kept, left) do
    if Enum.any?(left, &(&1.key in @signing_keys)) do
      push? = Enum.any?(kept, &(&1.key == "push.gpgsign"))
      switches = if push?, do: @switches ++ ["push.gpgsign"], else: @switches

      kept =
        Enum.reject(kept, &(&1.key in switches)) ++ Enum.map(switches, &entry(&1 <> "\nfalse"))

      {kept, Enum.map(switches, &(&1 <> ": signing off: its key is this machine's"))}
    else
      {kept, []}
    end
  end

  # `key\nvalue`, or `key` alone for a key with no value (git reads it as true).
  defp entry(line) do
    {key, value} =
      case String.split(line, "\n", parts: 2) do
        [key, value] -> {key, value}
        [key] -> {key, nil}
      end

    # A section and a name hold no dot; the subsection between them may.
    parts = String.split(key, ".")
    {section, name} = {hd(parts), List.last(parts)}
    sub = if length(parts) > 2, do: parts |> Enum.slice(1..-2//1) |> Enum.join("."), else: nil
    %{key: key, section: section, sub: sub, name: name, value: value}
  end

  defp keep?(%{section: section, value: value}, homes) do
    section not in @sections and not home_path?(value, homes)
  end

  defp home_path?(nil, _homes), do: false
  defp home_path?("~" <> _, _homes), do: true

  defp home_path?(value, homes),
    do: Enum.any?(homes, &(value == &1 or String.contains?(value, &1 <> "/")))

  defp render(entries) do
    entries
    |> Enum.chunk_by(&{&1.section, &1.sub})
    |> Enum.map(fn [first | _] = run ->
      [header(first) | Enum.map(run, &line/1)]
    end)
  end

  defp header(%{section: s, sub: nil}), do: "[#{s}]\n"
  defp header(%{section: s, sub: sub}), do: ~s([#{s} "#{escape(sub, false)}"]\n)

  defp line(%{name: name, value: nil}), do: "\t#{name}\n"
  defp line(%{name: name, value: v}), do: ~s(\t#{name} = "#{escape(v, true)}"\n)

  # git's own escapes: within double quotes a backslash and a double quote, and in a value a
  # newline, a tab and a backspace, which a subsection cannot hold.
  defp escape(text, value?) do
    text
    |> String.replace("\\", "\\\\")
    |> String.replace(~s("), ~s(\\"))
    |> then(fn t ->
      if value?,
        do:
          t
          |> String.replace("\n", "\\n")
          |> String.replace("\t", "\\t")
          |> String.replace("\b", "\\b"),
        else: t
    end)
  end
end
