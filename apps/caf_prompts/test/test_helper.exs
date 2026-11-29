# As every app's: programs from devenv, a directory per test VM, its stand-ins ended at the end.
CodingAgentFramework.TestHost.check_environment!()
File.mkdir_p!(CodingAgentFramework.TestHost.vm_dir())
ExUnit.after_suite(fn _ -> CodingAgentFramework.TestHost.end_vm() end)
# The host's load, read once: the bounds of work that load lengthens are scaled by it (F-238).
%{load: load, cores: cores, scale: scale} = CodingAgentFramework.TestHost.read_load!()
IO.puts("test VM: load #{load} on #{cores} cores, load-sized bounds x#{scale}")
ExUnit.start(assert_receive_timeout: 5_000)
