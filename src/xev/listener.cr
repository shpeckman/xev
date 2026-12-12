require "wait_group"

module Xev
  # A listening socket whose `#accept` runs on a `Runner` and returns
  # `Stream`s. It is a `Socket::Server`, so `HTTP::Server#bind` and
  # `OpenSSL::SSL::Server` take it.
  #
  # ```
  # runner = Xev::Runner.new
  # server = HTTP::Server.new { |ctx| ctx.response.print "hello" }
  # server.bind Xev::Listener.tcp(runner, "127.0.0.1", 8080)
  # server.listen
  # ```
  #
  # Closing the listener makes the fibers waiting in `#accept?` return `nil`.
  class Listener
    include ::Socket::Server

    # The runner accepting connections.
    getter runner : Runner

    # The listening socket.
    include DirectCalls

    getter fd : Int32

    @group = Runner::Group.new

    # Whether *fd* is nonblocking, so `#accept?` may call `accept4` directly
    # before handing the wait to the runner; `nil` until checked.
    @nonblocking : Bool? = nil

    # Binds a TCP socket to *host* and *port* (`0` picks a free one) and
    # listens on it. With *reuse_port*, several listeners may share the
    # port.
    def self.tcp(runner : Runner, host : String, port : Int32, backlog : Int32 = ::Socket::SOMAXCONN,
                 reuse_port : Bool = false) : self
      error = nil
      runner.resolve(host, port, type: :stream, protocol: :tcp).each do |info|
        tcp = TCP.new(info.ip_address)
        begin
          if reuse_port
            one = 1
            LibC.setsockopt(tcp.fd, LibC::SOL_SOCKET, LibC::SO_REUSEPORT, pointerof(one).as(Void*), sizeof(Int32))
          end
          tcp.bind(info.ip_address)
          tcp.listen(backlog)
          return new(runner, tcp.fd)
        rescue ex : ::Socket::Error
          LibC.close(tcp.fd)
          error = ex
        end
      end
      raise error || ::Socket::BindError.new("No address found for #{host}:#{port}")
    end

    # Opens one listener per runner of *pool*, all on *host* and *port*
    # with `SO_REUSEPORT`; the kernel spreads incoming connections over
    # them. With *port* `0`, they share the port the first one picks.
    def self.tcp(pool : RunnerPool, host : String, port : Int32, backlog : Int32 = ::Socket::SOMAXCONN) : Array(self)
      listeners = Array(self).new(pool.size)
      begin
        pool.each do |runner|
          listeners << tcp(runner, host, port, backlog, reuse_port: true)
          port = listeners.first.local_address.as(::Socket::IPAddress).port if port == 0
        end
      rescue ex
        listeners.each(&.close)
        raise ex
      end
      listeners
    end

    # Binds a Unix socket to *path*, which must not exist yet, and listens on
    # it. `#close` removes *path*.
    def self.unix(runner : Runner, path : String, backlog : Int32 = ::Socket::SOMAXCONN) : self
      unix = UNIX.new
      begin
        unix.bind(path)
        unix.listen(backlog)
      rescue ex
        LibC.close(unix.fd)
        raise ex
      end
      new(runner, unix.fd, path: path)
    end

    # Returns listeners for the listening sockets the service manager passed
    # to this process (systemd socket activation, `LISTEN_FDS`), in the
    # order of the unit's `Listen…=` lines; empty when the process was not
    # socket-activated.
    #
    # The descriptors become close-on-exec and the `LISTEN_*` variables are
    # removed from `ENV`, so child processes do not take them over. Passed
    # descriptors that are not listening stream sockets stay open and are
    # left out.
    def self.activated(runner : Runner) : Array(self)
      listeners = [] of self
      count = ENV["LISTEN_FDS"]?.try(&.to_i?)
      pid = ENV["LISTEN_PID"]?.try(&.to_i64?)
      {"LISTEN_FDS", "LISTEN_PID", "LISTEN_FDNAMES"}.each { |name| ENV.delete(name) }
      return listeners unless count && pid == ::Process.pid
      count.times do |i|
        fd = SD_LISTEN_FDS_START + i
        LibC.fcntl(fd, LibC::F_SETFD, LibC::FD_CLOEXEC)
        listeners << new(runner, fd) if listening?(fd)
      end
      listeners
    end

    # The first descriptor the service manager passes (`SD_LISTEN_FDS_START`).
    private SD_LISTEN_FDS_START = 3

    private def self.listening?(fd : Int32) : Bool
      value = 0
      size = LibC::SocklenT.new(sizeof(Int32))
      LibC.getsockopt(fd, LibC::SOL_SOCKET, LibXev::SO_ACCEPTCONN, pointerof(value), pointerof(size)) == 0 && value != 0
    end

    # Wraps the listening socket *fd*. Unless *close_fd* is `false`,
    # `#close` closes it; then it also removes *path* if given.
    def initialize(@runner : Runner, @fd : Int32, *, @close_fd : Bool = true, @path : String? = nil)
    end

    def closed? : Bool
      @group.closed?
    end

    # Accepts connections and runs *handler* with each in a fiber of its
    # own until the listener is closed; returns once the handlers finished.
    # Each stream is closed when its handler returns.
    #
    # After the listener closed, the handlers still running get *drain* to
    # finish, after which their runner operations are canceled (see
    # `Runner::Scope#cancel`); without *drain* they get unlimited time.
    # An exception in a handler is printed to `STDERR` and ends only that
    # connection; an `#accept?` error cancels all handlers and is raised.
    #
    # ```
    # Process.on_terminate { listener.close }
    # listener.serve(drain: 5.seconds) do |stream|
    #   stream.puts stream.gets
    # end
    # ```
    def serve(drain : Time::Span? = nil, &handler : Stream ->) : Nil
      open = WaitGroup.new
      @runner.scope do |scope|
        while stream = accept?
          open.add
          handle(scope, stream, open, handler)
        end
        if drain
          finished = Channel(Nil).new(1)
          spawn { open.wait; finished.send(nil) }
          select
          when finished.receive
          when timeout(drain)
            scope.cancel
          end
        end
      end
    end

    # Runs *handler* with *stream* in a fiber of *scope*. A method of its
    # own: a block inside the `while` of `#serve` would share `stream` with
    # the loop, which reassigns it.
    private def handle(scope : Runner::Scope, stream : Stream, open : WaitGroup, handler : Stream ->) : Nil
      scope.async do
        handler.call(stream)
      rescue ex
        ex.inspect_with_backtrace(STDERR) unless scope.canceled?
      ensure
        stream.close
        open.done
      end
    end

    # Accepts the next connection, or returns `nil` once the listener is
    # closed.
    def accept? : Stream?
      loop do
        return if closed?
        if fd = accept_direct
          return Stream.new(@runner, fd, sync: true)
        end
        result = @runner.await(@group, pointerof(@fd)) { |l, c, cb, a| l.accept(c, a.value, &cb) }
        return Stream.new(@runner, result.raw, sync: true) if result.ok?
        return if closed?
        case Errno.new(-result.raw)
        when .econnaborted?, .eintr?, .eagain?
          next
        else
          raise ::Socket::Error.from_os_error("accept", Errno.new(-result.raw))
        end
      end
    end

    # Accepts a pending connection on the calling fiber's thread; `nil` when
    # none is pending, the socket is blocking, or the listener is closing.
    private def accept_direct : Int32?
      nonblocking = @nonblocking
      if nonblocking.nil?
        flags = LibC.fcntl(@fd, LibC::F_GETFL)
        nonblocking = @nonblocking = flags != -1 && flags & LibC::O_NONBLOCK != 0
      end
      return unless nonblocking
      guard_direct do
        loop do
          fd = LibC.accept4(@fd, nil, nil, LibC::SOCK_CLOEXEC | LibC::SOCK_NONBLOCK)
          break fd if fd >= 0
          errno = Errno.value
          next if errno.eintr? || errno.econnaborted?
          break if errno.eagain?
          raise ::Socket::Error.from_os_error("accept", errno)
        end
      end
    end

    # Accepts the next connection. Raises `IO::Error` once the listener is
    # closed.
    def accept : Stream
      accept? || raise IO::Error.new("Closed stream")
    end

    # Returns the address the listener is bound to.
    def local_address : ::Socket::Address
      storage = LibC::SockaddrStorage.new
      len = LibC::SocklenT.new(sizeof(LibC::SockaddrStorage))
      sockaddr = pointerof(storage).as(LibC::Sockaddr*)
      raise ::Socket::Error.from_errno("getsockname") if LibC.getsockname(@fd, sockaddr, pointerof(len)) != 0
      ::Socket::Address.from(sockaddr, len)
    end

    # Stops listening; fibers waiting in `#accept?` return `nil`.
    def close : Nil
      return unless @runner.close(@group)
      stop_direct
      return unless @close_fd
      begin
        @runner.close(@fd)
      rescue RuntimeError
        LibC.close(@fd)
      end
      if path = @path
        ::File.delete?(path)
      end
    end
  end
end
