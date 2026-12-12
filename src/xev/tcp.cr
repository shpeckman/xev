module Xev
  # Non-blocking TCP socket driven by a `Loop`.
  #
  # ```
  # server = Xev::TCP.new(Socket::IPAddress.new("127.0.0.1", 0))
  # server.bind(Socket::IPAddress.new("127.0.0.1", 0))
  # server.listen
  # server.accept(loop, c) do |_, _, client|
  #   puts "accepted #{client.fd}" if client.is_a?(Xev::TCP)
  # end
  # ```
  class TCP
    include Ops
    include SocketOptions

    getter fd : Int32

    # Creates a socket for the family of *address*.
    def self.new(address : ::Socket::IPAddress) : self
      fd = LibC.socket(address.family, LibC::SOCK_STREAM | LibC::SOCK_CLOEXEC | LibC::SOCK_NONBLOCK, 0)
      raise ::Socket::Error.from_errno("socket") if fd < 0
      new(fd)
    end

    # Wraps the non-blocking stream socket *fd*.
    def initialize(@fd : Int32)
    end

    # Sends small segments at once instead of coalescing them (TCP_NODELAY).
    def tcp_nodelay=(value : Bool) : Bool
      set_option(LibC::IPPROTO_TCP, LibC::TCP_NODELAY, value ? 1 : 0)
      value
    end

    def tcp_nodelay? : Bool
      get_option(LibC::IPPROTO_TCP, LibC::TCP_NODELAY) != 0
    end

    # Probes idle connections to detect dead peers (SO_KEEPALIVE).
    def keepalive=(value : Bool) : Bool
      set_option(LibC::SOL_SOCKET, LibC::SO_KEEPALIVE, value ? 1 : 0)
      value
    end

    def keepalive? : Bool
      get_option(LibC::SOL_SOCKET, LibC::SO_KEEPALIVE) != 0
    end

    # Enables keepalive: the first probe after *idle*, then one every
    # *interval*, dropping the connection after *count* unanswered probes.
    def keepalive(idle : Time::Span, interval : Time::Span, count : Int32) : Nil
      self.keepalive = true
      set_option(LibC::IPPROTO_TCP, LibXev::TCP_KEEPIDLE, Math.max(idle.total_seconds.to_i, 1))
      set_option(LibC::IPPROTO_TCP, LibXev::TCP_KEEPINTVL, Math.max(interval.total_seconds.to_i, 1))
      set_option(LibC::IPPROTO_TCP, LibXev::TCP_KEEPCNT, count)
    end

    # Binds to *address*, allowing reuse of a recently closed port.
    def bind(address : ::Socket::IPAddress) : Nil
      one = 1
      LibC.setsockopt(@fd, LibC::SOL_SOCKET, LibC::SO_REUSEADDR, pointerof(one).as(Void*), sizeof(Int32))
      if LibC.bind(@fd, address, address.size) != 0
        raise ::Socket::BindError.from_errno("bind #{address}")
      end
    end

    # Starts listening with a queue of *backlog* pending connections.
    def listen(backlog : Int32 = 128) : Nil
      raise ::Socket::Error.from_errno("listen") if LibC.listen(@fd, backlog) != 0
    end

    # Returns the bound address.
    def local_address : ::Socket::IPAddress
      storage = LibC::SockaddrStorage.new
      len = LibC::SocklenT.new(sizeof(LibC::SockaddrStorage))
      if LibC.getsockname(@fd, pointerof(storage).as(LibC::Sockaddr*), pointerof(len)) != 0
        raise ::Socket::Error.from_errno("getsockname")
      end
      ::Socket::IPAddress.from(pointerof(storage).as(LibC::Sockaddr*), len)
    end

    # Accepts one connection; *block* receives the client or the `Error`.
    # `Completion#address` returns the peer.
    #
    # With *multishot*, one submission keeps accepting: *block* runs for
    # every connection while it returns `Action::Rearm`. io_uring on Linux
    # 5.19 or later does this in the kernel; elsewhere the loop rearms.
    def accept(loop : Loop, c : Completion, multishot : Bool = false, &block : Loop, Completion, TCP | Error -> Action?) : Nil
      loop.accept(c, @fd, multishot: multishot) do |l, comp, r|
        block.call(l, comp, (error = r.error) ? error : TCP.new(r.raw))
      end
    end

    # Connects to *address*.
    fd_op connect

    # Reads into *buffer*; `Result#eof?` reports a closed peer.
    fd_op read, to: recv

    # Writes *buffer*; `Result#value` may be shorter than the buffer.
    fd_op write, to: send

    # Appends *buffer* to *queue*; *block* runs once all of it was sent.
    # See `WriteQueue`.
    def queue_write(loop : Loop, queue : WriteQueue, c : Completion, buffer : Bytes, &block : Loop, Completion, Result -> Action?) : Nil
      queue.push(loop, c, Op::Send, @fd, buffer, 0_i64, block)
    end

    # Receives into *buffers* in order.
    fd_op readv

    # Sends *buffers* in order.
    fd_op writev

    # Waits until the socket reports *events*; `Result#value` holds the
    # `PollEvents` that fired.
    fd_op poll

    # Shuts down *how* of the connection.
    fd_op shutdown, how: :write

    # Closes the socket; operations still waiting on it stop first.
    fd_op close
  end
end
