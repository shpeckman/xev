module Xev
  # :nodoc:
  # io_uring backend. Every completion maps to one SQE whose user_data is the
  # completion's address; SQEs that do not fit the ring wait in `@overflow`.
  class Backend::Uring < Backend
    @fd : Int32
    @sq_ring : Void*
    @sq_ring_size : LibC::SizeT
    @cq_ring : Void*
    @cq_ring_size : LibC::SizeT
    @sqes : LibUring::Sqe*
    @sqes_size : LibC::SizeT
    @sq_head : UInt32*
    @sq_tail : UInt32*
    @sq_array : UInt32*
    @sq_mask : UInt32
    @sq_entries : UInt32
    @cq_head : UInt32*
    @cq_tail : UInt32*
    @cq_mask : UInt32
    @cqes : LibUring::Cqe*
    @local_tail : UInt32
    @to_submit : UInt32 = 0
    @overflow = Queue.new
    @closed = false

    # Opcodes `#prep` emits; the ring is only used when the kernel has all.
    private REQUIRED_OPS = {
      LibUring::OP_NOP, LibUring::OP_POLL_ADD, LibUring::OP_SENDMSG, LibUring::OP_RECVMSG,
      LibUring::OP_TIMEOUT, LibUring::OP_TIMEOUT_REMOVE, LibUring::OP_ACCEPT,
      LibUring::OP_ASYNC_CANCEL, LibUring::OP_CONNECT, LibUring::OP_CLOSE, LibUring::OP_READ,
      LibUring::OP_WRITE, LibUring::OP_SEND, LibUring::OP_RECV, LibUring::OP_SHUTDOWN,
    }

    # Creates a ring with *entries* submission slots. Returns `nil` when the
    # kernel refuses io_uring (missing, disabled or forbidden) or lacks an
    # opcode or fast poll, which non-blocking fds need to wait instead of
    # failing with `EAGAIN`.
    def self.open(entries : Int32) : self?
      params = LibUring::Params.new
      fd = LibC.syscall(LibUring::SYS_IO_URING_SETUP, entries.to_u32, pointerof(params)).to_i32
      if fd < 0
        errno = Errno.value
        return if errno.enosys? || errno.eperm? || errno.eacces?
        raise RuntimeError.from_os_error("io_uring_setup", errno)
      end
      unless params.features & LibUring::IORING_FEAT_FAST_POLL != 0 && supported?(fd)
        LibC.close(fd)
        return
      end
      new(fd, params)
    end

    @@available : Bool? = nil

    # Returns `true` when `.open` succeeds on this kernel; probes once.
    def self.available? : Bool
      available = @@available
      return available unless available.nil?
      ring = open(2)
      ring.try &.close
      @@available = !ring.nil?
    end

    private def self.supported?(fd : Int32) : Bool
      probe = LibUring::Probe.new
      ret = LibC.syscall(LibUring::SYS_IO_URING_REGISTER, fd, LibUring::IORING_REGISTER_PROBE,
        pointerof(probe), LibUring::PROBE_OPS)
      return false if ret < 0
      REQUIRED_OPS.all? do |op|
        op < probe.ops_len && probe.ops[op].flags & LibUring::IO_URING_OP_SUPPORTED != 0
      end
    end

    private def initialize(@fd : Int32, params : LibUring::Params)
      sq_off = params.sq_off
      cq_off = params.cq_off
      @sq_ring_size = LibC::SizeT.new(sq_off.array) + params.sq_entries * sizeof(UInt32)
      @cq_ring_size = LibC::SizeT.new(cq_off.cqes) + params.cq_entries * sizeof(LibUring::Cqe)
      single = params.features & LibUring::IORING_FEAT_SINGLE_MMAP != 0
      if single
        @sq_ring_size = @cq_ring_size = Math.max(@sq_ring_size, @cq_ring_size)
      end

      @sq_ring = map(@sq_ring_size, LibUring::IORING_OFF_SQ_RING)
      @cq_ring = single ? @sq_ring : map(@cq_ring_size, LibUring::IORING_OFF_CQ_RING)
      @sqes_size = LibC::SizeT.new(params.sq_entries) * sizeof(LibUring::Sqe)
      @sqes = map(@sqes_size, LibUring::IORING_OFF_SQES).as(LibUring::Sqe*)

      sq = @sq_ring.as(UInt8*)
      @sq_head = (sq + sq_off.head).as(UInt32*)
      @sq_tail = (sq + sq_off.tail).as(UInt32*)
      @sq_array = (sq + sq_off.array).as(UInt32*)
      @sq_mask = (sq + sq_off.ring_mask).as(UInt32*).value
      @sq_entries = params.sq_entries
      @local_tail = @sq_tail.value

      cq = @cq_ring.as(UInt8*)
      @cq_head = (cq + cq_off.head).as(UInt32*)
      @cq_tail = (cq + cq_off.tail).as(UInt32*)
      @cq_mask = (cq + cq_off.ring_mask).as(UInt32*).value
      @cqes = (cq + cq_off.cqes).as(LibUring::Cqe*)
    end

    def submit(c : Completion) : Nil
      if @overflow.empty? && (sqe = next_sqe)
        prep(sqe, c)
      else
        @overflow.push(c)
      end
    end

    def tick(loop : Loop, wait : Bool) : Nil
      while !@overflow.empty? && (sqe = next_sqe)
        c = @overflow.pop.not_nil!
        if c.state.adding?
          prep(sqe, c)
        else
          # Canceled while queued: give the slot back.
          @local_tail &-= 1
        end
      end

      min = wait && cq_empty? ? 1_u32 : 0_u32
      Atomic::Ops.store(@sq_tail, @local_tail, :release, volatile: true)
      if @to_submit > 0 || min > 0
        flags = min > 0 ? LibUring::IORING_ENTER_GETEVENTS : 0_u32
        ret = LibC.syscall(LibUring::SYS_IO_URING_ENTER, @fd, @to_submit, min, flags, Pointer(Void).null, 0)
        if ret < 0
          errno = Errno.value
          raise RuntimeError.from_os_error("io_uring_enter", errno) unless errno.eintr? || errno.eagain? || errno.ebusy?
        else
          @to_submit -= Math.min(@to_submit, ret.to_u32)
        end
      end
      reap(loop)
    end

    def close : Nil
      return if @closed
      @closed = true
      LibC.munmap(@sqes.as(Void*), @sqes_size)
      LibC.munmap(@cq_ring, @cq_ring_size) unless @cq_ring == @sq_ring
      LibC.munmap(@sq_ring, @sq_ring_size)
      LibC.close(@fd)
    end

    def finalize
      close
    end

    private def map(size : LibC::SizeT, offset : Int64) : Void*
      ptr = LibC.mmap(nil, size, LibC::PROT_READ | LibC::PROT_WRITE, LibC::MAP_SHARED | LibC::MAP_POPULATE, @fd, offset)
      raise RuntimeError.from_errno("mmap") if ptr == LibC::MAP_FAILED
      ptr
    end

    private def cq_empty? : Bool
      Atomic::Ops.load(@cq_head, :monotonic, volatile: true) == Atomic::Ops.load(@cq_tail, :acquire, volatile: true)
    end

    private def next_sqe : LibUring::Sqe*?
      head = Atomic::Ops.load(@sq_head, :acquire, volatile: true)
      return if @local_tail &- head >= @sq_entries
      index = @local_tail & @sq_mask
      @sq_array[index] = index
      @local_tail &+= 1
      sqe = @sqes + index
      sqe.clear
      sqe
    end

    private def prep(sqe : LibUring::Sqe*, c : Completion) : Nil
      c.state = State::Active
      @to_submit += 1
      s = sqe.value
      s.user_data = c.object_id
      s.fd = c.fd
      buffer = c.buffer
      case c.op
      in .noop?
        s.opcode = LibUring::OP_NOP
      in .accept?
        c.addrlen = LibC::SocklenT.new(sizeof(LibC::SockaddrStorage))
        s.opcode = LibUring::OP_ACCEPT
        s.addr = c.addr_ptr.address
        s.off = c.addrlen_ptr.address
        s.op_flags = c.flags.to_u32!
      in .connect?
        s.opcode = LibUring::OP_CONNECT
        s.addr = c.addr_ptr.address
        s.off = c.addrlen.to_u64
      in .close?
        s.opcode = LibUring::OP_CLOSE
      in .poll?
        s.opcode = LibUring::OP_POLL_ADD
        s.op_flags = c.flags.to_u32!
      in .read?, .pread?
        s.opcode = LibUring::OP_READ
        s = rw(s, buffer, c.op.read? ? UInt64::MAX : c.offset.to_u64!)
      in .write?, .pwrite?
        s.opcode = LibUring::OP_WRITE
        s = rw(s, buffer, c.op.write? ? UInt64::MAX : c.offset.to_u64!)
      in .recv?
        s.opcode = LibUring::OP_RECV
        s = rw(s, buffer, 0_u64)
        s.op_flags = c.flags.to_u32!
      in .send?
        s.opcode = LibUring::OP_SEND
        s = rw(s, buffer, 0_u64)
        s.op_flags = (c.flags | LibXev::MSG_NOSIGNAL).to_u32!
      in .recvmsg?, .sendmsg?
        c.prepare_msg
        s.opcode = c.op.recvmsg? ? LibUring::OP_RECVMSG : LibUring::OP_SENDMSG
        s.addr = c.msg_ptr.address
        s.op_flags = (c.op.sendmsg? ? c.flags | LibXev::MSG_NOSIGNAL : c.flags).to_u32!
      in .shutdown?
        s.opcode = LibUring::OP_SHUTDOWN
        s.len = c.flags.to_u32!
      in .timer?
        s.opcode = LibUring::OP_TIMEOUT
        s.fd = -1
        s.addr = c.deadline_ptr.address
        s.len = 1
        s.op_flags = LibUring::IORING_TIMEOUT_ABS
      in .cancel?
        target = c.target.not_nil!
        s.opcode = target.op.timer? ? LibUring::OP_TIMEOUT_REMOVE : LibUring::OP_ASYNC_CANCEL
        s.fd = -1
        s.addr = target.object_id
      end
      sqe.value = s
    end

    private def rw(s : LibUring::Sqe, buffer : Bytes, offset : UInt64) : LibUring::Sqe
      s.addr = buffer.to_unsafe.address
      s.len = buffer.size.to_u32
      s.off = offset
      s
    end

    private def reap(loop : Loop) : Nil
      head = Atomic::Ops.load(@cq_head, :monotonic, volatile: true)
      tail = Atomic::Ops.load(@cq_tail, :acquire, volatile: true)
      while head != tail
        cqe = @cqes[head & @cq_mask]
        head &+= 1
        Atomic::Ops.store(@cq_head, head, :release, volatile: true)
        loop.complete(Pointer(Void).new(cqe.user_data).as(Completion), cqe.res)
        tail = Atomic::Ops.load(@cq_tail, :acquire, volatile: true) if head == tail
      end
    end
  end
end
