# :nodoc:
# libc and syscall bindings missing from Crystal's `LibC`.
lib LibXev
  SYS_PIDFD_OPEN = 434

  MSG_NOSIGNAL    =     0x4000
  F_DUPFD_CLOEXEC =       1030
  P_PIDFD         =          3
  WEXITED         =          4
  WNOHANG         =          1
  WNOWAIT         = 0x01000000
  CLD_EXITED      =          1
  CLD_KILLED      =          2
  CLD_DUMPED      =          3
  SO_ERROR        =          4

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

  union OpData
    sock : SockData
    msg : MsgData
    timer : TimerData
    target : Void*
  end

  fun pwrite(fd : LibC::Int, buf : Void*, n : LibC::SizeT, offset : LibC::OffT) : LibC::SSizeT
  fun waitid(idtype : LibC::Int, id : LibC::UInt, info : SiginfoChild*, options : LibC::Int) : LibC::Int
end
