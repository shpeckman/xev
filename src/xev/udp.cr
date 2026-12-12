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
    include Ops
    include SocketOptions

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
      membership(group, interface, JOIN)
    end

    # Joins multicast group *group* on the interface named *interface*.
    def join_group(group : ::Socket::IPAddress, interface : String) : Nil
      membership(group, SocketOptions.interface_index(interface), JOIN)
    end

    # Leaves multicast group *group*.
    def leave_group(group : ::Socket::IPAddress, interface : Int32 = 0) : Nil
      membership(group, interface, LEAVE)
    end

    # Leaves multicast group *group* on the interface named *interface*.
    def leave_group(group : ::Socket::IPAddress, interface : String) : Nil
      membership(group, SocketOptions.interface_index(interface), LEAVE)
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

    # Socket options and error context of joining or leaving a multicast group.
    private record Membership, ipv4 : Int32, ipv6 : Int32, action : String

    private JOIN  = Membership.new(LibXev::IP_ADD_MEMBERSHIP, LibXev::IPV6_JOIN_GROUP, "join multicast group")
    private LEAVE = Membership.new(LibXev::IP_DROP_MEMBERSHIP, LibXev::IPV6_LEAVE_GROUP, "leave multicast group")

    private def membership(group : ::Socket::IPAddress, interface : Int32, change : Membership) : Nil
      # Distinct variables: a shared one would be a union, and `pointerof`
      # would point at its type id instead of the struct.
      if group.family.inet6?
        mreq6 = LibXev::Ipv6Mreq.new
        mreq6.ipv6mr_multiaddr = group.to_unsafe.as(LibC::SockaddrIn6*).value.sin6_addr
        mreq6.ipv6mr_interface = interface.to_u32
        ret = LibC.setsockopt(fd, LibC::IPPROTO_IPV6, change.ipv6, pointerof(mreq6).as(Void*), sizeof(LibXev::Ipv6Mreq))
      else
        mreq4 = LibXev::IpMreqn.new
        mreq4.imr_multiaddr = group.to_unsafe.as(LibC::SockaddrIn*).value.sin_addr
        mreq4.imr_ifindex = interface
        ret = LibC.setsockopt(fd, LibC::IPPROTO_IP, change.ipv4, pointerof(mreq4).as(Void*), sizeof(LibXev::IpMreqn))
      end
      raise ::Socket::Error.from_errno(change.action) if ret != 0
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
    fd_op read, to: recvmsg, having: buffer

    # Sends *buffer* as one datagram to *address*.
    fd_op write, to: sendmsg, having: buffer

    # Closes the socket; operations still waiting on it stop first.
    fd_op close
  end
end
