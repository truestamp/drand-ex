# Runs the local relay in its own OS process, for the burn-in, so that the
# relay's memory, processes and sockets are not counted as the library's.
#
# Prints "drand-bench-relay port=<port>" once listening, and exits when its
# standard input closes: the burn-in starts it as a port and closes the port
# to stop it, so it never needs signalling.

Code.require_file("data.exs", __DIR__)

local = Drand.Bench.LocalRelay.start(Drand.Bench.Data.relay_rounds())
IO.puts("drand-bench-relay port=#{local.port} os_pid=#{System.pid()}")
_ = IO.read(:stdio, :eof)
System.halt(0)
