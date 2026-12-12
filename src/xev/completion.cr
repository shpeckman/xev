module Xev
  # Operation a `Completion` carries out.
  enum Op : UInt8
    Noop
    Accept
    Close
    Connect
    Poll
    Read
    Pread
    Recv
    Recvmsg
    Send
    Sendmsg
    Shutdown
    Write
    Pwrite
    Timer
    Cancel
    Splice
    Sendfile
    Open
    Stat
    Fsync
    Rename
    Unlink
    Mkdir
    Work
    Readv
    Writev
    Ftruncate
    Fallocate
    Socket
    Bind
    Listen
    FutexWait
    FutexWake
    Link
    Symlink
    Fadvise
    SyncFileRange
    Tee
    Getxattr
    Setxattr
    Prepare
    Check
    Idle

    # :nodoc:
    # True for operations whose zero result means end of file.
    def reads? : Bool
      read? || pread? || recv? || recvmsg? || readv?
    end

    # :nodoc:
    # True for operations on an open descriptor, which closing it cancels.
    def uses_fd? : Bool
      !(noop? || close? || timer? || cancel? || work? || socket? || futex_wait? || futex_wake? || fs? || hook?)
    end

    # :nodoc:
    # True for the loop hooks, which never reach the backend.
    def hook? : Bool
      prepare? || check? || idle?
    end

    # :nodoc:
    # True for path operations, which name a file instead of using `@fd`.
    def fs? : Bool
      open? || stat? || rename? || unlink? || mkdir? || link? || symlink? || getxattr? || setxattr?
    end
  end

  # Lifecycle state of a `Completion`.
  enum State : UInt8
    # Idle: the completion may be reused or freed.
    Dead
    # Queued in the loop, not yet started.
    Adding
    # Started and waiting for the result.
    Active
  end

  # Decision a callback returns about its completion.
  #
  # A callback returning `nil` disarms, so blocks that end in an unrelated
  # value stop the completion.
  enum Action : UInt8
    # Stops the completion; it becomes `State::Dead`.
    Disarm
    # Submits the completion again with its current operation.
    Rearm
  end

  # Mode for `Loop#run`.
  enum RunMode : UInt8
    # Processes ready completions and returns without blocking.
    NoWait
    # Blocks until at least one completion finishes.
    Once
    # Runs until no completion is active or the loop is stopped.
    UntilDone
  end

  # Direction for `Loop#shutdown`.
  enum Shutdown : Int32
    Read
    Write
    Both
  end

  # Access pattern hint for `Loop#fadvise`, as in posix_fadvise(2).
  enum Advice : Int32
    Normal
    Random
    Sequential
    WillNeed
    DontNeed
    NoReuse
  end

  # Steps of `Loop#sync_file_range`, as in sync_file_range(2).
  @[Flags]
  enum SyncRange : Int32
    # Waits for earlier writeback of the range to finish first.
    WaitBefore = 1
    # Starts writeback of the dirty pages in the range.
    Write = 2
    # Waits for the writeback of the range to finish.
    WaitAfter = 4
  end

  # Path resolution limits for `Loop#open`, as in openat2(2).
  @[Flags]
  enum Resolve : UInt64
    # Fails on a mount point crossing.
    NoXdev = 0x01
    # Fails on magic links such as `/proc/self/fd/*`.
    NoMagiclinks = 0x02
    # Fails on any symbolic link.
    NoSymlinks = 0x04
    # Fails when the path leaves the starting directory.
    Beneath = 0x08
    # Resolves the path as if the starting directory were the root.
    InRoot = 0x10
    # Fails with `EAGAIN` unless the path resolves from cached entries.
    Cached = 0x20
  end

  # Whether `Loop#setxattr` creates or replaces the attribute.
  enum XattrMode : Int32
    # Creates or replaces.
    Any
    # Fails with `EEXIST` when the attribute exists.
    Create
    # Fails with `ENODATA` when the attribute is missing.
    Replace
  end

  # Readiness events for `Loop#poll`, as in poll(2).
  @[Flags]
  enum PollEvents : Int32
    In    =  0x001
    Pri   =  0x002
    Out   =  0x004
    Err   =  0x008
    Hup   =  0x010
    RdHup = 0x2000
  end

  # Reason a timer completion finished.
  enum TimerTrigger : UInt8
    # The deadline passed.
    Expiration
    # The timer was canceled.
    Cancel
    # The timer failed before it could expire.
    Failure
  end

  # Callback invoked when a completion finishes.
  alias Callback = Proc(Loop, Completion, Result, Action?)

  # Outcome of a finished `Completion`.
  #
  # Both backends report the kernel convention: a non-negative value on
  # success, a negated errno on failure.
  struct Result
    # Kept to 16 bytes so it is passed to callbacks in registers.
    getter op : Op
    @eof : Bool

    # :nodoc:
    getter raw : Int32

    # Start of the ring buffer a read received into, or null.
    @data : UInt8*

    # :nodoc:
    def initialize(@op : Op, @raw : Int32, @eof : Bool = false, @data : UInt8* = Pointer(UInt8).null)
    end

    # Returns `true` when the operation succeeded; an expired timer succeeds.
    def ok? : Bool
      @raw >= 0 || (@op.timer? && @raw == -Errno::ETIME.value)
    end

    # Returns `true` when the operation was canceled.
    def canceled? : Bool
      @raw == -Errno::ECANCELED.value
    end

    # Returns `true` when the operation's *timeout* passed first; its errno
    # is `Errno::ETIMEDOUT`.
    def timed_out? : Bool
      @raw == -Errno::ETIMEDOUT.value
    end

    # Returns `true` when a read reached end of file or the peer closed.
    def eof? : Bool
      @eof
    end

    # Returns the bytes a read with a `BufferRing` received, or `nil` for
    # other operations. The slice belongs to the ring and is only valid
    # until the callback returns.
    def buffer : Bytes?
      Bytes.new(@data, Math.max(@raw, 0)) unless @data.null?
    end

    # Returns the operation's value: bytes transferred, the accepted socket,
    # the returned poll events, or `0`.
    #
    # Raises `IO::EOFError` at end of file and `Error` when the operation
    # failed.
    def value : Int32
      raise IO::EOFError.new if @eof
      raise Error.new(@op, Errno.new(-@raw)) unless ok?
      @raw < 0 ? 0 : @raw
    end

    # Returns the operation's value, or `nil` at end of file or on failure.
    def value? : Int32?
      return if @eof || !ok?
      @raw < 0 ? 0 : @raw
    end

    # Returns the failure's errno, or `nil` when the operation succeeded.
    def errno : Errno?
      Errno.new(-@raw) unless ok?
    end

    # Returns the failure as an `Error`, or `nil` when the operation succeeded.
    def error : Error?
      Error.new(@op, Errno.new(-@raw)) unless ok?
    end

    # Returns why a timer finished.
    def trigger : TimerTrigger
      if ok?
        TimerTrigger::Expiration
      elsif canceled?
        TimerTrigger::Cancel
      else
        TimerTrigger::Failure
      end
    end
  end

  # Unit of work submitted to a `Loop`.
  #
  # A completion holds one operation at a time. The loop keeps it alive while
  # it is queued or active; once its callback disarms it the completion can be
  # reused for another operation. Never reuse an `Active` completion.
  class Completion # semcheck:disable GodClass (one type per libxev API surface)
    getter op : Op = Op::Noop
    getter state : State = State::Dead

    # :nodoc:
    # Bits of `@bits`.
    QUEUED        = 1_u16 << 0
    POOLED        = 1_u16 << 1
    MULTISHOT     = 1_u16 << 2
    STOPPING      = 1_u16 << 3
    LINKED        = 1_u16 << 4
    OP_DONE       = 1_u16 << 5
    TIMED_OUT     = 1_u16 << 6
    ZEROCOPY      = 1_u16 << 7
    NOTIF_PENDING = 1_u16 << 8
    RING          = 1_u16 << 9
    POLLING       = 1_u16 << 10
    FAILED        = 1_u16 << 11
    WIDE_ADDRESS  = 1_u16 << 12
    WATCHED       = 1_u16 << 13
    HELD          = 1_u16 << 14

    # Bits that describe one submission; cleared each time it starts.
    TRANSIENT = STOPPING | LINKED | OP_DONE | TIMED_OUT | NOTIF_PENDING | POLLING | FAILED | WATCHED | HELD

    # Typed declarations are laid out in order: small fields first, the
    # per-operation union last.
    @bits : UInt16 = 0
    @fd : Int32 = -1
    @flags : Int32 = 0
    @dup_fd : Int32 = -1
    @task_result : Int32 = 0
    @offset : Int64 = 0
    @timeout : Int64 = 0
    @buffer : Bytes = Bytes.empty
    @callback : Callback = NOOP

    # Intrusive links: run queue, live list and `Loop#chain`.
    @link : Completion? = nil
    @live_prev : Completion? = nil
    @live_next : Completion? = nil
    @chain_prev : Completion? = nil
    @chain_next : Completion? = nil

    @data : LibXev::OpData = LibXev::OpData.new

    private NOOP = Callback.new { nil.as(Action?) }

    # Returns the peer address of an accepted, connected or datagram
    # completion, or `nil` when the completion holds no IP address.
    def address : ::Socket::IPAddress?
      socket_address.as?(::Socket::IPAddress)
    end

    # Returns the peer address of an accepted, connected or datagram
    # completion as an IP or Unix address, or `nil` when it holds none.
    def socket_address : ::Socket::Address?
      return unless @op.accept? || @op.connect? || @op.recvmsg? || @op.sendmsg?
      return if (@op.recvmsg? || @op.sendmsg?) && !message.null?
      ptr = addr_ptr
      capacity = @data.sock.name.null? || (@op.sendmsg? || @op.connect?) ? addrlen : sizeof(LibC::SockaddrStorage)
      capacity = sizeof(LibC::SockaddrIn6) if @data.sock.name.null?
      len = Math.min(addrlen, LibC::SocklenT.new(capacity))
      return if len < sizeof(LibC::SaFamilyT)
      case ptr.value.sa_family
      when LibC::AF_INET, LibC::AF_INET6
        ::Socket::IPAddress.from(ptr, len)
      when LibC::AF_UNIX
        ::Socket::UNIXAddress.from(ptr, len)
      end
    end

    # Returns the metadata a successful `Loop#stat` read, or `nil` for other
    # operations.
    def stat : Stat?
      return unless @op.stat? && @state.dead? && @buffer.size >= sizeof(LibXev::Statx)
      statx = @buffer.to_unsafe.as(LibXev::Statx*).value
      Stat.new(statx) unless statx.stx_mask == 0
    end

    # Returns `true` when accepts and datagram receives of this completion
    # keep room for Unix socket peer addresses; see `#wide_address=`.
    def wide_address? : Bool
      @bits & WIDE_ADDRESS != 0
    end

    # Makes `Loop#accept` and `Loop#recvmsg` on this completion keep room for
    # a Unix socket peer path, at the cost of an allocation per operation;
    # without it, `#socket_address` returns Unix peer paths cut to 26 bytes.
    # `UNIX` watchers set it. It stays set across operations.
    def wide_address=(value : Bool) : Bool
      @bits = value ? @bits | WIDE_ADDRESS : @bits & ~WIDE_ADDRESS
      value
    end

    # Returns the operation's timeout, or `nil` when it has none.
    def timeout : Time::Span?
      Time::Span.new(nanoseconds: @timeout) if @timeout > 0
    end

    protected property fd, buffer, offset, flags, callback, dup_fd, task_result
    protected property link, live_prev, live_next, chain_prev, chain_next
    protected setter op, state

    protected def timeout_ns : Int64
      @timeout
    end

    {% for bit in %w(queued pooled multishot stopping linked op_done timed_out zerocopy notif_pending ring polling failed watched held) %}
      protected def {{bit.id}} : Bool
        @bits & {{bit.upcase.id}} != 0
      end

      protected def {{bit.id}}=(value : Bool) : Bool
        @bits = value ? @bits | {{bit.upcase.id}} : @bits & ~{{bit.upcase.id}}
        value
      end
    {% end %}

    protected def bits : UInt16
      @bits
    end

    protected def clear_transient : Nil
      @bits &= ~TRANSIENT
    end

    protected def timeout_ns=(timeout : Time::Span?) : Nil
      ns = timeout ? timeout.total_nanoseconds.to_i64 : 0_i64
      raise ArgumentError.new("timeout must be positive") if timeout && ns <= 0
      @timeout = ns
    end

    protected def addrlen : LibC::SocklenT
      @data.sock.addrlen
    end

    protected def addrlen=(len : LibC::SocklenT) : LibC::SocklenT
      @data.sock.addrlen = len
    end

    protected def addr_ptr : LibC::Sockaddr*
      name = @data.sock.name
      name.null? ? pointerof(@data).as(LibC::Sockaddr*) : name
    end

    protected def addrlen_ptr : LibC::SocklenT*
      field(offsetof(LibXev::SockData, @addrlen)).as(LibC::SocklenT*)
    end

    # Sets the address length to the capacity of the address storage before
    # the kernel writes a peer address.
    protected def expect_address : Nil
      size = @data.sock.name.null? ? sizeof(LibC::SockaddrIn6) : sizeof(LibC::SockaddrStorage)
      @data.sock.addrlen = LibC::SocklenT.new(size)
    end

    # Makes the kernel write the peer address into separate storage large
    # enough for a Unix socket path.
    protected def reserve_address : Nil
      @data.sock.name = Pointer(LibC::SockaddrStorage).malloc.as(LibC::Sockaddr*)
    end

    protected def message : LibC::Msghdr*
      @data.msg.message
    end

    protected def message=(message : LibC::Msghdr*) : LibC::Msghdr*
      @data.msg.message = message
    end

    protected def msg_ptr : LibC::Msghdr*
      message = @data.msg.message
      message.null? ? field(offsetof(LibXev::MsgData, @msg)).as(LibC::Msghdr*) : message
    end

    protected def target : Completion?
      ptr = @data.target
      ptr.as(Completion) unless ptr.null?
    end

    protected def target=(c : Completion) : Completion
      @data.target = c.as(Void*)
      c
    end

    protected def deadline : LibUring::KernelTimespec
      @data.timer.deadline
    end

    protected def deadline=(deadline : LibUring::KernelTimespec) : LibUring::KernelTimespec
      @data.timer.deadline = deadline
    end

    protected def deadline_ptr : LibUring::KernelTimespec*
      field(offsetof(LibXev::TimerData, @deadline)).as(LibUring::KernelTimespec*)
    end

    protected def reset : LibUring::KernelTimespec?
      @data.timer.reset if @data.timer.reset_pending
    end

    protected def reset=(reset : LibUring::KernelTimespec?) : LibUring::KernelTimespec?
      @data.timer.reset_pending = !reset.nil?
      @data.timer.reset = reset if reset
      reset
    end

    {% for link in %w(heap_child heap_sibling heap_prev) %}
      protected def {{link.id}} : Completion?
        ptr = @data.timer.{{link.id}}
        ptr.as(Completion) unless ptr.null?
      end

      protected def {{link.id}}=(c : Completion?) : Completion?
        @data.timer.{{link.id}} = c ? c.as(Void*) : Pointer(Void).null
        c
      end
    {% end %}

    protected def fs : LibXev::FsData
      @data.fs
    end

    protected def fs=(fs : LibXev::FsData) : LibXev::FsData
      @data.fs = fs
    end

    protected def splice : LibXev::SpliceData
      @data.splice
    end

    protected def splice=(splice : LibXev::SpliceData) : LibXev::SpliceData
      @data.splice = splice
    end

    protected def socket : LibXev::SocketData
      @data.socket
    end

    protected def socket=(socket : LibXev::SocketData) : LibXev::SocketData
      @data.socket = socket
    end

    protected def futex : UInt32*
      @data.futex
    end

    protected def futex=(address : UInt32*) : UInt32*
      @data.futex = address
    end

    protected def len : Int64
      @data.len
    end

    protected def len=(len : Int64) : Int64
      @data.len = len
    end

    # Returns the descriptor closing which cancels this operation, or `-1`:
    # the socket of a sendfile, else `@fd`.
    protected def live_fd : Int32
      return -1 unless @op.uses_fd?
      @op.sendfile? ? splice.fd_out : @fd
    end

    # Returns iovec storage for the non-empty *buffers* as bytes, reusing
    # the previous vectored operation's storage when it is large enough. The
    # storage is scanned by the GC, so it keeps *buffers* alive.
    protected def iovecs(buffers : Indexable(Bytes)) : Bytes
      raise ArgumentError.new("completion is already active") unless @state.dead?
      count = buffers.count { |b| !b.empty? }
      return Bytes.empty if count == 0
      size = count * sizeof(LibC::Iovec)
      if (@op.readv? || @op.writev?) && @buffer.size >= size
        iov = @buffer.to_unsafe.as(LibC::Iovec*)
      else
        iov = Pointer(LibC::Iovec).malloc(count)
      end
      i = 0
      buffers.each do |b|
        next if b.empty?
        iov[i] = LibC::Iovec.new(iov_base: b.to_unsafe.as(Void*), iov_len: b.size)
        i += 1
      end
      Bytes.new(iov.as(UInt8*), size)
    end

    protected def iovec_ptr : LibC::Iovec*
      @buffer.to_unsafe.as(LibC::Iovec*)
    end

    protected def iovec_count : Int32
      @buffer.size // sizeof(LibC::Iovec)
    end

    # Returns the byte count a vectored operation asks for.
    protected def iovec_total : Int64
      iov = iovec_ptr
      total = 0_i64
      iovec_count.times { |i| total += iov[i].iov_len }
      total
    end

    protected def buffer_ring : BufferRing?
      return unless ring
      ptr = @data.ring.ring
      ptr.as(BufferRing) unless ptr.null?
    end

    protected def buffer_ring=(ring : BufferRing) : BufferRing
      @data.ring.ring = ring.as(Void*)
      @data.ring.bid = -1
      ring
    end

    protected def buffer_id : Int32
      @data.ring.bid
    end

    protected def buffer_id=(bid : Int32) : Int32
      @data.ring.bid = bid
    end

    protected def task : Proc(Int32)
      Proc(Int32).new(@data.work.fn, @data.work.closure)
    end

    protected def task=(task : Proc(Int32)) : Proc(Int32)
      @data.work.fn = task.pointer
      @data.work.closure = task.closure_data
      task
    end

    private def field(offset : Int) : Void*
      (pointerof(@data).as(UInt8*) + offset).as(Void*)
    end

    # Resets the operation fields for a new submission.
    protected def prepare(op : Op, callback : Callback, fd : Int32 = -1, buffer : Bytes = Bytes.empty,
                          offset : Int64 = 0, flags : Int32 = 0) : self
      raise ArgumentError.new("completion is already active") unless @state.dead?
      @op = op
      @callback = callback
      @fd = fd
      @buffer = buffer
      @offset = offset
      @flags = flags
      @dup_fd = -1
      @timeout = 0
      @bits &= QUEUED | POOLED | WIDE_ADDRESS
      @data = LibXev::OpData.new
      self
    end

    # Copies *address* inline, or keeps a pointer to it when it does not fit.
    protected def store_address(address : ::Socket::Address) : Nil
      size = address.size
      ptr = address.to_unsafe
      if size <= sizeof(LibC::SockaddrIn6)
        LibIntrinsics.memcpy(pointerof(@data).as(Void*), ptr.as(Void*), size, false)
      else
        @data.sock.name = ptr
      end
      @data.sock.addrlen = LibC::SocklenT.new(size)
    end

    # Builds the msghdr for `Recvmsg`/`Sendmsg` over `@buffer` and the
    # inline address.
    protected def prepare_msg : Nil
      return unless message.null?
      expect_address if @op.recvmsg?
      iov = field(offsetof(LibXev::MsgData, @iov)).as(LibC::Iovec*)
      iov.value.iov_base = @buffer.to_unsafe.as(Void*)
      iov.value.iov_len = @buffer.size
      msg = LibC::Msghdr.new
      msg.msg_name = addr_ptr.as(Void*)
      msg.msg_namelen = addrlen
      msg.msg_iov = iov
      msg.msg_iovlen = 1
      @data.msg.msg = msg
    end

    # Copies the source address length written by `recvmsg` back.
    protected def finish_msg : Nil
      @data.sock.addrlen = @data.msg.msg.msg_namelen if @op.recvmsg? && message.null?
    end

    # Takes a free buffer of the `BufferRing` for a read in user space.
    # Returns `false` when the ring is empty.
    protected def take_ring_buffer : Bool
      return true if buffer_id >= 0
      ring = buffer_ring.not_nil!
      return false unless bid = ring.take
      self.buffer_id = bid
      @buffer = ring.slot(bid)
      true
    end

    # Performs the operation synchronously with a blocking or ready fd and
    # returns the kernel-convention result. Used by the epoll backend and the
    # thread pool.
    protected def perform : Int32
      fd = @dup_fd >= 0 ? @dup_fd : @fd
      if ring && !take_ring_buffer
        return -Errno::ENOBUFS.value
      end
      ret = case @op
            when .accept?
              expect_address
              LibC.accept4(fd, addr_ptr, addrlen_ptr, @flags).to_i64
            when .connect?
              error = 0
              len = LibC::SocklenT.new(sizeof(Int32))
              r = LibC.getsockopt(fd, LibC::SOL_SOCKET, LibXev::SO_ERROR, pointerof(error).as(Void*), pointerof(len))
              return r < 0 ? -Errno.value.value : -error
            when .read?     then LibC.read(fd, @buffer, @buffer.size).to_i64
            when .pread?    then LibC.pread(fd, @buffer, @buffer.size, @offset).to_i64
            when .recv?     then LibC.recv(fd, @buffer, @buffer.size, @flags).to_i64
            when .write?    then LibC.write(fd, @buffer, @buffer.size).to_i64
            when .pwrite?   then LibXev.pwrite(fd, @buffer, @buffer.size, @offset).to_i64
            when .send?     then LibC.send(fd, @buffer, @buffer.size, @flags | LibXev::MSG_NOSIGNAL).to_i64
            when .recvmsg?  then LibC.recvmsg(fd, msg_ptr, @flags).to_i64
            when .sendmsg?  then LibC.sendmsg(fd, msg_ptr, @flags | LibXev::MSG_NOSIGNAL).to_i64
            when .close?    then LibC.close(fd).to_i64
            when .shutdown? then LibC.shutdown(fd, @flags).to_i64
            when .poll?     then @flags.to_i64
            when .splice?
              sp = @data.splice
              off_in = @offset
              off_out = sp.off_out
              LibXev.splice(fd, off_in < 0 ? Pointer(Int64).null : pointerof(off_in),
                sp.fd_out, off_out < 0 ? Pointer(Int64).null : pointerof(off_out),
                sp.len, @flags.to_u32! | LibXev::SPLICE_F_NONBLOCK).to_i64
            when .sendfile?
              sp = @data.splice
              off = @offset
              LibXev.sendfile(sp.fd_out, fd, off < 0 ? Pointer(Int64).null : pointerof(off), sp.len).to_i64
            when .open?
              f = @data.fs
              if @buffer.empty?
                LibC.syscall(LibXev::SYS_OPENAT, fd, f.path, @flags, f.mode).to_i64
              else
                LibC.syscall(LibXev::SYS_OPENAT2, fd, f.path, @buffer.to_unsafe, @buffer.size).to_i64
              end
            when .stat?
              f = @data.fs
              LibC.syscall(LibXev::SYS_STATX, fd, f.path, @flags, f.mode, @buffer.to_unsafe).to_i64
            when .fsync?
              (@flags & LibUring::IORING_FSYNC_DATASYNC != 0 ? LibC.fdatasync(fd) : LibC.fsync(fd)).to_i64
            when .rename?
              f = @data.fs
              LibC.syscall(LibXev::SYS_RENAMEAT2, fd, f.path, f.dirfd2, f.path2, @flags).to_i64
            when .unlink?
              f = @data.fs
              LibC.syscall(LibXev::SYS_UNLINKAT, fd, f.path, @flags).to_i64
            when .mkdir?
              f = @data.fs
              LibC.syscall(LibXev::SYS_MKDIRAT, fd, f.path, f.mode).to_i64
            when .work?
              return task.call
            when .readv?     then LibXev.preadv2(fd, iovec_ptr, iovec_count, @offset, 0).to_i64
            when .writev?    then LibXev.pwritev2(fd, iovec_ptr, iovec_count, @offset, 0).to_i64
            when .ftruncate? then LibC.ftruncate(fd, @offset).to_i64
            when .fallocate? then LibXev.fallocate(fd, @flags, @offset, @data.len).to_i64
            when .socket?
              sock = socket
              LibC.socket(sock.family, sock.type | LibC::SOCK_CLOEXEC | LibC::SOCK_NONBLOCK, sock.protocol).to_i64
            when .bind?   then LibC.bind(fd, addr_ptr, addrlen).to_i64
            when .listen? then LibC.listen(fd, @flags).to_i64
            when .futex_wait?
              ts = LibC::Timespec.new(tv_sec: @timeout // 1_000_000_000, tv_nsec: @timeout % 1_000_000_000)
              LibC.syscall(LibXev::SYS_FUTEX, futex, LibXev::FUTEX_WAIT_PRIVATE, @offset.to_u32!,
                @timeout > 0 ? pointerof(ts) : Pointer(LibC::Timespec).null).to_i64
            when .futex_wake?
              LibC.syscall(LibXev::SYS_FUTEX, futex, LibXev::FUTEX_WAKE_PRIVATE, @offset.to_i32!).to_i64
            when .link?
              f = @data.fs
              LibXev.linkat(fd, f.path, f.dirfd2, f.path2, @flags).to_i64
            when .symlink?
              f = @data.fs
              LibXev.symlinkat(f.path, fd, f.path2).to_i64
            when .fadvise?
              # Returns the error number instead of setting errno.
              return -LibXev.posix_fadvise(fd, @offset, @data.len, @flags)
            when .sync_file_range?
              LibXev.sync_file_range(fd, @offset, @data.len, @flags.to_u32!).to_i64
            when .tee?
              LibXev.tee(fd, @data.splice.fd_out, @data.splice.len, @flags.to_u32! | LibXev::SPLICE_F_NONBLOCK).to_i64
            when .getxattr?
              f = @data.fs
              if f.path2.null?
                LibXev.fgetxattr(fd, f.path, @buffer, @buffer.size).to_i64
              else
                LibXev.getxattr(f.path2, f.path, @buffer, @buffer.size).to_i64
              end
            when .setxattr?
              f = @data.fs
              if f.path2.null?
                LibXev.fsetxattr(fd, f.path, @buffer, @buffer.size, @flags).to_i64
              else
                LibXev.setxattr(f.path2, f.path, @buffer, @buffer.size, @flags).to_i64
              end
            else 0_i64
            end
      ret < 0 ? -Errno.value.value : ret.clamp(0_i64, Int32::MAX.to_i64).to_i32
    end
  end
end
