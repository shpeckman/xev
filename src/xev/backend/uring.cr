module Xev
  # Optional io_uring setup flags for `Loop.new`.
  #
  # Flags the kernel rejects are dropped; `Loop#uring_setup` reports the
  # ones in effect. The epoll backend ignores them.
  @[Flags]
  enum UringSetup : UInt8
    # A kernel thread polls the submission ring, so submitting needs no
    # syscall while it is awake. Costs a busy kernel thread per loop.
    SqPoll
    # Promises that one thread submits; lets the kernel skip locking. The
    # loop must then always run on the same thread, which is the first one
    # to call `Loop#run`, like a `Runner` or the main fiber.
    SingleIssuer
    # Runs completion work only when the loop waits for results, which
    # avoids interrupting the loop's thread. Implies `SingleIssuer`.
    DeferTaskrun
  end

  # :nodoc:
  # io_uring backend. Every completion maps to one SQE whose user_data is the
  # completion's address, plus a linked timeout SQE when it has a timeout;
  # SQEs that do not fit the ring wait in `@overflow`.
  #
  # Tagged user_data values: `0` marks internal SQEs whose result is ignored,
  # `WAKE` the thread pool's eventfd poll, and a completion address with bit
  # 0 set its linked timeout.
  class Backend::Uring < Backend # semcheck:disable GodClass (one io_uring ring and its submission state)
    private WAKE        = 2_u64
    private LINK_BIT    = 1_u64
    private FIXED_FILES =  1024

    @fd : Int32
    @sq_ring : Void*
    @sq_ring_size : LibC::SizeT
    @cq_ring : Void*
    @cq_ring_size : LibC::SizeT
    @sqes : LibUring::Sqe*
    @sqes_size : LibC::SizeT
    @sq_head : UInt32*
    @sq_tail : UInt32*
    @sq_flags : UInt32*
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

    # Setup flags in effect.
    getter setup : UringSetup

    # Opcodes the kernel supports, as a bit mask.
    @ops : UInt64

    # Relative timespecs of linked timeouts, one per SQE slot; the kernel
    # copies them when it consumes the SQE.
    @link_ts : LibUring::KernelTimespec*

    # Completions whose multishot operation the callback stopped; each needs
    # an internal cancel SQE.
    @stops = [] of Completion
    @wake_armed = false
    @disabled : Bool

    # Fixed file table: fd to slot, and free slots.
    @fixed = {} of Int32 => Int32
    @fixed_free = [] of Int32
    @fixed_registered = false
    @fixed_buffers = [] of Bytes
    # The ring's index in the registered ring table of `@ring_thread`, which
    # `io_uring_enter` takes in place of `@fd` to skip the file lookup; the
    # table is per thread. `-1` when unregistered, `-2` when the kernel
    # refused (before 5.18).
    @ring_index = -1
    @wait_count = 1_u32
    @wait_usec = 0_u32
    @features = 0_u32
    @ring_thread : Thread? = nil
    @buffer_rings = [] of BufferRing

    # Opcodes `#prep` emits; the ring is only used when the kernel has all.
    private REQUIRED_OPS = {
      LibUring::OP_NOP, LibUring::OP_POLL_ADD, LibUring::OP_SENDMSG, LibUring::OP_RECVMSG,
      LibUring::OP_TIMEOUT, LibUring::OP_TIMEOUT_REMOVE, LibUring::OP_ACCEPT,
      LibUring::OP_ASYNC_CANCEL, LibUring::OP_CONNECT, LibUring::OP_CLOSE, LibUring::OP_READ,
      LibUring::OP_WRITE, LibUring::OP_SEND, LibUring::OP_RECV, LibUring::OP_SHUTDOWN,
      LibUring::OP_LINK_TIMEOUT,
    }

    # Creates a ring with *entries* submission slots. Returns `nil` when the
    # kernel refuses io_uring (missing, disabled or forbidden) or lacks an
    # opcode or fast poll, which non-blocking fds need to wait instead of
    # failing with `EAGAIN`.
    def self.open(entries : Int32, pool : ThreadPool = ThreadPool.default, setup : UringSetup = UringSetup::None) : self?
      setup |= UringSetup::SingleIssuer if setup.defer_taskrun?
      # Cooperative task work (5.19) skips the interrupt that otherwise
      # tells the loop's thread a completion is ready; the loop enters the
      # kernel to collect them anyway. SQPOLL and DEFER_TASKRUN exclude it.
      coop = !(setup.sq_poll? || setup.defer_taskrun?)
      loop do
        params = LibUring::Params.new
        params.flags = setup_bits(setup)
        params.flags |= LibUring::IORING_SETUP_COOP_TASKRUN | LibUring::IORING_SETUP_TASKRUN_FLAG if coop
        fd = LibC.syscall(LibUring::SYS_IO_URING_SETUP, entries.to_u32, pointerof(params)).to_i32
        if fd < 0
          errno = Errno.value
          return if errno.enosys? || errno.eperm? && setup.none? || errno.eacces?
          if (errno.einval? || errno.eperm?) && !setup.none?
            # Drop the newest flag the kernel may not know and retry.
            setup = if setup.defer_taskrun?
                      setup & ~UringSetup::DeferTaskrun
                    elsif setup.single_issuer?
                      setup & ~UringSetup::SingleIssuer
                    else
                      UringSetup::None
                    end
            coop = !(setup.sq_poll? || setup.defer_taskrun?) if coop
            next
          end
          if errno.einval? && coop
            coop = false
            next
          end
          raise RuntimeError.from_os_error("io_uring_setup", errno)
        end
        ops = supported_ops(fd)
        unless params.features & LibUring::IORING_FEAT_FAST_POLL != 0 && REQUIRED_OPS.all? { |op| ops.bit(op) == 1 }
          LibC.close(fd)
          return
        end
        return new(fd, params, pool, setup, ops)
      end
    end

    private def self.setup_bits(setup : UringSetup) : UInt32
      bits = 0_u32
      bits |= LibUring::IORING_SETUP_SQPOLL if setup.sq_poll?
      bits |= LibUring::IORING_SETUP_SINGLE_ISSUER | LibUring::IORING_SETUP_R_DISABLED if setup.single_issuer?
      bits |= LibUring::IORING_SETUP_DEFER_TASKRUN if setup.defer_taskrun?
      bits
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

    @@kernel : {Int32, Int32}? = nil

    # Returns `true` when the running kernel is at least *major*.*minor*.
    def self.kernel_at_least?(major : Int32, minor : Int32) : Bool
      kernel = @@kernel ||= begin
        uts = LibXev::Utsname.new
        LibXev.uname(pointerof(uts))
        release = String.new(uts.release.to_slice, truncate_at_null: true)
        parts = release.split('.', 3)
        {parts[0]?.try(&.to_i?) || 0, parts[1]?.try(&.to_i?) || 0}
      end
      {kernel[0], kernel[1]} >= {major, minor}
    end

    private def self.supported_ops(fd : Int32) : UInt64
      probe = LibUring::Probe.new
      ret = LibC.syscall(LibUring::SYS_IO_URING_REGISTER, fd, LibUring::IORING_REGISTER_PROBE,
        pointerof(probe), LibUring::PROBE_OPS)
      return 0_u64 if ret < 0
      mask = 0_u64
      Math.min(probe.ops_len.to_i, 64).times do |op|
        mask |= 1_u64 << op if probe.ops[op].flags & LibUring::IO_URING_OP_SUPPORTED != 0
      end
      mask
    end

    private def initialize(@fd : Int32, params : LibUring::Params, pool : ThreadPool, @setup : UringSetup, @ops : UInt64)
      super(pool)
      @disabled = setup.single_issuer?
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
      @sq_flags = (sq + sq_off.flags).as(UInt32*)
      @sq_array = (sq + sq_off.array).as(UInt32*)
      @sq_mask = (sq + sq_off.ring_mask).as(UInt32*).value
      @sq_entries = params.sq_entries
      @features = params.features
      @local_tail = @sq_tail.value
      @link_ts = Pointer(LibUring::KernelTimespec).malloc(params.sq_entries)

      cq = @cq_ring.as(UInt8*)
      @cq_head = (cq + cq_off.head).as(UInt32*)
      @cq_tail = (cq + cq_off.tail).as(UInt32*)
      @cq_mask = (cq + cq_off.ring_mask).as(UInt32*).value
      @cqes = (cq + cq_off.cqes).as(LibUring::Cqe*)
    end

    private def supports?(op : UInt8) : Bool
      @ops.bit(op) == 1
    end

    def submit(c : Completion) : Nil
      if @overflow.empty? && free_sqes >= sqes_needed(c)
        prep(c)
      else
        @overflow.push(c)
      end
    end

    # Links the run of operations from *head* that the kernel can chain on
    # its own, so each starts without a round trip through the loop.
    def submit_chain(head : Completion) : Nil
      count = 0_u32
      node = head
      while (n = node) && (count == 0 || n.held) && linkable?(n)
        count += 1
        node = n.chain_next
      end
      return submit(head) if count < 2 || !@overflow.empty? || free_sqes < count
      n = head
      count.times do |i|
        n.held = false
        prep(n)
        break if i == count - 1
        sqe = @sqes + ((@local_tail &- 1) & @sq_mask)
        s = sqe.value
        s.flags |= LibUring::IOSQE_IO_LINK
        sqe.value = s
        n = n.chain_next.not_nil!
      end
    end

    # Returns `true` when *c* takes exactly one SQE of its own and fails the
    # kernel link the way `Loop#chain` fails the chain.
    private def linkable?(c : Completion) : Bool
      return false if c.failed || c.timeout_ns > 0 || c.ring || c.zerocopy || c.multishot
      op = c.op
      return false if op.timer? || op.cancel? || op.work? || op.sendfile?
      (opcode = optional_opcode(c)).nil? || supports?(opcode)
    end

    def tick(loop : Loop, wait : Bool) : Nil
      enable if @disabled
      flush_stops unless @stops.empty?
      flush_overflow unless @overflow.empty?
      arm_wake if @wake_fd >= 0 && !@wake_armed

      min = wait && cq_empty? ? @wait_count : 0_u32
      Atomic::Ops.store(@sq_tail, @local_tail, :release, volatile: true)
      flags = 0_u32
      flags |= LibUring::IORING_ENTER_GETEVENTS if min > 0 || @setup.defer_taskrun?
      submit = @to_submit
      if @setup.sq_poll?
        # The kernel thread consumes the ring; wake it when it sleeps.
        submit = 0_u32
        if @to_submit > 0 && Atomic::Ops.load(@sq_flags, :acquire, volatile: true) & LibUring::IORING_SQ_NEED_WAKEUP != 0
          flags |= LibUring::IORING_ENTER_SQ_WAKEUP
        end
        @to_submit = 0
      end
      # Cooperative task work posts completions only once the thread enters
      # the kernel; the kernel flags the ring when some wait.
      flags |= LibUring::IORING_ENTER_GETEVENTS if Atomic::Ops.load(@sq_flags, :monotonic, volatile: true) & LibUring::IORING_SQ_TASKRUN != 0
      if submit > 0 || flags != 0
        fd = @fd
        if (index = ring_index) >= 0
          fd = index
          flags |= LibUring::IORING_ENTER_REGISTERED_RING
        end
        ret = if min > 1
                # Waits for *min* completions, or for any once the batch
                # wait elapsed.
                arg = LibUring::GeteventsArg.new(min_wait_usec: @wait_usec)
                LibC.syscall(LibUring::SYS_IO_URING_ENTER, fd, submit, min, flags | LibUring::IORING_ENTER_EXT_ARG,
                  pointerof(arg), sizeof(LibUring::GeteventsArg))
              else
                LibC.syscall(LibUring::SYS_IO_URING_ENTER, fd, submit, min, flags, Pointer(Void).null, 0)
              end
        if ret < 0
          errno = Errno.value
          raise RuntimeError.from_os_error("io_uring_enter", errno) unless errno.eintr? || errno.eagain? || errno.ebusy?
        elsif !@setup.sq_poll?
          @to_submit -= Math.min(@to_submit, ret.to_u32)
        end
      end
      # Timers armed by the callbacks below count from after the wait.
      loop.update_now if min > 0
      reap(loop)
      drain_pool(loop) if @wake_fd >= 0
    end

    # Returns the ring's registered index for the calling thread, registering
    # it on first use; negative when the enter must use `@fd`.
    private def ring_index : Int32
      index = @ring_index
      return index if index == -2 || @ring_thread.same?(Thread.current)
      return -1 if index >= 0 # registered by another thread
      update = LibUring::RsrcUpdate.new
      update.offset = UInt32::MAX # any free slot
      update.data = @fd.to_u64!
      if register(LibUring::IORING_REGISTER_RING_FDS, pointerof(update).as(Void*), 1)
        @ring_thread = Thread.current
        @ring_index = update.offset.to_i32
      else
        @ring_index = -2
      end
    end

    @[NoInline]
    private def flush_stops : Nil
      until @stops.empty? || free_sqes < 1
        stop_sqe(@stops.pop)
      end
    end

    @[NoInline]
    private def flush_overflow : Nil
      while (c = @overflow.peek) && free_sqes >= sqes_needed(c)
        @overflow.pop
        prep(c) if c.state.adding?
      end
    end

    def close : Nil
      return if @closed
      @closed = true
      close_pool
      if @ring_index >= 0 && @ring_thread.same?(Thread.current)
        # Another thread's entry holds the ring open until that thread ends.
        update = LibUring::RsrcUpdate.new
        update.offset = @ring_index.to_u32
        register(LibUring::IORING_UNREGISTER_RING_FDS, pointerof(update).as(Void*), 1)
      end
      LibC.munmap(@sqes.as(Void*), @sqes_size)
      LibC.munmap(@cq_ring, @cq_ring_size) unless @cq_ring == @sq_ring
      LibC.munmap(@sq_ring, @sq_ring_size)
      LibC.close(@fd)
    end

    def finalize
      close
    end

    def register_buffer_ring(ring : BufferRing, incremental : Bool) : Bool
      reg = LibUring::BufReg.new
      reg.ring_addr = ring.ring_address
      reg.ring_entries = ring.count.to_u32
      reg.bgid = ring.group
      reg.flags = LibUring::IOU_PBUF_RING_INC if incremental
      return false unless register(LibUring::IORING_REGISTER_PBUF_RING, pointerof(reg).as(Void*), 1)
      @buffer_rings << ring
      true
    end

    def unregister_buffer_ring(ring : BufferRing) : Nil
      return unless @buffer_rings.delete(ring)
      reg = LibUring::BufReg.new
      reg.bgid = ring.group
      register(LibUring::IORING_UNREGISTER_PBUF_RING, pointerof(reg).as(Void*), 1)
    end

    def register_fd(fd : Int32) : Bool
      return true if @fixed.has_key?(fd)
      unless @fixed_registered
        table = Array(Int32).new(FIXED_FILES, -1)
        return false unless register(LibUring::IORING_REGISTER_FILES, table.to_unsafe.as(Void*), FIXED_FILES.to_u32)
        @fixed_registered = true
        @fixed_free = (0...FIXED_FILES).to_a.reverse!
      end
      return false unless slot = @fixed_free.pop?
      unless update_file(slot, fd)
        @fixed_free << slot
        return false
      end
      @fixed[fd] = slot
      true
    end

    def unregister_fd(fd : Int32) : Bool
      return false unless slot = @fixed.delete(fd)
      update_file(slot, -1)
      @fixed_free << slot
      true
    end

    def register_buffers(buffers : Array(Bytes)) : Bool
      unregister_buffers
      return true if buffers.empty?
      iovs = buffers.map { |b| LibC::Iovec.new(iov_base: b.to_unsafe.as(Void*), iov_len: b.size) }
      return false unless register(LibUring::IORING_REGISTER_BUFFERS, iovs.to_unsafe.as(Void*), iovs.size.to_u32)
      @fixed_buffers = buffers.dup
      true
    end

    def unregister_buffers : Nil
      return if @fixed_buffers.empty?
      register(LibUring::IORING_UNREGISTER_BUFFERS, Pointer(Void).null, 0)
      @fixed_buffers.clear
    end

    def batch_wait(count : Int32, wait : Time::Span) : Bool
      return false if @features & LibUring::IORING_FEAT_MIN_TIMEOUT == 0
      @wait_usec = wait.total_microseconds.clamp(0, UInt32::MAX).to_u32
      @wait_count = @wait_usec == 0 ? 1_u32 : count.clamp(1, @sq_entries.to_i32).to_u32
      true
    end

    def busy_poll(timeout : Time::Span?, prefer : Bool) : Bool
      napi = LibUring::Napi.new
      unless timeout
        return register(LibUring::IORING_UNREGISTER_NAPI, pointerof(napi).as(Void*), 1)
      end
      napi.busy_poll_to = timeout.total_microseconds.clamp(1, UInt32::MAX).to_u32
      napi.prefer_busy_poll = prefer ? 1_u8 : 0_u8
      register(LibUring::IORING_REGISTER_NAPI, pointerof(napi).as(Void*), 1)
    end

    private def update_file(slot : Int32, fd : Int32) : Bool
      fds = StaticArray[fd]
      # struct io_uring_files_update { u32 offset; u32 resv; u64 fds; }
      update = StaticArray[slot.to_u64!, pointerof(fds).address]
      register(LibUring::IORING_REGISTER_FILES_UPDATE, pointerof(update).as(Void*), 1)
    end

    private def register(opcode : UInt32, arg : Void*, count : UInt32) : Bool
      LibC.syscall(LibUring::SYS_IO_URING_REGISTER, @fd, opcode, arg, count) >= 0
    end

    # Enables a ring created disabled, making this thread its submitter.
    private def enable : Nil
      @disabled = false
      unless register(LibUring::IORING_REGISTER_ENABLE_RINGS, Pointer(Void).null, 0)
        raise RuntimeError.from_errno("io_uring_register(ENABLE_RINGS)")
      end
    end

    private def map(size : LibC::SizeT, offset : Int64) : Void*
      ptr = LibC.mmap(nil, size, LibC::PROT_READ | LibC::PROT_WRITE, LibC::MAP_SHARED | LibC::MAP_POPULATE, @fd, offset)
      raise RuntimeError.from_errno("mmap") if ptr == LibC::MAP_FAILED
      ptr
    end

    private def cq_empty? : Bool
      Atomic::Ops.load(@cq_head, :monotonic, volatile: true) == Atomic::Ops.load(@cq_tail, :acquire, volatile: true)
    end

    private def free_sqes : UInt32
      head = Atomic::Ops.load(@sq_head, :acquire, volatile: true)
      @sq_entries - (@local_tail &- head)
    end

    private def timed?(c : Completion) : Bool
      c.timeout_ns > 0 && !c.multishot && !c.failed
    end

    private def sqes_needed(c : Completion) : UInt32
      timed?(c) ? 2_u32 : 1_u32
    end

    # Returns the next SQE slot; callers checked `#free_sqes`.
    private def next_sqe : LibUring::Sqe*
      index = @local_tail & @sq_mask
      @sq_array[index] = index
      @local_tail &+= 1
      @to_submit += 1
      sqe = @sqes + index
      sqe.clear
      sqe
    end

    private def arm_wake : Nil
      return if free_sqes < 1
      sqe = next_sqe
      s = sqe.value
      s.opcode = LibUring::OP_POLL_ADD
      s.fd = @wake_fd
      s.op_flags = PollEvents::In.value.to_u32
      s.len = LibUring::IORING_POLL_ADD_MULTI
      s.user_data = WAKE
      sqe.value = s
      @wake_armed = true
    end

    private def watch_wakeup(fd : Int32) : Nil
      # Armed on the next tick, which follows every submission.
    end

    private def stop_sqe(c : Completion) : Nil
      sqe = next_sqe
      s = sqe.value
      s.opcode = LibUring::OP_ASYNC_CANCEL
      s.fd = -1
      s.addr = c.object_id
      s.user_data = 0_u64
      sqe.value = s
    end

    # Fails *c* without doing I/O: a NOP whose result is replaced by *errno*.
    private def fail(sqe : LibUring::Sqe*, c : Completion, errno : Errno) : Nil
      c.failed = true
      c.task_result = -errno.value
      s = sqe.value
      s.opcode = LibUring::OP_NOP
      s.flags = 0_u8
      s.fd = -1
      sqe.value = s
    end

    # The operations of 1.0 stay in this method and the rest go to
    # `#prep_rare`: a large `prep` stops being inlined into the
    # reap-deliver-rearm path, which costs several percent on busy loops.
    private def prep(c : Completion) : Nil
      op = c.op
      return prep_rare(c) if op >= Op::Splice || c.failed
      c.state = State::Active
      sqe = next_sqe
      s = sqe.value
      s.user_data = c.object_id
      s.fd = c.fd
      buffer = c.buffer
      case op
      when .noop?
        s.opcode = LibUring::OP_NOP
      when .accept?
        s.opcode = LibUring::OP_ACCEPT
        s.op_flags = c.flags.to_u32!
        if c.multishot && Backend::Uring.kernel_at_least?(5, 19)
          s.ioprio = LibUring::IORING_ACCEPT_MULTISHOT
        else
          c.multishot = false
          c.expect_address
          s.addr = c.addr_ptr.address
          s.off = c.addrlen_ptr.address
        end
      when .connect?
        s.opcode = LibUring::OP_CONNECT
        s.addr = c.addr_ptr.address
        s.off = c.addrlen.to_u64
      when .close?
        s.opcode = LibUring::OP_CLOSE
      when .poll?
        s.opcode = LibUring::OP_POLL_ADD
        s.op_flags = c.flags.to_u32!
      when .read?, .pread?
        s.opcode = LibUring::OP_READ
        s = rw(s, buffer, op.read? ? UInt64::MAX : c.offset.to_u64!)
        if c.ring
          sqe.value = s
          select_buffer(sqe, c)
          s = sqe.value
        elsif !@fixed_buffers.empty?
          sqe.value = s
          fixed_buffer(sqe, buffer, LibUring::OP_READ_FIXED)
          s = sqe.value
        end
      when .write?, .pwrite?
        s.opcode = LibUring::OP_WRITE
        s = rw(s, buffer, op.write? ? UInt64::MAX : c.offset.to_u64!)
        unless @fixed_buffers.empty?
          sqe.value = s
          fixed_buffer(sqe, buffer, LibUring::OP_WRITE_FIXED)
          s = sqe.value
        end
      when .recv?
        s.opcode = LibUring::OP_RECV
        s = rw(s, buffer, 0_u64)
        s.op_flags = c.flags.to_u32!
        if c.ring
          sqe.value = s
          select_buffer(sqe, c)
          s = sqe.value
        end
      when .send?
        c.zerocopy = false if c.zerocopy && !supports?(LibUring::OP_SEND_ZC)
        s.opcode = c.zerocopy ? LibUring::OP_SEND_ZC : LibUring::OP_SEND
        s = rw(s, buffer, 0_u64)
        s.op_flags = (c.flags | LibXev::MSG_NOSIGNAL).to_u32!
      when .recvmsg?, .sendmsg?
        c.prepare_msg
        c.zerocopy = false if c.zerocopy && !supports?(LibUring::OP_SENDMSG_ZC)
        s.opcode = op.recvmsg? ? LibUring::OP_RECVMSG : (c.zerocopy ? LibUring::OP_SENDMSG_ZC : LibUring::OP_SENDMSG)
        s.addr = c.msg_ptr.address
        s.op_flags = (op.sendmsg? ? c.flags | LibXev::MSG_NOSIGNAL : c.flags).to_u32!
      when .shutdown?
        s.opcode = LibUring::OP_SHUTDOWN
        s.len = c.flags.to_u32!
      when .timer?
        if expired?(c)
          sqe.value = s
          fail(sqe, c, Errno::ETIME)
          s = sqe.value
        else
          s.opcode = LibUring::OP_TIMEOUT
          s.fd = -1
          s.addr = c.deadline_ptr.address
          s.len = 1
          s.op_flags = LibUring::IORING_TIMEOUT_ABS
        end
      when .cancel?
        target = c.target.not_nil!
        if target.pooled
          sqe.value = s
          fail(sqe, c, Errno::EALREADY)
          s = sqe.value
        else
          s.opcode = target.op.timer? ? LibUring::OP_TIMEOUT_REMOVE : LibUring::OP_ASYNC_CANCEL
          s.fd = -1
          s.addr = target.object_id
        end
      else
        raise "BUG: #{op} in Uring#prep"
      end
      commit(sqe, s, c, op)
    end

    # Whether the deadline of timer *c* passed. The kernel completes such a
    # timeout only after a wake-up round trip of about 10 µs, a no-op at
    # once.
    private def expired?(c : Completion) : Bool
      LibC.clock_gettime(LibC::CLOCK_MONOTONIC, out now)
      at = c.deadline
      at.tv_sec < now.tv_sec || (at.tv_sec == now.tv_sec && at.tv_nsec <= now.tv_nsec)
    end

    @[NoInline]
    private def prep_rare(c : Completion) : Nil
      op = c.op
      return preset(c) if c.failed
      if op.work? || (opcode = optional_opcode(c)) && !supports?(opcode)
        return schedule(c) if op.work? || op.fs? || op.ftruncate? || op.fallocate? || op.futex_wait? || op.fadvise? || op.sync_file_range?
        # Quick system calls: run them here and post the result.
        c.failed = true
        c.task_result = c.perform
        return preset(c)
      end
      c.state = State::Active
      sqe = next_sqe
      s = sqe.value
      s.user_data = c.object_id
      s.fd = c.fd
      buffer = c.buffer
      case op
      when .readv?, .writev?
        s.opcode = op.readv? ? LibUring::OP_READV : LibUring::OP_WRITEV
        s.addr = c.iovec_ptr.address
        s.len = c.iovec_count.to_u32
        s.off = c.offset.to_u64!
      when .ftruncate?
        s.opcode = LibUring::OP_FTRUNCATE
        s.off = c.offset.to_u64!
      when .fallocate?
        s.opcode = LibUring::OP_FALLOCATE
        s.off = c.offset.to_u64!
        s.addr = c.len.to_u64!
        s.len = c.flags.to_u32!
      when .socket?
        sock = c.socket
        s.opcode = LibUring::OP_SOCKET
        s.fd = sock.family
        s.off = (sock.type | LibC::SOCK_CLOEXEC | LibC::SOCK_NONBLOCK).to_u64!
        s.len = sock.protocol.to_u32!
      when .bind?
        s.opcode = LibUring::OP_BIND
        s.addr = c.addr_ptr.address
        s.off = c.addrlen.to_u64
      when .listen?
        s.opcode = LibUring::OP_LISTEN
        s.len = c.flags.to_u32!
      when .futex_wait?, .futex_wake?
        s.opcode = op.futex_wait? ? LibUring::OP_FUTEX_WAIT : LibUring::OP_FUTEX_WAKE
        s.fd = LibUring::FUTEX2_SIZE_U32 | LibUring::FUTEX2_PRIVATE
        s.addr = c.futex.address
        s.off = c.offset.to_u64!
        s.addr3 = LibUring::FUTEX_BITSET_MATCH_ANY
      when .splice?
        sp = c.splice
        s.opcode = LibUring::OP_SPLICE
        s.splice_fd_in = c.fd
        s.addr = c.offset.to_u64!
        s.fd = sp.fd_out
        s.off = sp.off_out.to_u64!
        s.len = sp.len
        s.op_flags = c.flags.to_u32!
      when .sendfile?
        # No sendfile opcode: wait until the socket is writable, then send
        # from the loop's thread.
        c.polling = true
        s.opcode = LibUring::OP_POLL_ADD
        s.fd = c.splice.fd_out
        s.op_flags = PollEvents::Out.value.to_u32
      when .open?
        fs = c.fs
        s.addr = fs.path.address
        if buffer.empty?
          s.opcode = LibUring::OP_OPENAT
          s.len = fs.mode
          s.op_flags = c.flags.to_u32!
        else
          s.opcode = LibUring::OP_OPENAT2
          s.off = buffer.to_unsafe.address
          s.len = buffer.size.to_u32
        end
      when .stat?
        fs = c.fs
        s.opcode = LibUring::OP_STATX
        s.addr = fs.path.address
        s.len = fs.mode
        s.off = buffer.to_unsafe.address
        s.op_flags = c.flags.to_u32!
      when .fsync?
        s.opcode = LibUring::OP_FSYNC
        s.op_flags = c.flags.to_u32!
      when .rename?
        fs = c.fs
        s.opcode = LibUring::OP_RENAMEAT
        s.addr = fs.path.address
        s.len = fs.dirfd2.to_u32!
        s.off = fs.path2.address
        s.op_flags = c.flags.to_u32!
      when .unlink?
        fs = c.fs
        s.opcode = LibUring::OP_UNLINKAT
        s.addr = fs.path.address
        s.op_flags = c.flags.to_u32!
      when .mkdir?
        fs = c.fs
        s.opcode = LibUring::OP_MKDIRAT
        s.addr = fs.path.address
        s.len = fs.mode
      when .link?
        fs = c.fs
        s.opcode = LibUring::OP_LINKAT
        s.addr = fs.path.address
        s.len = fs.dirfd2.to_u32!
        s.off = fs.path2.address
        s.op_flags = c.flags.to_u32!
      when .symlink?
        fs = c.fs
        s.opcode = LibUring::OP_SYMLINKAT
        s.addr = fs.path.address
        s.off = fs.path2.address
      when .fadvise?
        s.opcode = LibUring::OP_FADVISE
        s.off = c.offset.to_u64!
        # Kernels before 6.7 read a 32-bit length from `len`; later ones
        # read `addr` first.
        length = c.len
        if length <= UInt32::MAX
          s.len = length.to_u32!
        else
          s.addr = length.to_u64!
        end
        s.op_flags = c.flags.to_u32!
      when .sync_file_range?
        s.opcode = LibUring::OP_SYNC_FILE_RANGE
        s.off = c.offset.to_u64!
        s.len = c.len.clamp(0, UInt32::MAX).to_u32!
        s.op_flags = c.flags.to_u32!
      when .tee?
        sp = c.splice
        s.opcode = LibUring::OP_TEE
        s.splice_fd_in = c.fd
        s.fd = sp.fd_out
        s.len = sp.len
      when .getxattr?, .setxattr?
        fs = c.fs
        by_path = !fs.path2.null?
        s.opcode = if op.getxattr?
                     by_path ? LibUring::OP_GETXATTR : LibUring::OP_FGETXATTR
                   else
                     by_path ? LibUring::OP_SETXATTR : LibUring::OP_FSETXATTR
                   end
        s.addr = fs.path.address
        s.off = buffer.to_unsafe.address
        s.len = buffer.size.to_u32
        s.op_flags = c.flags.to_u32!
        s.addr3 = fs.path2.address if by_path
      else
        raise "BUG: #{op} reached the io_uring backend"
      end
      commit(sqe, s, c, op)
    end

    # Stores *s* and applies the features that need a second look at it.
    private def commit(sqe : LibUring::Sqe*, s : LibUring::Sqe, c : Completion, op : Op) : Nil # semcheck:disable BigStructByValue (inlined)
      sqe.value = s
      fixed_file(sqe, op) unless @fixed.empty?
      link(sqe, c) if timed?(c)
    end

    @[NoInline]
    private def link(sqe : LibUring::Sqe*, c : Completion) : Nil
      s = sqe.value
      s.flags |= LibUring::IOSQE_IO_LINK
      sqe.value = s
      c.linked = true
      link_timeout(c)
    end

    # Returns the opcode of operations older kernels lack, or `nil`.
    private def optional_opcode(c : Completion) : UInt8?
      case c.op
      when .open?       then c.buffer.empty? ? LibUring::OP_OPENAT : LibUring::OP_OPENAT2
      when .stat?       then LibUring::OP_STATX
      when .rename?     then LibUring::OP_RENAMEAT
      when .unlink?     then LibUring::OP_UNLINKAT
      when .mkdir?      then LibUring::OP_MKDIRAT
      when .ftruncate?  then LibUring::OP_FTRUNCATE
      when .fallocate?  then LibUring::OP_FALLOCATE
      when .socket?     then LibUring::OP_SOCKET
      when .bind?       then LibUring::OP_BIND
      when .listen?     then LibUring::OP_LISTEN
      when .futex_wait? then LibUring::OP_FUTEX_WAIT
      when .futex_wake? then LibUring::OP_FUTEX_WAKE
      when .link?       then LibUring::OP_LINKAT
      when .symlink?    then LibUring::OP_SYMLINKAT
      when .getxattr?   then c.fs.path2.null? ? LibUring::OP_FGETXATTR : LibUring::OP_GETXATTR
      when .setxattr?   then c.fs.path2.null? ? LibUring::OP_FSETXATTR : LibUring::OP_SETXATTR
      end
    end

    # Submits *c*, whose result is already known, as a NOP.
    private def preset(c : Completion) : Nil
      c.state = State::Active
      c.multishot = false
      sqe = next_sqe
      s = sqe.value
      s.opcode = LibUring::OP_NOP
      s.fd = -1
      s.user_data = c.object_id
      sqe.value = s
    end

    private def link_timeout(c : Completion) : Nil
      sqe = next_sqe
      ts = @link_ts + (sqe - @sqes)
      ns = c.timeout_ns
      ts.value = LibUring::KernelTimespec.new(tv_sec: ns // 1_000_000_000, tv_nsec: ns % 1_000_000_000) # semcheck:disable DivModPair (LLVM fuses the division)
      s = sqe.value
      s.opcode = LibUring::OP_LINK_TIMEOUT
      s.fd = -1
      s.addr = ts.address
      s.len = 1
      s.user_data = c.object_id | LINK_BIT
      sqe.value = s
    end

    # Inlined: a call would copy the 64-byte SQE in and out.
    @[AlwaysInline]
    private def rw(s : LibUring::Sqe, buffer : Bytes, offset : UInt64) : LibUring::Sqe # semcheck:disable BigStructByValue (inlined)
      s.addr = buffer.to_unsafe.address
      s.len = buffer.size.to_u32
      s.off = offset
      s
    end

    # Lets the kernel pick the buffer from the completion's `BufferRing`, or
    # takes one in user space when the ring is not registered.
    @[NoInline]
    private def select_buffer(sqe : LibUring::Sqe*, c : Completion) : Nil
      ring = c.buffer_ring.not_nil!
      s = sqe.value
      if ring.kernel?
        s.flags |= LibUring::IOSQE_BUFFER_SELECT
        s.buf_index = ring.group
        s.addr = 0_u64
        s.len = 0_u32
        if c.multishot && c.op.recv? && Backend::Uring.kernel_at_least?(6, 0)
          s.ioprio = LibUring::IORING_RECV_MULTISHOT
        elsif c.multishot && c.op.read? && supports?(LibUring::OP_READ_MULTISHOT)
          s.opcode = LibUring::OP_READ_MULTISHOT
        else
          c.multishot = false
        end
        if ring.bundle? && c.op.recv? && @features & LibUring::IORING_FEAT_RECVSEND_BUNDLE != 0
          s.ioprio |= LibUring::IORING_RECVSEND_BUNDLE
        end
        sqe.value = s
      else
        c.multishot = false
        return fail(sqe, c, Errno::ENOBUFS) unless c.take_ring_buffer
        sqe.value = rw(s, c.buffer, s.off)
      end
    end

    @[NoInline]
    private def fixed_buffer(sqe : LibUring::Sqe*, buffer : Bytes, opcode : UInt8) : Nil
      return if @fixed_buffers.empty? || buffer.empty?
      start = buffer.to_unsafe.address
      stop = start + buffer.size
      @fixed_buffers.each_with_index do |b, i|
        base = b.to_unsafe.address
        if start >= base && stop <= base + b.size
          s = sqe.value
          s.opcode = opcode
          s.buf_index = i.to_u16
          sqe.value = s
          break
        end
      end
    end

    @[NoInline]
    private def fixed_file(sqe : LibUring::Sqe*, op : Op) : Nil
      case op
      when .read?, .pread?, .write?, .pwrite?, .recv?, .send?, .recvmsg?, .sendmsg?,
           .accept?, .connect?, .poll?, .shutdown?, .fsync?, .readv?, .writev?,
           .ftruncate?, .fallocate?, .bind?, .listen?
        s = sqe.value
        if slot = @fixed[s.fd]?
          s.fd = slot
          s.flags |= LibUring::IOSQE_FIXED_FILE
          sqe.value = s
        end
      end
    end

    private def reap(loop : Loop) : Nil
      head = Atomic::Ops.load(@cq_head, :monotonic, volatile: true)
      tail = Atomic::Ops.load(@cq_tail, :acquire, volatile: true)
      while head != tail
        cqe = @cqes[head & @cq_mask]
        head &+= 1
        Atomic::Ops.store(@cq_head, head, :release, volatile: true)
        handle(loop, cqe.user_data, cqe.res, cqe.flags)
        tail = Atomic::Ops.load(@cq_tail, :acquire, volatile: true) if head == tail
      end
    end

    private SPECIAL = Completion::MULTISHOT | Completion::ZEROCOPY | Completion::LINKED |
                      Completion::TIMED_OUT | Completion::FAILED | Completion::POLLING

    private def handle(loop : Loop, user_data : UInt64, res : Int32, flags : UInt32) : Nil
      if user_data > WAKE && user_data & LINK_BIT == 0
        c = Pointer(Void).new(user_data).as(Completion)
        if c.bits & SPECIAL == 0
          loop.complete(c, res, flags)
          return
        end
      end
      handle_rare(loop, user_data, res, flags)
    end

    # Internal CQEs, link timeouts, and completions with more than one CQE.
    @[NoInline]
    private def handle_rare(loop : Loop, user_data : UInt64, res : Int32, flags : UInt32) : Nil
      case user_data
      when 0_u64
        return
      when WAKE
        drain_wakeup
        @wake_armed = false if flags & LibUring::IORING_CQE_F_MORE == 0
        return
      end

      if user_data & LINK_BIT != 0
        c = Pointer(Void).new(user_data & ~LINK_BIT).as(Completion)
        c.linked = false
        c.timed_out = true if res == -Errno::ETIME.value
        finish(loop, c)
        return
      end

      c = Pointer(Void).new(user_data).as(Completion)
      if c.multishot
        multishot(loop, c, res, flags)
      else
        if c.polling && res >= 0
          # Sendfile: the socket is writable.
          res = c.perform
          if res == -Errno::EAGAIN.value && !c.linked && !c.timed_out
            c.state = State::Adding
            submit(c)
            return
          end
        end
        if c.zerocopy && flags & LibUring::IORING_CQE_F_NOTIF != 0
          c.notif_pending = false
        else
          c.notif_pending = true if c.zerocopy && flags & LibUring::IORING_CQE_F_MORE != 0
          c.op_done = true
          c.task_result = res unless c.failed
          # @dup_fd is unused on io_uring; it holds the stashed CQE flags.
          c.dup_fd = flags.to_i32!
        end
        finish(loop, c)
      end
    end

    # Delivers *c* once every CQE of its submission arrived.
    private def finish(loop : Loop, c : Completion) : Nil
      return if c.linked || c.notif_pending || !c.op_done
      res = c.task_result
      res = -Errno::ETIMEDOUT.value if c.timed_out && res == -Errno::ECANCELED.value
      flags = c.dup_fd.to_u32!
      c.dup_fd = -1
      loop.complete(c, res, flags & ~(LibUring::IORING_CQE_F_MORE | LibUring::IORING_CQE_F_NOTIF))
    end

    private def multishot(loop : Loop, c : Completion, res : Int32, flags : UInt32) : Nil
      more = flags & LibUring::IORING_CQE_F_MORE != 0
      if c.stopping
        # The callback stopped: drop the results still in flight.
        LibC.close(res) if c.op.accept? && res >= 0
        if flags & LibUring::IORING_CQE_F_BUFFER != 0
          c.buffer_ring.try &.release((flags >> LibUring::IORING_CQE_BUFFER_SHIFT).to_i32, res, flags)
        end
        loop.complete_stopped(c) unless more
        return
      end
      unless more
        loop.complete(c, res, flags)
        return
      end
      if c.op.accept? && res >= 0
        c.expect_address
        LibC.getpeername(res, c.addr_ptr, c.addrlen_ptr)
      end
      unless loop.complete_more(c, res, flags)
        c.stopping = true
        if free_sqes >= 1
          stop_sqe(c)
        else
          @stops << c
        end
      end
    end
  end
end
