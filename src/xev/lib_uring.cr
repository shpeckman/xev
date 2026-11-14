# :nodoc:
# Minimal io_uring kernel ABI used by `Xev::Backend::Uring`. Struct layouts
# follow include/uapi/linux/io_uring.h. The SQE is flattened: unions are
# reduced to the member each prepared opcode uses.
lib LibUring
  SYS_IO_URING_SETUP    = 425
  SYS_IO_URING_ENTER    = 426
  SYS_IO_URING_REGISTER = 427

  IORING_OFF_SQ_RING =          0_i64
  IORING_OFF_CQ_RING =  0x8000000_i64
  IORING_OFF_SQES    = 0x10000000_i64

  IORING_FEAT_SINGLE_MMAP =  1_u32
  IORING_ENTER_GETEVENTS  =  1_u32
  IORING_TIMEOUT_ABS      =  1_u32
  IORING_FEAT_FAST_POLL   = 32_u32
  IORING_REGISTER_PROBE   =  8_u32
  IO_URING_OP_SUPPORTED   =  1_u16
  PROBE_OPS               =     64

  OP_NOP            =  0_u8
  OP_POLL_ADD       =  6_u8
  OP_SENDMSG        =  9_u8
  OP_RECVMSG        = 10_u8
  OP_TIMEOUT        = 11_u8
  OP_TIMEOUT_REMOVE = 12_u8
  OP_ACCEPT         = 13_u8
  OP_ASYNC_CANCEL   = 14_u8
  OP_CONNECT        = 16_u8
  OP_CLOSE          = 19_u8
  OP_READ           = 22_u8
  OP_WRITE          = 23_u8
  OP_SEND           = 26_u8
  OP_RECV           = 27_u8
  OP_SHUTDOWN       = 34_u8

  struct SqringOffsets
    head : UInt32
    tail : UInt32
    ring_mask : UInt32
    ring_entries : UInt32
    flags : UInt32
    dropped : UInt32
    array : UInt32
    resv1 : UInt32
    user_addr : UInt64
  end

  struct CqringOffsets
    head : UInt32
    tail : UInt32
    ring_mask : UInt32
    ring_entries : UInt32
    overflow : UInt32
    cqes : UInt32
    flags : UInt32
    resv1 : UInt32
    user_addr : UInt64
  end

  struct Params
    sq_entries : UInt32
    cq_entries : UInt32
    flags : UInt32
    sq_thread_cpu : UInt32
    sq_thread_idle : UInt32
    features : UInt32
    wq_fd : UInt32
    resv : UInt32[3]
    sq_off : SqringOffsets
    cq_off : CqringOffsets
  end

  struct Sqe
    opcode : UInt8
    flags : UInt8
    ioprio : UInt16
    fd : Int32
    off : UInt64
    addr : UInt64
    len : UInt32
    op_flags : UInt32
    user_data : UInt64
    buf_index : UInt16
    personality : UInt16
    splice_fd_in : Int32
    addr3 : UInt64
    pad : UInt64
  end

  struct Cqe
    user_data : UInt64
    res : Int32
    flags : UInt32
  end

  struct ProbeOp
    op : UInt8
    resv : UInt8
    flags : UInt16
    resv2 : UInt32
  end

  struct Probe
    last_op : UInt8
    ops_len : UInt8
    resv : UInt16
    resv2 : UInt32[3]
    ops : ProbeOp[64]
  end

  struct KernelTimespec
    tv_sec : Int64
    tv_nsec : Int64
  end
end
