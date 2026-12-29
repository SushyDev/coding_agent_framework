defmodule CodingAgentFramework.DepsBumpTest do
  # The bump against a fixture Mix project and a stand-in `mix` on the project's `PATH`, which
  # plays Hex: `deps.update` writes the lock the test prepared, and the audits print a line.
  # Nothing reaches the network.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost, only: [test_dir: 0, program!: 1]

  alias CodingAgentFramework.{Acts, DepsBump, TestHost}
  @subject_hang_timeout 300

  doctest DepsBump

  @mix_exs """
  defmodule Fixture.MixProject do
    use Mix.Project
    def project, do: [app: :fixture, version: "0.1.0", deps: deps()]
    defp deps, do: [{:jason, "~> 1.4"}, {:plug, "~> 1.18", only: :test}]
  end
  """

  @jason ~s({:hex, :jason, "1.4.3", "a1", [:mix], [], "hexpm", "b1"})
  @jason_new ~s({:hex, :jason, "1.4.4", "a2", [:mix], [], "hexpm", "b2"})
  @plug ~s({:hex, :plug, "1.18.0", "c1", [:mix], [{:mime, "~> 2.0", [hex: :mime, repo: "hexpm", optional: false]}], "hexpm", "d1"})
  @plug_new ~s({:hex, :plug, "1.18.1", "c2", [:mix], [{:mime, "~> 2.0", [hex: :mime, repo: "hexpm", optional: false]}, {:plug_crypto, "~> 2.0", [hex: :plug_crypto, repo: "hexpm", optional: false]}], "hexpm", "d2"})
  @mime ~s({:hex, :mime, "2.0.6", "e1", [:mix], [], "hexpm", "f1"})
  @mime_new ~s({:hex, :mime, "2.0.7", "e2", [:mix], [], "hexpm", "f2"})
  @crypto ~s({:hex, :plug_crypto, "2.1.1", "g1", [:mix], [], "hexpm", "h1"})

  setup do
    dir = test_dir()
    {work, bin} = {Path.join(dir, "work"), Path.join(dir, "bin")}
    File.mkdir_p!(work)
    File.mkdir_p!(bin)
    File.write!(Path.join(work, "mix.exs"), @mix_exs)
    old = lock(%{"jason" => @jason, "mime" => @mime, "plug" => @plug})
    File.write!(Path.join(work, "mix.lock"), old)

    # The stand-in `mix`: each call is written to `calls`; `deps.update` copies `next` over the
    # lock, or sleeps past the bound when `hang` exists.
    File.write!(Path.join(bin, "mix"), """
    #!#{program!(:sh)}
    echo "$*" >> '#{dir}/calls'
    case "$1" in
      deps.update)
        if [ -e '#{dir}/hang' ]; then exec '#{program!(:sleep)}' 30; fi
        '#{program!(:cat)}' '#{dir}/next' > mix.lock; echo "Upgraded";;
      hex.audit) echo "No retired packages found";;
      deps.audit) echo "No vulnerabilities found."; exit 0;;
      *) exit 2;;
    esac
    """)

    File.chmod!(Path.join(bin, "mix"), 0o755)

    {:ok, acts} =
      Acts.start_link(db: Path.join(dir, "acts.db"), start_id: "s1", host: "t", instance: "a")

    {:ok, bump} =
      DepsBump.new(
        programs: TestHost.programs(),
        acts: acts,
        projects: %{"app" => %{env: %{"PATH" => bin}}},
        timeout: TestHost.scaled(5_000)
      )

    %{dir: dir, work: work, bump: bump, acts: acts, old: old}
  end

  defp lock(entries) do
    body = Enum.map_join(Enum.sort(entries), fn {n, e} -> ~s(  "#{n}": #{e},\n) end)
    "%{\n" <> body <> "}\n"
  end

  defp next(dir, entries), do: File.write!(Path.join(dir, "next"), lock(entries))
  defp calls(dir), do: File.read(Path.join(dir, "calls"))
  defp the_lock(work), do: File.read!(Path.join(work, "mix.lock"))

  defp bump(c, package, version \\ nil),
    do: DepsBump.bump(c.bump, "app-fix", "app", c.work, package, version)

  test "one package bumps, the lock's diff is its entry alone, and the act records it", c do
    entries = %{"jason" => @jason_new, "mime" => @mime, "plug" => @plug}
    next(c.dir, entries)

    assert {:ok, %{package: "jason", from: "1.4.3", to: "1.4.4", audit: audit}} = bump(c, "jason")
    assert audit.hex == %{status: 0, output: "No retired packages found\n"}
    assert audit.deps == :absent
    assert the_lock(c.work) == lock(entries)
    assert calls(c.dir) == {:ok, "deps.update jason\nhex.audit\n"}

    assert {:ok, [%{act: "deps_bump", status: "settled", outcome: "verified", detail: detail}]} =
             Acts.rows(c.acts)

    assert %{"from" => "1.4.3", "to" => "1.4.4", "diff" => [d], "audit" => _} =
             JSON.decode!(detail)

    assert d == %{"name" => "jason", "from" => @jason, "to" => @jason_new}
  end

  test "the package's own dependencies may change or be added beside it", c do
    entries = %{
      "jason" => @jason,
      "mime" => @mime_new,
      "plug" => @plug_new,
      "plug_crypto" => @crypto
    }

    next(c.dir, entries)
    assert {:ok, %{from: "1.18.0", to: "1.18.1"}} = bump(c, "plug", "1.18.1")
  end

  test "a wider change is refused, the lock restored, and the claim freed", c do
    next(c.dir, %{"jason" => @jason_new, "mime" => @mime, "plug" => @plug_new})
    assert bump(c, "jason") == {:refused, {:wider, ["plug"]}}
    assert the_lock(c.work) == c.old

    assert {:ok, [%{status: "settled", outcome: "failed"}]} = Acts.rows(c.acts)
    # The lock is as it was, so a second bump of it may claim it again.
    next(c.dir, %{"jason" => @jason_new, "mime" => @mime, "plug" => @plug})
    assert {:ok, %{to: "1.4.4"}} = bump(c, "jason")
  end

  test "a version outside the requirement is refused before mix runs", c do
    assert bump(c, "jason", "2.0.0") == {:refused, {:outside_requirement, "~> 1.4"}}
    # mime's requirement is plug's lock entry's.
    assert bump(c, "mime", "3.0.0") == {:refused, {:outside_requirement, "~> 2.0"}}
    assert calls(c.dir) == {:error, :enoent}
    assert the_lock(c.work) == c.old
  end

  test "a version Hex did not resolve to, and an unchanged lock, are refused and restored", c do
    next(c.dir, %{"jason" => @jason_new, "mime" => @mime, "plug" => @plug})
    assert bump(c, "jason", "1.4.5") == {:refused, {:resolved, "1.4.4"}}
    assert the_lock(c.work) == c.old

    next(c.dir, %{"jason" => @jason, "mime" => @mime, "plug" => @plug})
    assert bump(c, "jason") == {:refused, {:unchanged, "1.4.3"}}
  end

  test "a flag, an unlocked package, a new dependency and no Mix project are refused", c do
    assert bump(c, "--all") == {:refused, {:bad, :package}}
    assert bump(c, "jason", "latest") == {:refused, {:bad, :version}}
    assert bump(c, "decimal") == {:refused, {:not_locked, "decimal"}}

    assert DepsBump.bump(c.bump, "app-fix", "app", c.dir, "jason", nil) ==
             {:refused, :no_mix_project}

    assert DepsBump.bump(c.bump, "x", "other", c.work, "jason", nil) ==
             {:refused, {:unknown_project, "other"}}

    assert calls(c.dir) == {:error, :enoent}
  end

  test "an update past its bound is unknown, and the lock restored", c do
    File.write!(Path.join(c.dir, "hang"), "")

    {:ok, bump} =
      DepsBump.new(
        programs: TestHost.programs(),
        acts: c.acts,
        projects: c.bump.projects,
        timeout: @subject_hang_timeout
      )

    assert DepsBump.bump(bump, "app-fix", "app", c.work, "jason", nil) == {:unknown, :timeout}
    assert the_lock(c.work) == c.old
  end

  test "mix deps.audit runs when the lock holds mix_audit", c do
    audit = ~s({:hex, :mix_audit, "2.1.4", "i", [:mix], [], "hexpm", "j"})
    File.write!(Path.join(c.work, "mix.lock"), lock(%{"jason" => @jason, "mix_audit" => audit}))
    next(c.dir, %{"jason" => @jason_new, "mix_audit" => audit})

    assert {:ok, %{audit: %{deps: %{status: 0, output: "No vulnerabilities found.\n"}}}} =
             bump(c, "jason")
  end
end
