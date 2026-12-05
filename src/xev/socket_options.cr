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

  # :nodoc:
  # Options of TCP sockets.
  module TCPOptions
    include SocketOptions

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
  end

  # :nodoc:
  # Options of UDP sockets.
  module UDPOptions
    include SocketOptions

    # Allows sending to broadcast addresses (SO_BROADCAST).
    def broadcast=(value : Bool) : Bool
      set_option(LibC::SOL_SOCKET, LibC::SO_BROADCAST, value ? 1 : 0)
      value
    end

    def broadcast? : Bool
      get_option(LibC::SOL_SOCKET, LibC::SO_BROADCAST) != 0
    end

    # Joins multicast group *group* on the interface with index *interface*,
    # `0` letting the kernel pick.
    def join_group(group : ::Socket::IPAddress, interface : Int32 = 0) : Nil
      membership(group, interface, join: true)
    end

    # Joins multicast group *group* on the interface named *interface*.
    def join_group(group : ::Socket::IPAddress, interface : String) : Nil
      membership(group, SocketOptions.interface_index(interface), join: true)
    end

    # Leaves multicast group *group*.
    def leave_group(group : ::Socket::IPAddress, interface : Int32 = 0) : Nil
      membership(group, interface, join: false)
    end

    # Leaves multicast group *group* on the interface named *interface*.
    def leave_group(group : ::Socket::IPAddress, interface : String) : Nil
      membership(group, SocketOptions.interface_index(interface), join: false)
    end

    # Sets whether this host receives its own multicast datagrams.
    def multicast_loopback=(value : Bool) : Bool
      if ipv6?
        set_option(LibC::IPPROTO_IPV6, LibXev::IPV6_MULTICAST_LOOP, value ? 1 : 0)
      else
        set_option(LibC::IPPROTO_IP, LibXev::IP_MULTICAST_LOOP, value ? 1 : 0)
      end
      value
    end

    # Sends multicast datagrams out of the interface with index *index*;
    # `0` lets the routing table pick.
    def multicast_interface=(index : Int32) : Int32
      if ipv6?
        set_option(LibC::IPPROTO_IPV6, LibXev::IPV6_MULTICAST_IF, index)
      else
        mreq = LibXev::IpMreqn.new
        mreq.imr_ifindex = index
        if LibC.setsockopt(fd, LibC::IPPROTO_IP, LibXev::IP_MULTICAST_IF, pointerof(mreq).as(Void*), sizeof(LibXev::IpMreqn)) != 0
          raise ::Socket::Error.from_errno("setsockopt")
        end
      end
      index
    end

    # Sends multicast datagrams out of the interface named *name*.
    def multicast_interface=(name : String) : String
      self.multicast_interface = SocketOptions.interface_index(name)
      name
    end

    # Sets how many hops multicast datagrams may travel.
    def multicast_hops=(hops : Int32) : Int32
      if ipv6?
        set_option(LibC::IPPROTO_IPV6, LibXev::IPV6_MULTICAST_HOPS, hops)
      else
        set_option(LibC::IPPROTO_IP, LibXev::IP_MULTICAST_TTL, hops)
      end
      hops
    end

    private def ipv6? : Bool
      storage = LibC::SockaddrStorage.new
      len = LibC::SocklenT.new(sizeof(LibC::SockaddrStorage))
      LibC.getsockname(fd, pointerof(storage).as(LibC::Sockaddr*), pointerof(len))
      storage.ss_family == LibC::AF_INET6
    end

    private def membership(group : ::Socket::IPAddress, interface : Int32, join : Bool) : Nil
      # Distinct variables: a shared one would be a union, and `pointerof`
      # would point at its type id instead of the struct.
      if group.family.inet6?
        mreq6 = LibXev::Ipv6Mreq.new
        mreq6.ipv6mr_multiaddr = group.to_unsafe.as(LibC::SockaddrIn6*).value.sin6_addr
        mreq6.ipv6mr_interface = interface.to_u32
        name = join ? LibXev::IPV6_JOIN_GROUP : LibXev::IPV6_LEAVE_GROUP
        ret = LibC.setsockopt(fd, LibC::IPPROTO_IPV6, name, pointerof(mreq6).as(Void*), sizeof(LibXev::Ipv6Mreq))
      else
        mreq4 = LibXev::IpMreqn.new
        mreq4.imr_multiaddr = group.to_unsafe.as(LibC::SockaddrIn*).value.sin_addr
        mreq4.imr_ifindex = interface
        name = join ? LibXev::IP_ADD_MEMBERSHIP : LibXev::IP_DROP_MEMBERSHIP
        ret = LibC.setsockopt(fd, LibC::IPPROTO_IP, name, pointerof(mreq4).as(Void*), sizeof(LibXev::IpMreqn))
      end
      raise ::Socket::Error.from_errno(join ? "join multicast group" : "leave multicast group") if ret != 0
    end
  end
end
