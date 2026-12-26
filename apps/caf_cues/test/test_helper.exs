# `Cues` runs no program and makes no file: of the test host its tests need only the load, which
# sizes their waits.
ExUnit.after_suite(fn _ -> CodingAgentFramework.TestHost.end_vm() end)
CodingAgentFramework.TestHost.read_load!()
ExUnit.start(assert_receive_timeout: CodingAgentFramework.TestHost.scaled(5_000))
