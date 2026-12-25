# Every program a test runs comes from devenv; a drift fails here, before any test, by name.
CodingAgentFramework.TestHost.check_environment!()
File.mkdir_p!(CodingAgentFramework.TestHost.vm_dir())
ExUnit.after_suite(fn _ -> CodingAgentFramework.TestHost.end_vm() end)
# The host's load, read once: the bounds of work that load lengthens are scaled by it (F-238).
%{load: load, cores: cores, scale: scale} = CodingAgentFramework.TestHost.read_load!()

IO.puts(
  "test VM: load #{load} on #{cores} cores, load-sized bounds x#{scale}, " <>
    "test timeout #{CodingAgentFramework.TestHost.test_timeout()} ms"
)

# The real Claude Code runs only under `mix test.real` (`--only real`) and `mix test.cli`
# (`--only cli:true`); every other run of the suite, the gates' among them, leaves these tests
# out. A person alone runs `:shared_login`, which spends a login (F-891). Each test's own
# timeout is ExUnit's 60 s, scaled as its waits are (F-342).
ExUnit.start(
  timeout: CodingAgentFramework.TestHost.test_timeout(),
  exclude: [:real, :cli, :known_gap, :shared_login],
  assert_receive_timeout: 5_000
)
