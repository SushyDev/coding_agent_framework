# Every program a test runs comes from devenv; a drift fails here, before any test, by name.
CodingAgentFramework.TestHost.check_environment!()
CodingAgentFramework.TestHost.start_vm()
ExUnit.after_suite(fn _ -> CodingAgentFramework.TestHost.end_vm() end)
# The host's load, read once: the bounds of work that load lengthens are scaled by it (F-238).
%{load: load, cores: cores, scale: scale} = CodingAgentFramework.TestHost.read_load!()

IO.puts(
  "test VM: load #{load} on #{cores} cores, load-sized bounds x#{scale}, " <>
    "test timeout #{CodingAgentFramework.TestHost.test_timeout()} ms"
)

# A trial of a release (`bin/try-claude`), which may have no reading of its own yet.
if release = System.get_env("CAF_TRY_RELEASE") do
  case CodingAgentFramework.TryRelease.read!(release) do
    :own -> IO.puts("try-claude: #{release} has a reading of its own")
    {:older, from} -> IO.puts("try-claude: #{release} has no reading, so #{from}'s is used")
  end
end

# The real Claude Code runs only under `mix test.real` (`--only real`) and `mix test.cli`
# (`--only cli:true`); every other run of the suite, the gates' among them, leaves these tests
# out. Each test's own timeout is ExUnit's 60 s, scaled as its waits are (F-342).
ExUnit.start(
  timeout: CodingAgentFramework.TestHost.test_timeout(),
  exclude: [:real, :cli, :known_gap],
  assert_receive_timeout: CodingAgentFramework.TestHost.scaled(5_000)
)

# A trial of a release (`bin/try-claude`), which may have no reading of its own yet.
if release = System.get_env("CAF_TRY_RELEASE") do
  case CodingAgentFramework.TryRelease.read!(release) do
    :own -> IO.puts("try-claude: #{release} has a reading of its own")
    {:older, from} -> IO.puts("try-claude: #{release} has no reading, so #{from}'s is used")
  end
end
