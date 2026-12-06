# Trace the test files during compilation, as the worker node does.
if System.get_env("EX_FUZZ_WORKER") == nil, do: ExFuzz.Scope.install_tracer()

# Tests tagged `otp: release` need that OTP release or later.
otp_release = String.to_integer(System.otp_release())
ExUnit.start(exclude: for(release <- (otp_release + 1)..(otp_release + 10), do: {:otp, release}))
