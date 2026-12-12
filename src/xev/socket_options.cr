module Xev
  # Socket options shared by `TCP`, `UDP` and `UNIX` watchers. Setters raise
  # `Socket::Error` when the kernel refuses an option.
  #
  # Set `#reuse_port=` and `#ipv6_only=` before `bind`.
  module SocketOptions
    abstract def fd : Int32

    # Returns the index of network interface *name*; raises
    # `Socket::Error` when there is none.
    def self.interface_index(name : String) : Int32
      index = LibXev.if_nametoindex(name.check_no_null_byte)
      raise ::Socket::Error.from_errno("interface #{name}") if index == 0
      index.to_i32
    end

    # Sets integer socket option *name* at *level*, as setsockopt(2).
    def set_option(level : Int32, name : Int32, value : Int32) : Nil
      if LibC.setsockopt(fd, level, name, pointerof(value).as(Void*), sizeof(Int32)) != 0
        raise ::Socket::Error.from_errno("setsockopt")
      end
    end

    # Returns integer socket option *name* at *level*, as getsockopt(2).
    def get_option(level : Int32, name : Int32) : Int32
      value = 0
      len = LibC::SocklenT.new(sizeof(Int32))
      if LibC.getsockopt(fd, level, name, pointerof(value).as(Void*), pointerof(len)) != 0
        raise ::Socket::Error.from_errno("getsockopt")
      end
      value
    end

    # Lets several sockets bind the same address and port; the kernel
    # spreads incoming connections or datagrams across them (SO_REUSEPORT).
    def reuse_port=(value : Bool) : Bool
      set_option(LibC::SOL_SOCKET, LibC::SO_REUSEPORT, value ? 1 : 0)
      value
    end

    def reuse_port? : Bool
      get_option(LibC::SOL_SOCKET, LibC::SO_REUSEPORT) != 0
    end

    # Sets the kernel send buffer size in bytes (SO_SNDBUF).
    def send_buffer_size=(bytes : Int32) : Int32
      set_option(LibC::SOL_SOCKET, LibC::SO_SNDBUF, bytes)
      bytes
    end

    def send_buffer_size : Int32
      get_option(LibC::SOL_SOCKET, LibC::SO_SNDBUF)
    end

    # Sets the kernel receive buffer size in bytes (SO_RCVBUF).
    def recv_buffer_size=(bytes : Int32) : Int32
      set_option(LibC::SOL_SOCKET, LibC::SO_RCVBUF, bytes)
      bytes
    end

    def recv_buffer_size : Int32
      get_option(LibC::SOL_SOCKET, LibC::SO_RCVBUF)
    end

    # Makes an IPv6 socket refuse IPv4-mapped traffic (IPV6_V6ONLY).
    def ipv6_only=(value : Bool) : Bool
      set_option(LibC::IPPROTO_IPV6, LibXev::IPV6_V6ONLY, value ? 1 : 0)
      value
    end

    def ipv6_only? : Bool
      get_option(LibC::IPPROTO_IPV6, LibXev::IPV6_V6ONLY) != 0
    end
  end
end
