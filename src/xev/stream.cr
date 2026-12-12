module Xev
  # :nodoc:
  # Counts system calls a stream or listener makes directly on the calling
  # fiber's thread, so that closing can wait for them: none may run once the
  # fd number could be reused.
  module DirectCalls
    private DIRECT_CLOSING = 1_u32 << 31

    @direct_calls = Atomic(UInt32).new(0)

    # Yields unless closing began; returns the block's value.
    private def guard_direct(&)
      return if @direct_calls.add(1, :acquire) & DIRECT_CLOSING != 0
      yield
    ensure
      @direct_calls.sub(1, :release)
    end

    # Waits for direct system calls on other threads; they never block.
    private def stop_direct : Nil
      @direct_calls.or(DIRECT_CLOSING, :acquire_release)
      until @direct_calls.get(:acquire) == DIRECT_CLOSING # semcheck:disable BusyFiberLoop (waits out nonblocking calls)
        Fiber.yield
      end
    end
  end

  # A buffered `IO` over a file descriptor whose reads and writes run on a
  # `Runner`: they suspend only the calling fiber, so a stream works with
  # everything that takes an `IO`, such as `IO#gets`, `HTTP::Client`,
  # `HTTP::Server` (through `Listener`) and `OpenSSL::SSL::Socket`.
  #
  # ```
  # runner = Xev::Runner.new
  # stream = Xev::Stream.connect(runner, "example.com", 80)
  # stream << "HEAD / HTTP/1.0\r\nHost: example.com\r\n\r\n"
  # stream.gets # => "HTTP/1.0 200 OK"
  # stream.close
  # ```
  #
  # Closing a stream cancels the reads and writes other fibers wait on; they
  # raise `IO::Error`.
  class Stream < IO
    include DirectCalls
    include IO::Buffered

    # The runner this stream's operations run on.
    getter runner : Runner

    # The file descriptor; the stream owns it unless created with
    # `close_fd: false`.
    getter fd : Int32

    # Time after which a read raises `IO::TimeoutError`, or `nil` to wait
    # indefinitely.
    property read_timeout : Time::Span?

    # Time after which a write raises `IO::TimeoutError`, or `nil` to wait
    # indefinitely.
    property write_timeout : Time::Span?

    @group = Runner::Group.new

    # How reads and writes try the system call on the calling fiber's
    # thread before handing the operation to the runner.
    private enum Direct : UInt8
      Unknown
      Socket      # recv and send with MSG_DONTWAIT
      Nonblocking # read and write on an O_NONBLOCK pipe or terminal
      None        # files and blocking descriptors: always the runner
    end

    @direct = Direct::Unknown

    # Wraps *fd*, which may be a socket, pipe, terminal or file. Reads and
    # writes of files go at the current position.
    #
    # With *sync* writes are not buffered, as for sockets of the standard
    # library. Unless *close_fd* is `false`, `#close` closes *fd*.
    def initialize(@runner : Runner, @fd : Int32, *, sync : Bool = false, @close_fd : Bool = true,
                   @read_timeout : Time::Span? = nil, @write_timeout : Time::Span? = nil)
      self.sync = sync
    end

    # Connects a TCP socket to *host* and *port*, trying each address *host*
    # resolves to, and returns its stream. Raises `Socket::ConnectError`
    # when no address accepts the connection within *connect_timeout*.
    def self.connect(runner : Runner, host : String, port : Int32, connect_timeout : Time::Span? = nil) : self
      error = nil
      runner.resolve(host, port, type: :stream, protocol: :tcp).each do |info|
        begin
          return connect(runner, info.ip_address, connect_timeout)
        rescue ex : ::Socket::ConnectError | IO::TimeoutError
          error = ex
        end
      end
      raise error || ::Socket::ConnectError.new("No address found for #{host}:#{port}")
    end

    # Connects a socket to *address* and returns its stream. Raises
    # `IO::TimeoutError` after *connect_timeout* and `Socket::ConnectError`
    # when the connection fails.
    def self.connect(runner : Runner, address : ::Socket::IPAddress | ::Socket::UNIXAddress, connect_timeout : Time::Span? = nil) : self
      fd = LibC.socket(address.family, LibC::SOCK_STREAM | LibC::SOCK_CLOEXEC | LibC::SOCK_NONBLOCK, 0)
      raise ::Socket::Error.from_errno("socket") if fd < 0
      result = begin
        runner.connect(fd, address, connect_timeout)
      rescue ex
        LibC.close(fd)
        raise ex
      end
      unless result.ok?
        LibC.close(fd)
        raise IO::TimeoutError.new("Connect timed out") if result.timed_out?
        raise ::Socket::ConnectError.from_os_error("connect", Errno.new(-result.raw))
      end
      new(runner, fd, sync: true)
    end

    # Connects a Unix stream socket to *path*.
    def self.unix(runner : Runner, path : String, connect_timeout : Time::Span? = nil) : self
      connect(runner, ::Socket::UNIXAddress.new(path), connect_timeout)
    end

    # Opens *path* with the `File.open` *mode* (`"r"`, `"w"`, `"a+"`, …) on
    # the runner, which on io_uring does not block a thread.
    def self.open(runner : Runner, path : String, mode : String = "r", permissions : Int32 = 0o644) : self
      flags = open_flags(mode)
      result = runner.open(path, flags, permissions)
      raise ::File::Error.from_os_error("Error opening file with mode '#{mode}'", Errno.new(-result.raw), file: path) unless result.ok?
      new(runner, result.raw)
    end

    private def self.open_flags(mode : String) : Int32
      access, extra = case mode[0]?
                      when 'r' then {LibC::O_RDONLY, 0}
                      when 'w' then {LibC::O_WRONLY, LibC::O_CREAT | LibC::O_TRUNC}
                      when 'a' then {LibC::O_WRONLY, LibC::O_CREAT | LibC::O_APPEND}
                      else          raise ArgumentError.new("Invalid file open mode: '#{mode}'")
                      end
      case mode[1..]
      when "", "b"         then access | extra
      when "+", "+b", "b+" then LibC::O_RDWR | extra
      else                      raise ArgumentError.new("Invalid file open mode: '#{mode}'")
      end
    end

    def closed? : Bool
      @group.closed?
    end

    # Shuts down the reading side of a socket.
    def close_read : Nil
      shutdown(Shutdown::Read)
    end

    # Flushes, then shuts down the writing side of a socket.
    def close_write : Nil
      flush
      shutdown(Shutdown::Write)
    end

    # Returns the socket's own address.
    def local_address : ::Socket::Address
      address { |storage, len| LibC.getsockname(@fd, storage, len) }
    end

    # Returns the address of the socket's peer.
    def remote_address : ::Socket::Address
      address { |storage, len| LibC.getpeername(@fd, storage, len) }
    end

    # Returns whether *fd* is a terminal.
    def tty? : Bool
      LibC.isatty(@fd) == 1
    end

    protected def unbuffered_read(slice : Bytes) : Int32
      check_open
      direct do |kind|
        ret = kind.socket? ? LibC.recv(@fd, slice, slice.size, LibXev::MSG_DONTWAIT) : LibC.read(@fd, slice, slice.size)
        return ret.to_i32 if ret >= 0
        errno = Errno.value
        fail(Result.new(Op::Noop, -errno.value), "read", "Read timed out") unless errno.eagain? || errno.eintr?
      end
      args = {@fd, slice, @read_timeout}
      result = @runner.await(@group, pointerof(args)) { |l, c, cb, a| l.read(c, *a.value, &cb) }
      return result.raw if result.raw >= 0
      fail(result, "read", "Read timed out")
    end

    protected def unbuffered_write(slice : Bytes) : Nil
      check_open
      until slice.empty?
        written = direct do |kind|
          ret = if kind.socket?
                  LibC.send(@fd, slice, slice.size, LibXev::MSG_DONTWAIT | LibXev::MSG_NOSIGNAL)
                else
                  LibC.write(@fd, slice, slice.size)
                end
          next ret.to_i32 if ret >= 0
          errno = Errno.value
          fail(Result.new(Op::Noop, -errno.value), "write", "Write timed out") unless errno.eagain? || errno.eintr?
        end
        unless written
          args = {@fd, slice, @write_timeout}
          result = @runner.await(@group, pointerof(args)) { |l, c, cb, a| l.write(c, *a.value, &cb) }
          fail(result, "write", "Write timed out") if result.raw < 0
          written = result.raw
        end
        slice += written
      end
    end

    # Sends *size* bytes of *file* from *offset* on, or up to its end when
    # *size* is `nil`, without copying them through user space; see
    # sendfile(2). Returns the bytes sent, fewer than *size* only when the
    # file ends first.
    #
    # Data written to the stream before is flushed first. The position of
    # *file* does not move. Raises `IO::TimeoutError` after `#write_timeout`
    # passed in one step, and `IO::Error` when the stream is closed.
    def send_file(file : IO::FileDescriptor, offset : Int64 = 0, size : Int64? = nil) : Int64
      check_open
      raise ArgumentError.new("negative offset") if offset < 0
      raise ArgumentError.new("negative size") if size && size < 0
      flush
      left = size || Math.max(file.info.size - offset, 0_i64)
      sent = 0_i64
      while left > 0
        # sendfile(2) moves at most 0x7ffff000 bytes per call.
        args = {@fd, file.fd, Math.min(left, 0x7ffff000_i64).to_i32, offset + sent, @write_timeout}
        result = @runner.await(@group, pointerof(args)) { |l, c, cb, a| l.sendfile(c, *a.value, &cb) }
        fail(result, "sendfile", "Write timed out") if result.raw < 0
        break if result.raw == 0
        sent += result.raw
        left -= result.raw
      end
      sent
    end

    # Yields how to try the system call directly, unless the stream must
    # always use the runner or is closing. Returns the block's value.
    private def direct(& : Direct -> Int32?) : Int32?
      kind = @direct
      kind = @direct = classify if kind.unknown?
      return if kind.none?
      guard_direct { yield kind }
    end

    private def classify : Direct
      return Direct::None if LibC.fstat(@fd, out stat) != 0
      case stat.st_mode & LibC::S_IFMT
      when LibC::S_IFSOCK
        Direct::Socket
      when LibC::S_IFIFO, LibC::S_IFCHR
        flags = LibC.fcntl(@fd, LibC::F_GETFL)
        flags != -1 && flags & LibC::O_NONBLOCK != 0 ? Direct::Nonblocking : Direct::None
      else
        Direct::None
      end
    end

    protected def unbuffered_flush : Nil
    end

    protected def unbuffered_close : Nil
      return unless @runner.close(@group)
      stop_direct
      return unless @close_fd
      begin
        # After the cancellations above, so no operation sees a reused fd.
        @runner.close(@fd)
      rescue RuntimeError
        LibC.close(@fd)
      end
    end

    protected def unbuffered_rewind : Nil
      check_open
      raise IO::Error.from_errno("Unable to rewind", target: self) if LibC.lseek(@fd, 0, IO::Seek::Set) == -1
    end

    private def shutdown(how : Shutdown) : Nil
      check_open
      args = {@fd, how}
      result = @runner.await(@group, pointerof(args)) { |l, c, cb, a| l.shutdown(c, *a.value, &cb) }
      fail(result, "shutdown", "Shutdown timed out") unless result.ok?
    end

    private def fail(result : Result, op : String, timeout_message : String) : NoReturn
      raise IO::TimeoutError.new(timeout_message) if result.timed_out?
      raise IO::Error.new("Closed stream") if result.canceled? && closed?
      raise IO::Error.from_os_error(op, Errno.new(-result.raw), target: self)
    end

    private def address(&) : ::Socket::Address
      storage = LibC::SockaddrStorage.new
      len = LibC::SocklenT.new(sizeof(LibC::SockaddrStorage))
      sockaddr = pointerof(storage).as(LibC::Sockaddr*)
      raise ::Socket::Error.from_errno("Unable to get socket address") if yield(sockaddr, pointerof(len)) != 0
      ::Socket::Address.from(sockaddr, len)
    end
  end
end

module Xev
  macro finished
    {% if @top_level.has_constant?("OpenSSL") && @top_level.constant("OpenSSL").has_constant?("KTLS") %}
      # The standard library's `OpenSSL::BIO` starts kernel TLS by casting its
      # `IO` to `Socket`, which raises inside OpenSSL for a `Stream` or any
      # other `IO`. Decline kernel TLS for those so TLS stays in user space.
      class ::OpenSSL::BIO
        def self.ctrl(b, cmd, num, ptr)
          if cmd == LibCrypto::CTRL_SET_KTLS || cmd == LibCrypto::CTRL_SET_KTLS_TX_ZEROCOPY_SENDFILE
            unless Box(BIO).unbox(LibCrypto.BIO_get_data(b)).io.is_a?(::Socket)
              return LibCrypto::Long.new(0)
            end
          end
          previous_def
        end
      end
    {% end %}
  end
end
