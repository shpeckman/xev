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
    def accept(loop : Loop, c : Completion, &block : Loop, Completion, TCP | Error -> Action?) : Nil
      loop.accept(c, @fd) do |l, comp, r|
        block.call(l, comp, (error = r.error) ? error : TCP.new(r.raw))
      end
    end

    # Connects to *address*.
    def connect(loop : Loop, c : Completion, address : ::Socket::IPAddress, &block : Loop, Completion, Result -> Action?) : Nil
      loop.connect(c, @fd, address, &block)
    end

    # Reads into *buffer*; `Result#eof?` reports a closed peer.
    def read(loop : Loop, c : Completion, buffer : Bytes, &block : Loop, Completion, Result -> Action?) : Nil
      loop.recv(c, @fd, buffer, &block)
    end

    # Writes *buffer*; `Result#value` may be shorter than the buffer.
    def write(loop : Loop, c : Completion, buffer : Bytes, &block : Loop, Completion, Result -> Action?) : Nil
      loop.send(c, @fd, buffer, &block)
    end

    # Appends *buffer* to *queue*; *block* runs once all of it was sent.
    # See `WriteQueue`.
    def queue_write(loop : Loop, queue : WriteQueue, c : Completion, buffer : Bytes, &block : Loop, Completion, Result -> Action?) : Nil
      queue.push(loop, c, Op::Send, @fd, buffer, 0_i64, block)
    end

    # Waits until the socket reports *events*; `Result#value` holds the
    # `PollEvents` that fired.
    def poll(loop : Loop, c : Completion, events : PollEvents = :in, &block : Loop, Completion, Result -> Action?) : Nil
      loop.poll(c, @fd, events, &block)
    end

    # Shuts down *how* of the connection.
    def shutdown(loop : Loop, c : Completion, how : Shutdown = :write, &block : Loop, Completion, Result -> Action?) : Nil
      loop.shutdown(c, @fd, how, &block)
    end

    # Closes the socket.
    def close(loop : Loop, c : Completion, &block : Loop, Completion, Result -> Action?) : Nil
      loop.close(c, @fd, &block)
    end
  end
end
