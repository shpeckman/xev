module Xev
  # Non-blocking Unix domain socket driven by a `Loop`, either a stream or
  # a datagram socket.
  #
  # ```
  # server = Xev::UNIX.new
  # server.bind("/tmp/app.sock")
  # server.listen
  # server.accept(loop, c) do |_, _, client|
  #   puts "accepted #{client.fd}" if client.is_a?(Xev::UNIX)
  # end
  # ```
  class UNIX
    include Ops
    include SocketOptions

    getter fd : Int32

    # Creates an unbound socket of *type*: `Socket::Type::STREAM`,
    # `DGRAM` or `SEQPACKET`.
    def self.new(type : ::Socket::Type = :stream) : self
      fd = LibC.socket(LibC::AF_UNIX, type.value | LibC::SOCK_CLOEXEC | LibC::SOCK_NONBLOCK, 0)
      raise ::Socket::Error.from_errno("socket") if fd < 0
      new(fd)
    end

    # Creates a connected pair of sockets of *type*.
    def self.pair(type : ::Socket::Type = :stream) : {UNIX, UNIX}
      fds = uninitialized StaticArray(Int32, 2)
      if LibC.socketpair(LibC::AF_UNIX, type.value | LibC::SOCK_CLOEXEC | LibC::SOCK_NONBLOCK, 0, fds) != 0
        raise ::Socket::Error.from_errno("socketpair")
      end
      {new(fds[0]), new(fds[1])}
    end

    # Wraps the non-blocking Unix socket *fd*.
    def initialize(@fd : Int32)
    end

    # Binds to *path*, which must not exist yet.
    def bind(path : String) : Nil
      bind(::Socket::UNIXAddress.new(path))
    end

    # :ditto:
    def bind(address : ::Socket::UNIXAddress) : Nil
      if LibC.bind(@fd, address.to_unsafe, address.size) != 0
        raise ::Socket::BindError.from_errno("bind #{address.path}")
      end
    end

    # Starts listening with a queue of *backlog* pending connections.
    def listen(backlog : Int32 = 128) : Nil
      raise ::Socket::Error.from_errno("listen") if LibC.listen(@fd, backlog) != 0
    end

    # Returns the bound address.
    def local_address : ::Socket::UNIXAddress
      storage = LibC::SockaddrStorage.new
      len = LibC::SocklenT.new(sizeof(LibC::SockaddrStorage))
      if LibC.getsockname(@fd, pointerof(storage).as(LibC::Sockaddr*), pointerof(len)) != 0
        raise ::Socket::Error.from_errno("getsockname")
      end
      ::Socket::UNIXAddress.from(pointerof(storage).as(LibC::Sockaddr*), len)
    end

    # Accepts one connection; *block* receives the client or the `Error`.
    # `Completion#socket_address` returns the peer. See `Loop#accept` for
    # *multishot*.
    def accept(loop : Loop, c : Completion, multishot : Bool = false, &block : Loop, Completion, UNIX | Error -> Action?) : Nil
      c.wide_address = true
      loop.accept(c, @fd, multishot) do |l, comp, r|
        block.call(l, comp, (error = r.error) ? error : UNIX.new(r.raw))
      end
    end

    # Connects to *path*.
    def connect(loop : Loop, c : Completion, path : String, timeout : Time::Span? = nil, &block : Loop, Completion, Result -> Action?) : Nil
      loop.connect(c, @fd, ::Socket::UNIXAddress.new(path), timeout, &block)
    end

    # Connects to *address*.
    fd_op connect

    # Reads into *buffer*; `Result#eof?` reports a closed peer.
    fd_op read, to: recv

    # Writes *buffer*; `Result#value` may be shorter than the buffer.
    fd_op write, to: send

    # Receives one datagram into *buffer*; `Completion#socket_address`
    # returns the sender, when it is bound.
    def recv_from(loop : Loop, c : Completion, buffer : Bytes, timeout : Time::Span? = nil, &block : Loop, Completion, Result -> Action?) : Nil
      c.wide_address = true
      loop.recvmsg(c, @fd, buffer, timeout: timeout, &block)
    end

    # Sends *buffer* as one datagram to *address*.
    def send_to(loop : Loop, c : Completion, buffer : Bytes, address : ::Socket::UNIXAddress | String,
                timeout : Time::Span? = nil, &block : Loop, Completion, Result -> Action?) : Nil
      address = ::Socket::UNIXAddress.new(address) if address.is_a?(String)
      loop.sendmsg(c, @fd, buffer, address, timeout: timeout, &block)
    end

    # Sends or receives with a caller-owned message, for instance to pass
    # descriptors with `SCM_RIGHTS`; see `Loop#sendmsg` and `Loop#recvmsg`.
    fd_op sendmsg, having: message

    # :ditto:
    fd_op recvmsg, having: message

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
