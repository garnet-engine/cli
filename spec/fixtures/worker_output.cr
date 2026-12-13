require "../../src/worker_output"

protocol = Garnet::WorkerOutput.open
protocol.puts %({"event":"ready"})
puts "host message"
# The interpreter initializes its own copy of the standard streams at boot.
project_output = IO::FileDescriptor.from_stdio(1)
project_output.puts "project message"
project_output.flush
protocol.puts %({"event":"pong"})
