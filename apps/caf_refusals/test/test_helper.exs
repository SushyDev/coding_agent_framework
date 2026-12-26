# As every app's: programs from devenv, a directory per test VM, its stand-ins ended at the end.
CodingAgentFramework.TestHost.check_environment!()
File.mkdir_p!(CodingAgentFramework.TestHost.vm_dir())
ExUnit.after_suite(fn _ -> CodingAgentFramework.TestHost.end_vm() end)
# The host's load, read once: the bounds of work that load lengthens are scaled by it (F-238).
%{load: load, cores: cores, scale: scale} = CodingAgentFramework.TestHost.read_load!()

IO.puts(
  "test VM: load #{load} on #{cores} cores, load-sized bounds x#{scale}, " <>
    "test timeout #{CodingAgentFramework.TestHost.test_timeout()} ms"
)

# Each test's own timeout is ExUnit's 60 s, scaled as its waits are (F-342).
# The `:measure` tests time large tables and are run by hand, never by the gates.
ExUnit.start(
  timeout: CodingAgentFramework.TestHost.test_timeout(),
  assert_receive_timeout: CodingAgentFramework.TestHost.scaled(5_000),
  exclude: [:measure]
)
