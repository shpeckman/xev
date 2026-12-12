# :nodoc:
# libc and syscall bindings missing from Crystal's `LibC`.
lib LibXev
  SYS_PIDFD_OPEN =   434
  MFD_CLOEXEC    = 1_u32

  MSG_DONTWAIT     =       0x40
  RWF_NOWAIT       =       0x08
  MSG_NOSIGNAL     =     0x4000
  MSG_CMSG_CLOEXEC = 0x40000000
  SCM_RIGHTS       =          1
  SO_ACCEPTCONN    =         30
  F_DUPFD_CLOEXEC  =       1030
  P_PIDFD          =          3
  WEXITED          =          4
  WNOHANG          =          1
  WNOWAIT          = 0x01000000
  CLD_EXITED       =          1
  CLD_KILLED       =          2
  CLD_DUMPED       =          3
  SO_ERROR         =          4
  SO_TYPE          =          3
  SO_DOMAIN        =         39
  MSG_PEEK         =          2

  SYS_OPENAT    = 257
  SYS_MKDIRAT   = 258
  SYS_UNLINKAT  = 263
  SYS_RENAMEAT2 = 316
  SYS_STATX     = 332
  SYS_FUTEX     = 202
  SYS_OPENAT2   = 437

  FUTEX_WAIT_PRIVATE =   128
  FUTEX_WAKE_PRIVATE =   129
  MSG_WAITALL        = 0x100

  AT_FDCWD            =       -100
  AT_SYMLINK_NOFOLLOW =      0x100
  AT_REMOVEDIR        =      0x200
  AT_SYMLINK_FOLLOW   =      0x400
  AT_EMPTY_PATH       =     0x1000
  STATX_BASIC_STATS   = 0x07ff_u32
  STATX_BTIME         = 0x0800_u32

  SPLICE_F_MOVE     = 1_u32
  SPLICE_F_NONBLOCK = 2_u32

  IN_NONBLOCK =    0o4000
  IN_CLOEXEC  = 0o2000000

  TCP_KEEPIDLE  = 4
  TCP_KEEPINTVL = 5
  TCP_KEEPCNT   = 6

  IP_MULTICAST_IF    = 32
  IP_MULTICAST_TTL   = 33
  IP_MULTICAST_LOOP  = 34
  IP_ADD_MEMBERSHIP  = 35
  IP_DROP_MEMBERSHIP = 36

  IPV6_MULTICAST_IF   = 17
  IPV6_MULTICAST_HOPS = 18
  IPV6_MULTICAST_LOOP = 19
  IPV6_JOIN_GROUP     = 20
  IPV6_LEAVE_GROUP    = 21
  IPV6_V6ONLY         = 26

  # struct ip_mreqn, which Linux accepts for IP_ADD_MEMBERSHIP.
  struct IpMreqn
    imr_multiaddr : LibC::InAddr
    imr_address : LibC::InAddr
    imr_ifindex : Int32
  end

  struct Ipv6Mreq
    ipv6mr_multiaddr : LibC::In6Addr
    ipv6mr_interface : UInt32
  end

  struct StatxTimestamp
    tv_sec : Int64
    tv_nsec : UInt32
    __reserved : Int32
  end

  struct Statx
    stx_mask : UInt32
    stx_blksize : UInt32
    stx_attributes : UInt64
    stx_nlink : UInt32
    stx_uid : UInt32
    stx_gid : UInt32
    stx_mode : UInt16
    __spare0 : UInt16
    stx_ino : UInt64
    stx_size : UInt64
    stx_blocks : UInt64
    stx_attributes_mask : UInt64
    stx_atime : StatxTimestamp
    stx_btime : StatxTimestamp
    stx_ctime : StatxTimestamp
    stx_mtime : StatxTimestamp
    stx_rdev_major : UInt32
    stx_rdev_minor : UInt32
    stx_dev_major : UInt32
    stx_dev_minor : UInt32
    __spare2 : UInt64[14]
  end

  struct InotifyEvent
    wd : Int32
    mask : UInt32
    cookie : UInt32
    len : UInt32
  end

  struct Utsname
    sysname : UInt8[65]
    nodename : UInt8[65]
    release : UInt8[65]
    version : UInt8[65]
    machine : UInt8[65]
    domainname : UInt8[65]
  end

  struct SiginfoChild
    si_signo : Int32
    si_errno : Int32
    si_code : Int32
    __pad0 : Int32
    si_pid : Int32
    si_uid : UInt32
    si_status : Int32
    __pad1 : StaticArray(Int32, 25)
  end

  # Per-operation fields of a `Xev::Completion`; its operation picks the
  # member. Pointers stored here stay GC-reachable because the collector
  # scans completions conservatively.

  # Socket address of `Accept`, `Connect`, `Recvmsg` and `Sendmsg`. *name*
  # points to a caller address too large for *addr*, else it is null.
  struct SockData
    addr : LibC::SockaddrIn6
    addrlen : LibC::SocklenT
    name : LibC::Sockaddr*
  end

  # `Recvmsg`/`Sendmsg`: the msghdr built over the buffer, or the
  # caller-owned *message* when not null.
  struct MsgData
    sock : SockData
    iov : LibC::Iovec
    msg : LibC::Msghdr
    message : LibC::Msghdr*
  end

  # `Timer`: absolute deadline, pending reset and timer heap links.
  struct TimerData
    deadline : LibUring::KernelTimespec
    reset : LibUring::KernelTimespec
    reset_pending : Bool
    heap_child : Void*
    heap_sibling : Void*
    heap_prev : Void*
  end

  # File system operations: *path* and, for a rename, *path2*; null
  # terminated strings the completion keeps alive.
  struct FsData
    path : UInt8*
    path2 : UInt8*
    dirfd2 : Int32
    mode : UInt32
  end

  # `open` with resolve flags: the argument of openat2(2).
  struct OpenHow
    flags : UInt64
    mode : UInt64
    resolve : UInt64
  end

  # `Splice`, `Tee` and `Sendfile`: the output side and the byte count.
  struct SpliceData
    fd_out : Int32
    len : UInt32
    off_out : Int64
  end

  # Reads that pick their buffer from a `Xev::BufferRing`.
  struct RingData
    ring : Void*
    bid : Int32
  end

  # `Work`: the task proc split into its function and closure pointers.
  struct WorkData
    fn : Void*
    closure : Void*
  end

  # `Socket`: the arguments of `socket(2)`.
  struct SocketData
    family : Int32
    type : Int32
    protocol : Int32
  end

  union OpData
    sock : SockData
    msg : MsgData
    timer : TimerData
    fs : FsData
    splice : SpliceData
    ring : RingData
    work : WorkData
    socket : SocketData
    target : Void*
    futex : UInt32*
    len : Int64
  end

  struct Pollfd
    fd : LibC::Int
    events : LibC::Short
    revents : LibC::Short
  end

  fun preadv2(fd : LibC::Int, iov : LibC::Iovec*, iovcnt : LibC::Int, offset : LibC::OffT, flags : LibC::Int) : LibC::SSizeT
  fun fallocate(fd : LibC::Int, mode : LibC::Int, offset : LibC::OffT, len : LibC::OffT) : LibC::Int
  fun pwritev2(fd : LibC::Int, iov : LibC::Iovec*, iovcnt : LibC::Int, offset : LibC::OffT, flags : LibC::Int) : LibC::SSizeT
  fun poll(fds : Pollfd*, nfds : LibC::ULong, timeout : LibC::Int) : LibC::Int
  fun inotify_init1(flags : LibC::Int) : LibC::Int
  fun inotify_add_watch(fd : LibC::Int, path : LibC::Char*, mask : UInt32) : LibC::Int
  fun inotify_rm_watch(fd : LibC::Int, wd : LibC::Int) : LibC::Int
  fun splice(fd_in : LibC::Int, off_in : Int64*, fd_out : LibC::Int, off_out : Int64*, len : LibC::SizeT, flags : LibC::UInt) : LibC::SSizeT
  fun tee(fd_in : LibC::Int, fd_out : LibC::Int, len : LibC::SizeT, flags : LibC::UInt) : LibC::SSizeT
  fun linkat(olddirfd : LibC::Int, oldpath : LibC::Char*, newdirfd : LibC::Int, newpath : LibC::Char*, flags : LibC::Int) : LibC::Int
  fun symlinkat(target : LibC::Char*, newdirfd : LibC::Int, linkpath : LibC::Char*) : LibC::Int
  fun posix_fadvise(fd : LibC::Int, offset : LibC::OffT, len : LibC::OffT, advice : LibC::Int) : LibC::Int
  fun sync_file_range(fd : LibC::Int, offset : LibC::OffT, nbytes : LibC::OffT, flags : LibC::UInt) : LibC::Int
  fun getxattr(path : LibC::Char*, name : LibC::Char*, value : Void*, size : LibC::SizeT) : LibC::SSizeT
  fun fgetxattr(fd : LibC::Int, name : LibC::Char*, value : Void*, size : LibC::SizeT) : LibC::SSizeT
  fun setxattr(path : LibC::Char*, name : LibC::Char*, value : Void*, size : LibC::SizeT, flags : LibC::Int) : LibC::Int
  fun fsetxattr(fd : LibC::Int, name : LibC::Char*, value : Void*, size : LibC::SizeT, flags : LibC::Int) : LibC::Int
  fun sendfile(out_fd : LibC::Int, in_fd : LibC::Int, offset : Int64*, count : LibC::SizeT) : LibC::SSizeT
  fun uname(buf : Utsname*) : LibC::Int
  fun if_nametoindex(ifname : LibC::Char*) : LibC::UInt
  fun pwrite(fd : LibC::Int, buf : Void*, n : LibC::SizeT, offset : LibC::OffT) : LibC::SSizeT
  fun waitid(idtype : LibC::Int, id : LibC::UInt, info : SiginfoChild*, options : LibC::Int) : LibC::Int

  fun memfd_create(name : LibC::Char*, flags : LibC::UInt) : LibC::Int
end
