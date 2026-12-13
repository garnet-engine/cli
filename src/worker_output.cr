# Keep a private copy of the editor's JSON pipe before loading project code.
# The interpreter initializes its own standard streams, so redirect both the
# process standard output and the host's existing STDOUT object to stderr.
module Garnet::WorkerOutput
  {% if flag?(:win32) %}
    lib Native
      fun set_std_handle = SetStdHandle(kind : LibC::DWORD, handle : LibC::HANDLE) : LibC::BOOL
    end
  {% elsif flag?(:unix) %}
    lib Native
      fun dup(oldfd : LibC::Int) : LibC::Int
    end
  {% end %}

  def self.open : IO
    output = STDOUT
    protocol : IO::FileDescriptor
    {% if flag?(:win32) %}
      process = LibC.GetCurrentProcess
      handle = LibC.GetStdHandle(LibC::STD_OUTPUT_HANDLE)
      if LibC.DuplicateHandle(process, handle, process, out copy, 0, 0, LibC::DUPLICATE_SAME_ACCESS) == 0
        raise IO::Error.from_winerror("DuplicateHandle")
      end
      protocol = IO::FileDescriptor.new(handle: copy.address, blocking: true)
      if Native.set_std_handle(LibC::STD_OUTPUT_HANDLE, LibC.GetStdHandle(LibC::STD_ERROR_HANDLE)) == 0
        error = IO::Error.from_winerror("SetStdHandle")
        protocol.close
        raise error
      end
      # On Windows reopen replaces the wrapper's handle without closing it.
      output.close
    {% elsif flag?(:unix) %}
      fd = Native.dup(output.fd)
      raise IO::Error.from_errno("dup") if fd < 0
      protocol = IO::FileDescriptor.new(fd)
    {% else %}
      {% raise "Unsupported preview worker platform" %}
    {% end %}
    output.reopen(STDERR)
    protocol.sync = true
    protocol
  end
end
