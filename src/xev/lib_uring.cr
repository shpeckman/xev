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

  IORING_FEAT_SINGLE_MMAP     =  1_u32
  IORING_FEAT_FAST_POLL       = 32_u32
  IORING_FEAT_RECVSEND_BUNDLE = 1_u32 << 14
  IORING_FEAT_MIN_TIMEOUT     = 1_u32 << 15

  IORING_SETUP_SQPOLL        = 2_u32
  IORING_SETUP_R_DISABLED    = 1_u32 << 6
  IORING_SETUP_SUBMIT_ALL    = 1_u32 << 7
  IORING_SETUP_COOP_TASKRUN  = 1_u32 << 8
  IORING_SETUP_TASKRUN_FLAG  = 1_u32 << 9
  IORING_SETUP_SINGLE_ISSUER = 1_u32 << 12
  IORING_SETUP_DEFER_TASKRUN = 1_u32 << 13

  IORING_SQ_NEED_WAKEUP = 1_u32
  IORING_SQ_TASKRUN     = 4_u32

  IORING_ENTER_GETEVENTS       =  1_u32
  IORING_ENTER_SQ_WAKEUP       =  2_u32
  IORING_ENTER_EXT_ARG         =  8_u32
  IORING_ENTER_REGISTERED_RING = 16_u32

  IORING_TIMEOUT_ABS = 1_u32

  IORING_REGISTER_BUFFERS      =  0_u32
  IORING_UNREGISTER_BUFFERS    =  1_u32
  IORING_REGISTER_FILES        =  2_u32
  IORING_UNREGISTER_FILES      =  3_u32
  IORING_REGISTER_FILES_UPDATE =  6_u32
  IORING_REGISTER_PROBE        =  8_u32
  IORING_REGISTER_ENABLE_RINGS = 12_u32
  IORING_REGISTER_PBUF_RING    = 22_u32
  IORING_UNREGISTER_PBUF_RING  = 23_u32
  IORING_REGISTER_RING_FDS     = 20_u32
  IORING_UNREGISTER_RING_FDS   = 21_u32
  IORING_REGISTER_NAPI         = 27_u32
  IORING_UNREGISTER_NAPI       = 28_u32
  IO_URING_OP_SUPPORTED        =  1_u16
  PROBE_OPS                    =     64

  IOSQE_FIXED_FILE    =  1_u8
  IOSQE_IO_LINK       =  4_u8
  IOSQE_BUFFER_SELECT = 32_u8

  IORING_CQE_F_BUFFER     =  1_u32
  IORING_CQE_F_MORE       =  2_u32
  IORING_CQE_F_NOTIF      =  8_u32
  IORING_CQE_F_BUF_MORE   = 16_u32
  IORING_CQE_BUFFER_SHIFT =     16

  IORING_POLL_ADD_MULTI   =  1_u32
  IORING_ACCEPT_MULTISHOT =  1_u16
  IORING_RECV_MULTISHOT   =  2_u16
  IORING_RECVSEND_BUNDLE  = 16_u16
  IOU_PBUF_RING_INC       =  2_u16
  IORING_FSYNC_DATASYNC   =  1_u32

  OP_NOP             =  0_u8
  OP_READV           =  1_u8
  OP_WRITEV          =  2_u8
  OP_FSYNC           =  3_u8
  OP_READ_FIXED      =  4_u8
  OP_WRITE_FIXED     =  5_u8
  OP_POLL_ADD        =  6_u8
  OP_SYNC_FILE_RANGE =  8_u8
  OP_SENDMSG         =  9_u8
  OP_RECVMSG         = 10_u8
  OP_TIMEOUT         = 11_u8
  OP_TIMEOUT_REMOVE  = 12_u8
  OP_ACCEPT          = 13_u8
  OP_ASYNC_CANCEL    = 14_u8
  OP_LINK_TIMEOUT    = 15_u8
  OP_CONNECT         = 16_u8
  OP_FALLOCATE       = 17_u8
  OP_OPENAT          = 18_u8
  OP_CLOSE           = 19_u8
  OP_FILES_UPDATE    = 20_u8
  OP_STATX           = 21_u8
  OP_READ            = 22_u8
  OP_WRITE           = 23_u8
  OP_FADVISE         = 24_u8
  OP_SEND            = 26_u8
  OP_RECV            = 27_u8
  OP_OPENAT2         = 28_u8
  OP_SPLICE          = 30_u8
  OP_TEE             = 33_u8
  OP_SHUTDOWN        = 34_u8
  OP_RENAMEAT        = 35_u8
  OP_UNLINKAT        = 36_u8
  OP_MKDIRAT         = 37_u8
  OP_SYMLINKAT       = 38_u8
  OP_LINKAT          = 39_u8
  OP_FSETXATTR       = 41_u8
  OP_SETXATTR        = 42_u8
  OP_FGETXATTR       = 43_u8
  OP_GETXATTR        = 44_u8
  OP_SOCKET          = 45_u8
  OP_SEND_ZC         = 47_u8
  OP_SENDMSG_ZC      = 48_u8
  OP_READ_MULTISHOT  = 49_u8
  OP_FUTEX_WAIT      = 51_u8
  OP_FUTEX_WAKE      = 52_u8
  OP_FTRUNCATE       = 55_u8
  OP_BIND            = 56_u8
  OP_LISTEN          = 57_u8

  # futex2 flags of the futex opcodes: 32-bit word, process-private.
  FUTEX2_SIZE_U32        =            0x02
  FUTEX2_PRIVATE         =             128
  FUTEX_BITSET_MATCH_ANY = 0xffff_ffff_u64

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

  struct GeteventsArg
    sigmask : UInt64
    sigmask_sz : UInt32
    min_wait_usec : UInt32
    ts : UInt64
  end

  struct RsrcUpdate
    offset : UInt32
    resv : UInt32
    data : UInt64
  end

  struct Napi
    busy_poll_to : UInt32
    prefer_busy_poll : UInt8
    opcode : UInt8
    pad : UInt8[2]
    op_param : UInt32
    resv : UInt32
  end

  struct BufReg
    ring_addr : UInt64
    ring_entries : UInt32
    bgid : UInt16
    flags : UInt16
    resv : UInt64[3]
  end

  struct Buf
    addr : UInt64
    len : UInt32
    bid : UInt16
    resv : UInt16
  end

  struct KernelTimespec
    tv_sec : Int64
    tv_nsec : Int64
  end
end
