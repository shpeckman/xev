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

    # Connects a TCP socket to *host* and *port* and returns its stream.
    # Raises `Socket::ConnectError` when no address *host* resolves to
    # accepts the connection, each within *connect_timeout*.
    #
    # The addresses are tried as in Happy Eyeballs (RFC 8305), alternating
    # between IPv6 and IPv4: while one attempt has not connected after
    # 250 milliseconds, or as soon as it fails, the next one starts. The
    # first connection wins; the other attempts stop.
    def self.connect(runner : Runner, host : String, port : Int32, connect_timeout : Time::Span? = nil) : self
      addresses = interleave(runner.resolve(host, port, type: :stream, protocol: :tcp))
      case addresses.size
      when 0 then raise ::Socket::ConnectError.new("No address found for #{host}:#{port}")
      when 1 then connect(runner, addresses.first, connect_timeout)
      else        race(runner, addresses, connect_timeout)
      end
    end

    # How long a connection attempt runs alone before the next one starts
    # (RFC 8305 "Connection Attempt Delay").
    private ATTEMPT_DELAY = 250.milliseconds

    # Orders *infos* to alternate between address families, starting with
    # the family of the first (RFC 8305, section 4).
    private def self.interleave(infos : Array(::Socket::Addrinfo)) : Array(::Socket::IPAddress)
      addresses = infos.map(&.ip_address)
      return addresses if addresses.size < 2
      first, second = addresses.partition(&.family.==(addresses.first.family))
      ordered = Array(::Socket::IPAddress).new(addresses.size)
      Math.max(first.size, second.size).times do |i|
        first[i]?.try { |address| ordered << address }
        second[i]?.try { |address| ordered << address }
      end
      ordered
    end

    # Starts connection attempts to *addresses* one after another, each
    # after `ATTEMPT_DELAY` or once the one before failed, and returns the
    # first that connects; raises the last error when all of them fail.
    private def self.race(runner : Runner, addresses : Array(::Socket::IPAddress), connect_timeout : Time::Span?) : self
      outcomes = Channel(self | Exception).new(addresses.size)
      won = Atomic(Bool).new(false)
      winner = nil
      error = nil
      runner.scope do |scope|
        started = 0
        running = 0
        loop do
          if started < addresses.size
            address = addresses[started]
            started += 1
            running += 1
            scope.async { attempt(runner, address, connect_timeout, won, outcomes) }
          end
          break if running == 0
          outcome = if started < addresses.size
                      select
                      when o = outcomes.receive
                        o
                      when timeout(ATTEMPT_DELAY)
                        next
                      end
                    else
                      outcomes.receive
                    end
          running -= 1
          case outcome
          in Stream
            winner = outcome
            scope.cancel
            break
          in Exception
            error = outcome
          end
        end
      end
      winner || raise error || ::Socket::ConnectError.new("Connect failed")
    end

    # Connects to *address* and sends the stream to *outcomes* if it is the
    # first to connect, or closes it; sends the exception when it fails.
    private def self.attempt(runner : Runner, address : ::Socket::IPAddress, connect_timeout : Time::Span?,
                             won : Atomic(Bool), outcomes : Channel(self | Exception)) : Nil
      stream = connect(runner, address, connect_timeout)
      if won.swap(true, :acquire_release)
        stream.close
      else
        outcomes.send(stream)
      end
    rescue ex
      outcomes.send(ex)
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

    # Moves the bytes read from this stream to *other* until this stream
    # reaches end of file, then shuts down the writing side of *other* when
    # it is a socket (`#close_write`); returns the number of bytes moved.
    # The bytes pass through a kernel pipe and are not copied to user space.
    #
    # Both streams must be sockets or nonblocking pipes, else
    # `ArgumentError` is raised. Waits use the `#read_timeout` of this
    # stream and the `#write_timeout` of *other*; failures raise `IO::Error`.
    def splice_to(other : Stream) : Int64
      check_open
      other.check_open
      raise ArgumentError.new("splice_to needs sockets or nonblocking pipes") unless spliceable? && other.spliceable?
      moved = 0_i64
      unless @in_buffer_rem.empty?
        other.write(@in_buffer_rem)
        moved += @in_buffer_rem.size
        @in_buffer_rem = Bytes.empty
      end
      other.flush
      pipe = uninitialized StaticArray(LibC::Int, 2)
      raise IO::Error.from_errno("Could not create pipe") if LibC.pipe2(pipe, LibC::O_CLOEXEC | LibC::O_NONBLOCK) != 0
      begin
        while (count = splice(@fd, pipe[1], SPLICE_CHUNK, PollEvents::In, @read_timeout, "Read timed out")) > 0
          while count > 0
            sent = other.splice(pipe[0], other.fd, count, PollEvents::Out, other.write_timeout, "Write timed out")
            count -= sent
            moved += sent
          end
        end
      ensure
        LibC.close(pipe[0])
        LibC.close(pipe[1])
      end
      other.close_write if other.socket?
      moved
    end

    # Moves the bytes of *a* to *b* and those of *b* to *a* at the same time,
    # each direction like `#splice_to`, until both reached end of file;
    # returns the bytes moved from *a* to *b* and from *b* to *a*.
    #
    # When one direction fails, the other is canceled and the error raised.
    # The streams stay open.
    #
    # ```
    # client = listener.accept
    # upstream = Xev::Stream.connect(runner, "backend.local", 80)
    # Xev::Stream.proxy(client, upstream)
    # ```
    def self.proxy(a : Stream, b : Stream) : {Int64, Int64}
      a.runner.scope do |scope|
        there = scope.async { a.splice_to(b) }
        back = scope.async { b.splice_to(a) }
        {there.await, back.await}
      end
    end

    # The most one splice moves: the default capacity of a pipe.
    private SPLICE_CHUNK = 65536

    protected def spliceable? : Bool
      !direct_kind.none?
    end

    protected def socket? : Bool
      direct_kind.socket?
    end

    private def direct_kind : Direct
      kind = @direct
      kind.unknown? ? (@direct = classify) : kind
    end

    # Splices up to *length* bytes from *fd_in* to *fd_out*, one of which is
    # this stream's fd, waiting for *events* on it while the call would
    # block. Returns the bytes moved, `0` at end of file.
    protected def splice(fd_in : Int32, fd_out : Int32, length : Int32, events : PollEvents,
                         timeout : Time::Span?, timeout_message : String) : Int32
      loop do
        check_open
        ret = guard_direct do
          LibXev.splice(fd_in, Pointer(Int64).null, fd_out, Pointer(Int64).null, length,
            LibXev::SPLICE_F_MOVE | LibXev::SPLICE_F_NONBLOCK)
        end
        raise IO::Error.new("Closed stream", target: self) unless ret
        return ret.to_i32 if ret >= 0
        errno = Errno.value
        next if errno.eintr?
        raise IO::Error.from_os_error("splice", errno, target: self) unless errno.eagain?
        args = {@fd, events, timeout}
        result = @runner.await(@group, pointerof(args)) { |l, c, cb, a| l.poll(c, *a.value, &cb) }
        fail(result, "poll", timeout_message) unless result.ok?
      end
    end

    # Sends file descriptor *fd* to the peer of this Unix stream socket,
    # along with one byte of data; the peer takes it with `#receive_fd`.
    # The descriptor stays open here as well: close it when this process no
    # longer needs it.
    #
    # Data written to the stream before is flushed first. Raises
    # `IO::TimeoutError` after `#write_timeout` and `IO::Error` when the
    # send fails.
    #
    # ```
    # # Hands a listening socket to another process, as for a restart that
    # # keeps accepting connections.
    # control.send_fd(listener)
    # # The other process:
    # listener = Xev::Listener.new(runner, control.receive_fd)
    # ```
    def send_fd(fd : Int32) : Nil
      check_open
      flush
      control = StaticArray(UInt64, 3).new(0_u64) # CMSG_SPACE(sizeof(Int32))
      header = control.to_unsafe.as(LibC::Cmsghdr*)
      header.value.cmsg_len = sizeof(LibC::Cmsghdr) + sizeof(Int32)
      header.value.cmsg_level = LibC::SOL_SOCKET
      header.value.cmsg_type = LibXev::SCM_RIGHTS
      (control.to_unsafe.as(UInt8*) + sizeof(LibC::Cmsghdr)).as(Int32*).value = fd
      byte = 0_u8
      iov = LibC::Iovec.new(iov_base: pointerof(byte).as(Void*), iov_len: 1)
      message = LibC::Msghdr.new(msg_iov: pointerof(iov), msg_iovlen: 1,
        msg_control: control.to_unsafe.as(Void*), msg_controllen: sizeof(StaticArray(UInt64, 3)))
      args = {@fd, pointerof(message), LibXev::MSG_NOSIGNAL, @write_timeout}
      result = @runner.await(@group, pointerof(args)) { |l, c, cb, a| l.sendmsg(c, *a.value, &cb) }
      fail(result, "sendmsg", "Write timed out") unless result.ok?
    end

    # :ditto:
    def send_fd(io : IO::FileDescriptor | ::Socket | Stream | Listener) : Nil
      send_fd(io.fd)
    end

    # Receives a file descriptor `#send_fd` sent from the peer of this Unix
    # stream socket. The caller owns it; it is close-on-exec.
    #
    # The byte that carries the descriptor must be the next one the stream
    # reads: a buffered read that takes it drops the descriptor. Turn off
    # `#read_buffering` on streams that mix data and descriptors.
    #
    # Raises `IO::EOFError` when the peer closed the connection,
    # `IO::TimeoutError` after `#read_timeout`, and `IO::Error` when the
    # byte read carries no descriptor.
    def receive_fd : Int32
      check_open
      control = StaticArray(UInt64, 3).new(0_u64)
      byte = 0_u8
      iov = LibC::Iovec.new(iov_base: pointerof(byte).as(Void*), iov_len: 1)
      message = LibC::Msghdr.new(msg_iov: pointerof(iov), msg_iovlen: 1,
        msg_control: control.to_unsafe.as(Void*), msg_controllen: sizeof(StaticArray(UInt64, 3)))
      args = {@fd, pointerof(message), LibXev::MSG_CMSG_CLOEXEC, @read_timeout}
      result = @runner.await(@group, pointerof(args)) { |l, c, cb, a| l.recvmsg(c, *a.value, &cb) }
      fail(result, "recvmsg", "Read timed out") if result.raw < 0
      raise IO::EOFError.new if result.raw == 0
      header = control.to_unsafe.as(LibC::Cmsghdr*).value
      if message.msg_controllen >= sizeof(LibC::Cmsghdr) + sizeof(Int32) &&
         header.cmsg_level == LibC::SOL_SOCKET && header.cmsg_type == LibXev::SCM_RIGHTS
        return (control.to_unsafe.as(UInt8*) + sizeof(LibC::Cmsghdr)).as(Int32*).value
      end
      raise IO::Error.new("No file descriptor received", target: self)
    end

    # Yields how to try the system call directly, unless the stream must
    # always use the runner or is closing. Returns the block's value.
    private def direct(& : Direct -> Int32?) : Int32?
      kind = direct_kind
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
