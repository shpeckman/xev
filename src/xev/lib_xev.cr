# :nodoc:
# libc and syscall bindings missing from Crystal's `LibC`.
lib LibXev
  SYS_PIDFD_OPEN = 434

  MSG_NOSIGNAL    = 0x4000
  F_DUPFD_CLOEXEC =   1030
  P_PIDFD         =      3
  WEXITED         =      4
  WNOHANG         =      1
  CLD_EXITED      =      1
  CLD_KILLED      =      2
  CLD_DUMPED      =      3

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

  fun pwrite(fd : LibC::Int, buf : Void*, n : LibC::SizeT, offset : LibC::OffT) : LibC::SSizeT
  fun waitid(idtype : LibC::Int, id : LibC::UInt, info : SiginfoChild*, options : LibC::Int) : LibC::Int
end
