module Xev
  # Non-blocking UDP socket driven by a `Loop`.
  #
  # ```
  # udp = Xev::UDP.new(Socket::IPAddress.new("127.0.0.1", 0))
  # udp.bind(Socket::IPAddress.new("127.0.0.1", 0))
  # udp.read(loop, c, Bytes.new(1500)) do |_, comp, result|
  #   puts "#{result.value} bytes from #{comp.address}"
  # end
  # ```
  class UDP
    getter fd : Int32

    # Creates a socket for the family of *address*.
    def self.new(address : ::Socket::IPAddress) : self
      fd = LibC.socket(address.family, LibC::SOCK_DGRAM | LibC::SOCK_CLOEXEC | LibC::SOCK_NONBLOCK, 0)
      raise ::Socket::Error.from_errno("socket") if fd < 0
      new(fd)
    end

    # Wraps the non-blocking datagram socket *fd*.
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

    # Returns the bound address.
    def local_address : ::Socket::IPAddress
      storage = LibC::SockaddrStorage.new
      len = LibC::SocklenT.new(sizeof(LibC::SockaddrStorage))
      if LibC.getsockname(@fd, pointerof(storage).as(LibC::Sockaddr*), pointerof(len)) != 0
        raise ::Socket::Error.from_errno("getsockname")
      end
      ::Socket::IPAddress.from(pointerof(storage).as(LibC::Sockaddr*), len)
    end

    # Receives one datagram into *buffer*; `Completion#address` returns the
    # sender.
    def read(loop : Loop, c : Completion, buffer : Bytes, &block : Loop, Completion, Result -> Action?) : Nil
      loop.recvmsg(c, @fd, buffer, &block)
    end

    # Sends *buffer* as one datagram to *address*.
    def write(loop : Loop, c : Completion, buffer : Bytes, address : ::Socket::IPAddress, &block : Loop, Completion, Result -> Action?) : Nil
      loop.sendmsg(c, @fd, buffer, address, &block)
    end

    # Closes the socket.
    def close(loop : Loop, c : Completion, &block : Loop, Completion, Result -> Action?) : Nil
      loop.close(c, @fd, &block)
    end
  end
end
