module Xev
  # Kernel interface a `Loop` runs on.
  enum BackendKind : UInt8
    # Picks `IoUring` when the kernel allows it, else `Epoll`.
    Auto
    IoUring
    Epoll

    # Returns `true` when a loop can run on this backend; `Auto` always can.
    def available? : Bool
      !io_uring? || Backend::Uring.available?
    end
  end

  # Callback-based event loop.
  #
  # Operations take a `Completion` and a block. The block runs on the thread
  # calling `#run` when the operation finishes, and decides through its
  # `Action` whether the completion stops or runs again. Buffers passed to an
  # operation must stay unchanged until its callback runs.
  #
  # ```
  # loop = Xev::Loop.new
  # c = Xev::Completion.new
  # loop.timer(c, 10.milliseconds) { |_, _, r| puts r.trigger }
  # loop.run
  # ```
  #
  # A loop is not thread-safe; use `Async` to wake it from other threads.
  class Loop # semcheck:disable GodClass (one type per libxev API surface)
    include Ops

    # Returns the backend chosen at construction.
    getter backend : BackendKind

    @impl : Backend
    @live = LiveSet.new
    @now = LibUring::KernelTimespec.new
    # Whether `@now` must be read again before its next use.
    @now_stale = true
    @stopped = false
    @in_run = false
    @closed = false
    # `#chain`: whether its block runs, and the chain it collects.
    @chain_open = false
    @chain_head : Completion? = nil
    @chain_tail : Completion? = nil
    # Operations `#close` stops, reused across calls.
    @doomed = [] of Completion

    # :nodoc:
    getter active : Int32 = 0

    # :nodoc:
    getter delivered : UInt64 = 0

    # Prepare, check and idle hooks; see `#prepare`.
    @prepare_hooks = [] of Completion
    @check_hooks = [] of Completion
    @idle_hooks = [] of Completion
    # Copy of the hook list `#run_hooks` walks, reused across iterations.
    @hook_scratch = [] of Completion
    # Finished cancel completions `#delete` reuses.
    @spare_cancels = [] of Completion
    # Active hooks that do not keep the loop running.
    @passive = 0
    # Whether any hook is registered; the run loop skips them otherwise.
    @hooked = false
    @buffer_groups : UInt16 = 0

    # Creates a loop on *backend*.
    #
    # *entries* sizes the io_uring submission ring and *setup* asks for
    # optional io_uring features; see `UringSetup`. *thread_pool* runs
    # blocking work: regular-file operations under epoll, and operations the
    # kernel has no io_uring opcode for. Raises `RuntimeError` when
    # `BackendKind::IoUring` is requested but unavailable.
    def initialize(backend : BackendKind = :auto, entries : Int32 = 256, thread_pool : ThreadPool = ThreadPool.default,
                   setup : UringSetup = UringSetup::None)
      impl = (Backend::Uring.open(entries, thread_pool, setup) unless backend.epoll?)
      if impl
        @backend = BackendKind::IoUring
      elsif backend.io_uring?
        raise RuntimeError.new("io_uring is not available")
      else
        @backend = BackendKind::Epoll
        impl = Backend::Epoll.new(thread_pool)
      end
      @impl = impl
      update_now
    end

    # :nodoc:
    # Keeps fds registered with epoll between operations; does nothing on
    # io_uring. Whoever closes an fd this loop waited on must call
    # `FdGeneration.bump` first. Used by `EventLoop`.
    def keep_registrations : Nil
      @impl.as?(Backend::Epoll).try &.keep_registrations
    end

    # Returns the io_uring setup flags in effect; `UringSetup::None` on epoll.
    def uring_setup : UringSetup
      @impl.as?(Backend::Uring).try(&.setup) || UringSetup::None
    end

    # Runs completions according to *mode*.
    #
    # Raises `RuntimeError` when called from inside a callback of this loop
    # or after `#close`.
    def run(mode : RunMode = :until_done) : Nil
      raise RuntimeError.new("nested Loop#run") if @in_run
      check_open
      @in_run = true
      begin
        loop do
          break if @stopped || @closed || @active == @passive
          before = @delivered
          update_now
          if @hooked
            run_hooks(@idle_hooks)
            run_hooks(@prepare_hooks)
            break if @stopped || @closed || @active == @passive
            @impl.tick(self, !mode.no_wait? && @idle_hooks.empty?)
            run_hooks(@check_hooks)
          else
            @impl.tick(self, !mode.no_wait?)
          end
          break if mode.no_wait? || (mode.once? && @delivered != before)
        end
      ensure
        @in_run = false
        release if @closed
      end
    end

    # Stops the loop; `#run` returns after the current callback and later
    # calls return at once.
    def stop : Nil
      @stopped = true
    end

    def stopped? : Bool
      @stopped
    end

    # Returns the monotonic time cached for the current tick: read at its
    # first use after the tick starts and after each wait in the kernel.
    def now : Time::Span
      ts = cached_now
      Time::Span.new(seconds: ts.tv_sec, nanoseconds: ts.tv_nsec.to_i32)
    end

    # Refreshes the cached time returned by `#now`: the next use reads the
    # clock again.
    def update_now : Nil
      @now_stale = true
    end

    # Stops every pending operation without running its callback and
    # releases the backend's kernel resources.
    #
    # Blocks until the kernel and the thread pool let go of all buffers.
    # Called from a callback, it takes effect when `#run` returns; later
    # results of that run are dropped. Afterwards `#run` and every operation
    # raise `RuntimeError`.
    def close : Nil
      return if @closed
      @closed = true
      release unless @in_run
    end

    def closed? : Bool
      @closed
    end

    # Submits *c* with the operation and callback it already holds.
    #
    # Raises `ArgumentError` when *c* is already active.
    def add(c : Completion) : Nil
      check_open
      submit(c)
    end

    private def submit(c : Completion) : Nil
      @chain_open ? enchain(c) : enqueue(c)
    end

    # Hands *c* to the backend; with *result*, it finishes with that
    # kernel-convention result instead of running.
    private def enqueue(c : Completion, result : Int32? = nil) : Nil
      raise ArgumentError.new("completion is already active") unless c.state.dead?
      c.clear_transient
      if result
        c.failed = true
        c.task_result = result
      end
      @active += 1
      @live.add(c)
      if c.op.hook?
        add_hook(c)
      else
        c.state = State::Adding
        @impl.submit(c)
      end
    end

    # Runs *block*, collecting the operations it starts on this loop into a
    # chain: each starts once the one before it succeeded, and fails with
    # `Errno::ECANCELED` once one before it failed.
    #
    # An operation succeeds when it did all it was asked: reads, writes,
    # `#readv`, `#writev`, `#splice`, `#tee` and `#sendfile` must move every byte
    # (`#recv` and `#send` only with `MSG_WAITALL`), a timer must fire. On
    # io_uring, consecutive operations without a timeout are linked in the
    # kernel and start without a round trip through the loop; `#cancel` and
    # `#delete` cannot reach one the kernel holds behind its predecessor, so
    # cancel the running one instead. Raises `ArgumentError` for multishot
    # operations, hooks and a nested `#chain`; when *block* raises, none of
    # its operations start.
    #
    # ```
    # loop.chain do
    #   loop.write(c1, fd, data) { nil }
    #   loop.fsync(c2, fd) { |_, _, r| puts r.ok?; nil }
    # end
    # ```
    def chain(& : ->) : Nil
      check_open
      raise ArgumentError.new("nested Loop#chain") if @chain_open
      @chain_open = true
      begin
        yield
      rescue ex
        drop_chain
        raise ex
      ensure
        @chain_open = false
      end
      head = @chain_head
      @chain_head = @chain_tail = nil
      @impl.submit_chain(head) if head && head.state.adding? && !head.held
    end

    # Adds *c* to the open chain without submitting it, unless it is first.
    @[NoInline]
    private def enchain(c : Completion) : Nil
      raise ArgumentError.new("completion is already active") unless c.state.dead?
      raise ArgumentError.new("loop hooks cannot be chained") if c.op.hook?
      c.clear_transient
      @active += 1
      @live.add(c)
      c.state = State::Adding
      if tail = @chain_tail
        tail.chain_next = c
        c.chain_prev = tail
        c.held = true
      else
        @chain_head = c
      end
      @chain_tail = c
    end

    # Forgets the chain a raising `#chain` block started.
    private def drop_chain : Nil
      node = @chain_head
      @chain_head = @chain_tail = nil
      while c = node
        node = c.chain_next
        c.chain_prev = c.chain_next = nil
        next unless c.held || c.state.adding?
        c.held = false
        c.state = State::Dead
        @active -= 1
        @live.remove(c)
      end
    end

    # Detaches finished *c* from its chain and starts the next operation,
    # or fails it unless *ok*.
    @[NoInline]
    private def unchain(c : Completion, ok : Bool) : Nil
      c.chain_prev.try &.chain_next = nil
      c.chain_prev = nil
      return unless succ = c.chain_next
      c.chain_next = nil
      succ.chain_prev = nil
      return unless succ.held
      succ.held = false
      if ok
        @impl.submit_chain(succ)
      else
        succ.failed = true
        succ.task_result = -Errno::ECANCELED.value
        @impl.submit(succ)
      end
    end

    # Returns `true` when *c* did all it was asked, so its chain goes on.
    private def chain_ok?(c : Completion, res : Int32) : Bool
      op = c.op
      return res >= 0 || res == -Errno::ETIME.value if op.timer?
      return false if res < 0
      case op
      when .read?, .pread?, .write?, .pwrite?
        c.ring ? res > 0 : res == c.buffer.size
      when .recv?, .send?
        c.ring ? res > 0 : c.flags & LibXev::MSG_WAITALL == 0 || res == c.buffer.size
      when .readv?, .writev?
        res == c.iovec_total
      when .splice?, .sendfile?, .tee?
        res == c.splice.len.to_i64
      else
        true
      end
    end

    # Finishes queued *c* with *res* without running its operation, taking
    # it out of a chain first when it waits there.
    private def fail_pending(c : Completion, res : Int32) : Nil
      c.failed = true
      c.task_result = res
      return unless c.held
      c.held = false
      c.chain_prev.try &.chain_next = nil
      c.chain_prev = nil
      @impl.submit(c)
    end

    @[NoInline]
    private def add_hook(c : Completion) : Nil
      c.state = State::Active
      hooks(c.op) << c
      @hooked = true
      @passive += 1 unless c.op.idle?
    end

    # Applies *timeout* to *c* and submits it.
    private def start(c : Completion, timeout : Time::Span?) : Nil
      c.timeout_ns = timeout if timeout
      add(c)
    end

    private def check_multishot(multishot : Bool, timeout : Time::Span?) : Nil
      raise ArgumentError.new("multishot operations take no timeout") if multishot && timeout
      raise ArgumentError.new("multishot operations cannot be chained") if multishot && @chain_open
    end

    private def fs_data(path : String, path2 : UInt8* = Pointer(UInt8).null, dirfd2 : Int32 = 0, mode : UInt32 = 0) : LibXev::FsData
      path.check_no_null_byte
      LibXev::FsData.new(path: path.to_unsafe, path2: path2, dirfd2: dirfd2, mode: mode)
    end

    private def hooks(op : Op) : Array(Completion)
      case op
      when .prepare? then @prepare_hooks
      when .check?   then @check_hooks
      else                @idle_hooks
      end
    end

    # Runs the callbacks of *list*, dropping hooks that do not rearm. A hook
    # is in `hooks(c.op)` exactly while it is active, so the checks below skip
    # hooks an earlier callback deleted or reused, without scanning *list*.
    private def run_hooks(list : Array(Completion)) : Nil
      return if list.empty?
      scratch = @hook_scratch
      scratch.concat(list)
      scratch.each do |c|
        next unless c.state.active? && c.op.hook? && hooks(c.op).same?(list)
        @delivered &+= 1 if c.op.idle?
        action = c.callback.call(self, c, Result.new(c.op, 0))
        remove_hook(c) unless action == Action::Rearm || !c.state.active?
        break if @closed
      end
    ensure
      @hook_scratch.clear
    end

    private def remove_hook(c : Completion) : Nil
      return unless hooks(c.op).delete(c)
      c.state = State::Dead
      @active -= 1
      @passive -= 1 unless c.op.idle?
      @live.remove(c)
      @hooked = !(@prepare_hooks.empty? && @check_hooks.empty? && @idle_hooks.empty?)
    end

    # Runs *block* on the next tick without doing I/O.
    def noop(c : Completion, &block : Loop, Completion, Result -> Action?) : Nil
      add(c.prepare(Op::Noop, block))
    end

    # Reads from *fd* at its current position into *buffer*.
    #
    # Operations that wait on a descriptor take a *timeout*: when it elapses
    # first, the operation stops and fails with `Errno::ETIMEDOUT`
    # (`Result#timed_out?`). Work the thread pool already runs cannot be
    # interrupted and ignores it.
    def read(c : Completion, fd : Int32, buffer : Bytes, timeout : Time::Span? = nil, &block : Loop, Completion, Result -> Action?) : Nil
      start(c.prepare(Op::Read, block, fd, buffer), timeout)
    end

    # Reads from *fd* at its current position into a buffer picked from
    # *ring* once data is there; `Result#buffer` holds the bytes read.
    #
    # With *multishot* on io_uring (Linux 6.7), one submission keeps
    # reading, as `#recv` does; *fd* must be pollable, such as a pipe.
    # *multishot* excludes *timeout*.
    def read(c : Completion, fd : Int32, ring : BufferRing, multishot : Bool = false, timeout : Time::Span? = nil,
             &block : Loop, Completion, Result -> Action?) : Nil
      check_multishot(multishot, timeout)
      c.prepare(Op::Read, block, fd)
      ring.claim(c)
      c.ring = true
      c.buffer_ring = ring
      c.multishot = multishot && @backend.io_uring?
      start(c, timeout)
    end

    # Reads from *fd* into *buffers* in order, at *offset* or, when it is
    # `nil`, at the current position; see readv(2). *buffers* and their
    # contents must stay unchanged until the callback runs.
    def readv(c : Completion, fd : Int32, buffers : Indexable(Bytes), offset : Int64? = nil, timeout : Time::Span? = nil,
              &block : Loop, Completion, Result -> Action?) : Nil
      iov = c.iovecs(buffers)
      start(c.prepare(Op::Readv, block, fd, iov, offset || -1_i64), timeout)
    end

    # Writes *buffers* to *fd* in order, at *offset* or, when it is `nil`,
    # at the current position; see writev(2). See `#readv`.
    def writev(c : Completion, fd : Int32, buffers : Indexable(Bytes), offset : Int64? = nil, timeout : Time::Span? = nil,
               &block : Loop, Completion, Result -> Action?) : Nil
      iov = c.iovecs(buffers)
      start(c.prepare(Op::Writev, block, fd, iov, offset || -1_i64), timeout)
    end

    # Reads from *fd* at *offset* into *buffer*.
    def pread(c : Completion, fd : Int32, buffer : Bytes, offset : Int64, timeout : Time::Span? = nil, &block : Loop, Completion, Result -> Action?) : Nil
      start(c.prepare(Op::Pread, block, fd, buffer, offset), timeout)
    end

    # Writes *buffer* to *fd* at its current position.
    def write(c : Completion, fd : Int32, buffer : Bytes, timeout : Time::Span? = nil, &block : Loop, Completion, Result -> Action?) : Nil
      start(c.prepare(Op::Write, block, fd, buffer), timeout)
    end

    # Writes *buffer* to *fd* at *offset*.
    def pwrite(c : Completion, fd : Int32, buffer : Bytes, offset : Int64, timeout : Time::Span? = nil, &block : Loop, Completion, Result -> Action?) : Nil
      start(c.prepare(Op::Pwrite, block, fd, buffer, offset), timeout)
    end

    # Receives from socket *fd* into *buffer* with recv(2) *flags*.
    def recv(c : Completion, fd : Int32, buffer : Bytes, flags : Int32 = 0, timeout : Time::Span? = nil, &block : Loop, Completion, Result -> Action?) : Nil
      start(c.prepare(Op::Recv, block, fd, buffer, flags: flags), timeout)
    end

    # Receives from socket *fd* into a buffer picked from *ring* once data is
    # there; `Result#buffer` holds the bytes received.
    #
    # With *multishot* on io_uring (Linux 6.0), one submission keeps
    # receiving: the callback runs for every chunk while the completion stays
    # active, as long as it returns `Action::Rearm`. Elsewhere a rearm
    # resubmits, so the callback sees the same sequence of results.
    # *multishot* excludes *timeout*.
    def recv(c : Completion, fd : Int32, ring : BufferRing, flags : Int32 = 0, multishot : Bool = false, timeout : Time::Span? = nil,
             &block : Loop, Completion, Result -> Action?) : Nil
      check_multishot(multishot, timeout)
      c.prepare(Op::Recv, block, fd, flags: flags)
      ring.claim(c)
      c.ring = true
      c.buffer_ring = ring
      c.multishot = multishot && @backend.io_uring?
      start(c, timeout)
    end

    # Sends *buffer* on socket *fd* with send(2) *flags*; never raises SIGPIPE.
    #
    # With *zerocopy* on io_uring (Linux 6.0), the kernel sends straight from
    # *buffer* instead of copying it; the callback runs once the kernel let go
    # of it. This pays off for buffers of several kilobytes. Elsewhere it is
    # a regular send.
    def send(c : Completion, fd : Int32, buffer : Bytes, flags : Int32 = 0, zerocopy : Bool = false, timeout : Time::Span? = nil,
             &block : Loop, Completion, Result -> Action?) : Nil
      c.prepare(Op::Send, block, fd, buffer, flags: flags)
      c.zerocopy = zerocopy && @backend.io_uring?
      start(c, timeout)
    end

    # Receives one datagram from *fd* into *buffer*; `Completion#address`
    # returns its sender, `Completion#socket_address` also Unix senders.
    def recvmsg(c : Completion, fd : Int32, buffer : Bytes, flags : Int32 = 0, timeout : Time::Span? = nil, &block : Loop, Completion, Result -> Action?) : Nil
      c.prepare(Op::Recvmsg, block, fd, buffer, flags: flags)
      c.reserve_address if c.wide_address?
      start(c, timeout)
    end

    # Sends *buffer* as one datagram on *fd* to *address*.
    #
    # *zerocopy* works as with `#send` (Linux 6.1 for this operation).
    def sendmsg(c : Completion, fd : Int32, buffer : Bytes, address : ::Socket::Address, flags : Int32 = 0, timeout : Time::Span? = nil,
                zerocopy : Bool = false, &block : Loop, Completion, Result -> Action?) : Nil
      c.prepare(Op::Sendmsg, block, fd, buffer, flags: flags)
      c.store_address(address)
      c.zerocopy = zerocopy && @backend.io_uring?
      start(c, timeout)
    end

    # Receives into the caller's *message*, which may hold several buffers,
    # an address and a control buffer. *message* must stay valid until the
    # callback runs; the kernel updates its lengths and `msg_flags`.
    def recvmsg(c : Completion, fd : Int32, message : LibC::Msghdr*, flags : Int32 = 0, timeout : Time::Span? = nil, &block : Loop, Completion, Result -> Action?) : Nil
      c.prepare(Op::Recvmsg, block, fd, flags: flags)
      c.message = message
      start(c, timeout)
    end

    # Sends the caller's *message*, which may hold several buffers, an
    # address and control messages such as `SCM_RIGHTS`. *message* must stay
    # valid until the callback runs.
    #
    # *zerocopy* works as with `#send` (Linux 6.1 for this operation).
    def sendmsg(c : Completion, fd : Int32, message : LibC::Msghdr*, flags : Int32 = 0, timeout : Time::Span? = nil,
                zerocopy : Bool = false, &block : Loop, Completion, Result -> Action?) : Nil
      c.prepare(Op::Sendmsg, block, fd, flags: flags)
      c.message = message
      c.zerocopy = zerocopy && @backend.io_uring?
      start(c, timeout)
    end

    # Accepts a connection on listening socket *fd*; `Result#value` returns
    # the new non-blocking socket and `Completion#socket_address` its peer.
    #
    # With *multishot* on io_uring (Linux 5.19), one submission keeps
    # accepting: the callback runs for every connection while the completion
    # stays active, as long as it returns `Action::Rearm`. Elsewhere a rearm
    # resubmits, so the callback sees the same results. *multishot* excludes
    # *timeout*.
    def accept(c : Completion, fd : Int32, multishot : Bool = false, timeout : Time::Span? = nil, &block : Loop, Completion, Result -> Action?) : Nil
      check_multishot(multishot, timeout)
      c.prepare(Op::Accept, block, fd, flags: LibC::SOCK_CLOEXEC | LibC::SOCK_NONBLOCK)
      c.reserve_address if c.wide_address?
      c.multishot = multishot && @backend.io_uring?
      start(c, timeout)
    end

    # Connects non-blocking socket *fd* to *address*.
    def connect(c : Completion, fd : Int32, address : ::Socket::Address, timeout : Time::Span? = nil, &block : Loop, Completion, Result -> Action?) : Nil
      c.prepare(Op::Connect, block, fd)
      c.store_address(address)
      start(c, timeout)
    end

    # Closes *fd*, dropping it from the fixed file table first; see
    # `#register_fd`.
    #
    # Operations still waiting on *fd* stop first and finish with
    # `Errno::ECANCELED`, except those chained before this close in a
    # `#chain`. Thread pool work already running on *fd* cannot be
    # interrupted and finishes on its own.
    def close(c : Completion, fd : Int32, &block : Loop, Completion, Result -> Action?) : Nil
      check_open
      c.prepare(Op::Close, block, fd)
      if @chain_open
        add(c)
        stop_ops_on(fd, c)
      else
        stop_ops_on(fd, c)
        add(c)
      end
      @impl.unregister_fd(fd)
    end

    # :nodoc:
    # Stops the operations waiting on *fd*, as `#close` does, for the
    # standard library event loop.
    def stop_ops_on(fd : Int32) : Nil
      stop_ops_on(fd, nil)
    end

    # Stops the operations on *fd* other than *close* and those chained
    # before it.
    private def stop_ops_on(fd : Int32, close : Completion?) : Nil
      doomed = @doomed
      @live.each_on(fd) do |o|
        doomed << o unless close && (o.same?(close) || precedes?(o, close))
      end
      doomed.each do |o|
        if o.state.adding?
          fail_pending(o, -Errno::ECANCELED.value)
        elsif !o.stopping && !o.pooled
          stop(o)
        end
      end
    ensure
      @doomed.clear
    end

    # Returns `true` when *c* is chained before *last*.
    private def precedes?(c : Completion, last : Completion) : Bool
      node = last.chain_prev
      while n = node
        return true if n.same?(c)
        node = n.chain_prev
      end
      false
    end

    # Shuts down *how* of socket *fd*.
    def shutdown(c : Completion, fd : Int32, how : Shutdown = :both, &block : Loop, Completion, Result -> Action?) : Nil
      add(c.prepare(Op::Shutdown, block, fd, flags: how.value))
    end

    # Waits until *fd* reports *events*; `Result#value` holds the
    # `PollEvents` that fired.
    def poll(c : Completion, fd : Int32, events : PollEvents = :in, timeout : Time::Span? = nil, &block : Loop, Completion, Result -> Action?) : Nil
      start(c.prepare(Op::Poll, block, fd, flags: events.value), timeout)
    end

    # Moves up to *length* bytes from *fd_in* to *fd_out*, one of which must
    # be a pipe, without copying them to user space; see splice(2).
    # `Result#value` returns the bytes moved. An offset of `-1` uses and
    # advances the descriptor's position; pipes need `-1`.
    def splice(c : Completion, fd_in : Int32, fd_out : Int32, length : Int32, offset_in : Int64 = -1, offset_out : Int64 = -1,
               timeout : Time::Span? = nil, &block : Loop, Completion, Result -> Action?) : Nil
      raise ArgumentError.new("negative length") if length < 0
      c.prepare(Op::Splice, block, fd_in, offset: offset_in)
      c.splice = LibXev::SpliceData.new(fd_out: fd_out, len: length.to_u32, off_out: offset_out)
      start(c, timeout)
    end

    # Sends up to *length* bytes of file *fd_in* from *offset* on socket
    # *fd_out* without copying them to user space; see sendfile(2).
    # `Result#value` returns the bytes sent. An *offset* of `-1` uses and
    # advances the file position.
    def sendfile(c : Completion, fd_out : Int32, fd_in : Int32, length : Int32, offset : Int64 = -1,
                 timeout : Time::Span? = nil, &block : Loop, Completion, Result -> Action?) : Nil
      raise ArgumentError.new("negative length") if length < 0
      c.prepare(Op::Sendfile, block, fd_in, offset: offset)
      c.splice = LibXev::SpliceData.new(fd_out: fd_out, len: length.to_u32, off_out: -1_i64)
      start(c, timeout)
    end

    # Opens *path*, relative to directory *dir* unless absolute, with open(2)
    # *flags* and *mode*; `Result#value` returns the new descriptor, which is
    # close-on-exec.
    #
    # With *resolve*, the lookup of *path* obeys those limits, as with
    # openat2(2) (Linux 5.6); for example `Resolve::Beneath` keeps it inside
    # *dir*.
    #
    # File-system operations run as io_uring opcodes when the kernel has
    # them, else on the thread pool. *path* must stay unchanged until the
    # callback runs.
    def open(c : Completion, path : String, flags : Int32 = LibC::O_RDONLY, mode : Int32 = 0o644, dir : Int32 = LibXev::AT_FDCWD,
             resolve : Resolve = Resolve::None, &block : Loop, Completion, Result -> Action?) : Nil
      flags |= LibC::O_CLOEXEC
      how = Bytes.empty
      unless resolve.none?
        open_how = Pointer(LibXev::OpenHow).malloc(1)
        open_how.value.flags = flags.to_u64!
        # openat2 rejects a mode the flags do not use.
        open_how.value.mode = flags & (LibC::O_CREAT | O_TMPFILE) != 0 ? mode.to_u64! : 0_u64
        open_how.value.resolve = resolve.value
        how = Bytes.new(open_how.as(UInt8*), sizeof(LibXev::OpenHow))
      end
      c.prepare(Op::Open, block, dir, how, flags: flags)
      c.fs = fs_data(path, mode: mode.to_u32)
      add(c)
    end

    private O_TMPFILE = 0o20000000

    # Reads the metadata of *path*, relative to directory *dir* unless
    # absolute; `Completion#stat` returns it once the callback runs. Symbolic
    # links are followed unless *follow_symlinks* is `false`.
    def stat(c : Completion, path : String, follow_symlinks : Bool = true, dir : Int32 = LibXev::AT_FDCWD,
             &block : Loop, Completion, Result -> Action?) : Nil
      c.prepare(Op::Stat, block, dir, statx_buffer(c),
        flags: follow_symlinks ? 0 : LibXev::AT_SYMLINK_NOFOLLOW)
      c.fs = fs_data(path, mode: LibXev::STATX_BASIC_STATS | LibXev::STATX_BTIME)
      add(c)
    end

    # Reads the metadata of open descriptor *fd*; see `#stat`.
    def fstat(c : Completion, fd : Int32, &block : Loop, Completion, Result -> Action?) : Nil
      c.prepare(Op::Stat, block, fd, statx_buffer(c), flags: LibXev::AT_EMPTY_PATH)
      c.fs = fs_data("", mode: LibXev::STATX_BASIC_STATS | LibXev::STATX_BTIME)
      add(c)
    end

    # Flushes *fd* to storage; only its data and the metadata needed to read
    # it back when *datasync*.
    def fsync(c : Completion, fd : Int32, datasync : Bool = false, &block : Loop, Completion, Result -> Action?) : Nil
      add(c.prepare(Op::Fsync, block, fd, flags: datasync ? LibUring::IORING_FSYNC_DATASYNC.to_i32 : 0))
    end

    # Renames *from* to *to*, both relative to directory *dir* unless
    # absolute, replacing *to* if it exists.
    def rename(c : Completion, from : String, to : String, dir : Int32 = LibXev::AT_FDCWD, &block : Loop, Completion, Result -> Action?) : Nil
      c.prepare(Op::Rename, block, dir)
      to.check_no_null_byte
      c.fs = fs_data(from, path2: to.to_unsafe, dirfd2: dir)
      add(c)
    end

    # Removes file *path*, or empty directory *path* when *directory*,
    # relative to directory *dir* unless absolute.
    def unlink(c : Completion, path : String, directory : Bool = false, dir : Int32 = LibXev::AT_FDCWD,
               &block : Loop, Completion, Result -> Action?) : Nil
      c.prepare(Op::Unlink, block, dir, flags: directory ? LibXev::AT_REMOVEDIR : 0)
      c.fs = fs_data(path)
      add(c)
    end

    # Creates directory *path* with *mode*, relative to directory *dir*
    # unless absolute.
    def mkdir(c : Completion, path : String, mode : Int32 = 0o777, dir : Int32 = LibXev::AT_FDCWD,
              &block : Loop, Completion, Result -> Action?) : Nil
      c.prepare(Op::Mkdir, block, dir)
      c.fs = fs_data(path, mode: mode.to_u32)
      add(c)
    end

    # Truncates or extends file *fd* to *length* bytes.
    def ftruncate(c : Completion, fd : Int32, length : Int64, &block : Loop, Completion, Result -> Action?) : Nil
      add(c.prepare(Op::Ftruncate, block, fd, offset: length))
    end

    # Allocates *length* bytes of file *fd* from *offset* with fallocate(2)
    # *mode*; `0` also extends the file.
    def fallocate(c : Completion, fd : Int32, offset : Int64, length : Int64, mode : Int32 = 0,
                  &block : Loop, Completion, Result -> Action?) : Nil
      c.prepare(Op::Fallocate, block, fd, offset: offset, flags: mode)
      c.len = length
      add(c)
    end

    # Creates hard link *to* for file *from*, both relative to directory
    # *dir* unless absolute. A symbolic link *from* is linked itself unless
    # *follow_symlinks*.
    def link(c : Completion, from : String, to : String, dir : Int32 = LibXev::AT_FDCWD, follow_symlinks : Bool = false,
             &block : Loop, Completion, Result -> Action?) : Nil
      c.prepare(Op::Link, block, dir, flags: follow_symlinks ? LibXev::AT_SYMLINK_FOLLOW : 0)
      to.check_no_null_byte
      c.fs = fs_data(from, path2: to.to_unsafe, dirfd2: dir)
      add(c)
    end

    # Creates symbolic link *path*, relative to directory *dir* unless
    # absolute, pointing to *target*.
    def symlink(c : Completion, target : String, path : String, dir : Int32 = LibXev::AT_FDCWD,
                &block : Loop, Completion, Result -> Action?) : Nil
      c.prepare(Op::Symlink, block, dir)
      path.check_no_null_byte
      c.fs = fs_data(target, path2: path.to_unsafe)
      add(c)
    end

    # Tells the kernel how *length* bytes of file *fd* from *offset* will be
    # used, so it can read ahead or drop cached pages; *length* `0` means to
    # the end of the file.
    def fadvise(c : Completion, fd : Int32, offset : Int64, length : Int64, advice : Advice,
                &block : Loop, Completion, Result -> Action?) : Nil
      c.prepare(Op::Fadvise, block, fd, offset: offset, flags: advice.value)
      c.len = length
      add(c)
    end

    # Writes back, or waits for, *length* bytes of file *fd* from *offset*
    # as *steps* say; *length* `0` means to the end of the file. Unlike
    # `#fsync`, it flushes no metadata and gives no durability guarantee.
    def sync_file_range(c : Completion, fd : Int32, offset : Int64, length : Int64, steps : SyncRange = SyncRange::Write,
                        &block : Loop, Completion, Result -> Action?) : Nil
      c.prepare(Op::SyncFileRange, block, fd, offset: offset, flags: steps.value)
      c.len = length
      add(c)
    end

    # Copies up to *length* bytes from pipe *fd_in* to pipe *fd_out* without
    # consuming them; see tee(2). `Result#value` returns the bytes copied.
    def tee(c : Completion, fd_in : Int32, fd_out : Int32, length : Int32, timeout : Time::Span? = nil,
            &block : Loop, Completion, Result -> Action?) : Nil
      raise ArgumentError.new("negative length") if length < 0
      c.prepare(Op::Tee, block, fd_in)
      c.splice = LibXev::SpliceData.new(fd_out: fd_out, len: length.to_u32, off_out: -1_i64)
      start(c, timeout)
    end

    # Reads extended attribute *name* of *path* into *buffer*;
    # `Result#value` returns its size. An empty *buffer* only asks for the
    # size; one too small fails with `ERANGE`.
    def getxattr(c : Completion, path : String, name : String, buffer : Bytes, &block : Loop, Completion, Result -> Action?) : Nil
      c.prepare(Op::Getxattr, block, buffer: buffer)
      path.check_no_null_byte
      c.fs = fs_data(name, path2: path.to_unsafe)
      add(c)
    end

    # Reads extended attribute *name* of open file *fd*; see the other
    # overload.
    def getxattr(c : Completion, fd : Int32, name : String, buffer : Bytes, &block : Loop, Completion, Result -> Action?) : Nil
      c.prepare(Op::Getxattr, block, fd, buffer)
      c.fs = fs_data(name)
      add(c)
    end

    # Sets extended attribute *name* of *path* to *value*, creating or
    # replacing it as *mode* allows.
    def setxattr(c : Completion, path : String, name : String, value : Bytes, mode : XattrMode = XattrMode::Any,
                 &block : Loop, Completion, Result -> Action?) : Nil
      c.prepare(Op::Setxattr, block, buffer: value, flags: mode.value)
      path.check_no_null_byte
      c.fs = fs_data(name, path2: path.to_unsafe)
      add(c)
    end

    # Sets extended attribute *name* of open file *fd*; see the other
    # overload.
    def setxattr(c : Completion, fd : Int32, name : String, value : Bytes, mode : XattrMode = XattrMode::Any,
                 &block : Loop, Completion, Result -> Action?) : Nil
      c.prepare(Op::Setxattr, block, fd, value, flags: mode.value)
      c.fs = fs_data(name)
      add(c)
    end

    # Creates a socket; `Result#value` returns its descriptor, which is
    # non-blocking and close-on-exec.
    def socket(c : Completion, family : ::Socket::Family, type : ::Socket::Type, protocol : ::Socket::Protocol = :ip,
               &block : Loop, Completion, Result -> Action?) : Nil
      c.prepare(Op::Socket, block)
      c.socket = LibXev::SocketData.new(family: family.value.to_i32, type: type.value, protocol: protocol.value)
      add(c)
    end

    # Binds socket *fd* to *address*.
    def bind(c : Completion, fd : Int32, address : ::Socket::Address, &block : Loop, Completion, Result -> Action?) : Nil
      c.prepare(Op::Bind, block, fd)
      c.store_address(address)
      add(c)
    end

    # Marks socket *fd* as accepting connections, queueing up to *backlog*.
    def listen(c : Completion, fd : Int32, backlog : Int32 = ::Socket::SOMAXCONN, &block : Loop, Completion, Result -> Action?) : Nil
      add(c.prepare(Op::Listen, block, fd, flags: backlog))
    end

    # Waits until `#futex_wake` wakes *address* while it still holds
    # *expected*; fails with `Errno::EAGAIN` at once when it does not.
    # Wakes from other threads use futex(2) `FUTEX_WAKE_PRIVATE` on the same
    # word.
    #
    # Without io_uring futex support (Linux 6.7) the wait blocks a thread
    # pool thread and cannot be canceled, so give it a *timeout*. *address*
    # must stay valid until the callback runs.
    def futex_wait(c : Completion, address : UInt32*, expected : UInt32, timeout : Time::Span? = nil,
                   &block : Loop, Completion, Result -> Action?) : Nil
      c.prepare(Op::FutexWait, block, offset: expected.to_i64)
      c.futex = address
      start(c, timeout)
    end

    # Wakes up to *count* waiters on *address*; `Result#value` returns how
    # many woke.
    def futex_wake(c : Completion, address : UInt32*, count : Int32 = 1, &block : Loop, Completion, Result -> Action?) : Nil
      c.prepare(Op::FutexWake, block, offset: count.to_i64)
      c.futex = address
      add(c)
    end

    # Runs *task* on the loop's thread pool; `Result#value` returns what it
    # returned, negative errno values being errors. *task* must not touch the
    # loop.
    def work(c : Completion, task : -> Int32, &block : Loop, Completion, Result -> Action?) : Nil
      c.prepare(Op::Work, block)
      c.task = task
      add(c)
    end

    # Runs *block* on every iteration of `#run`, before it waits for I/O.
    #
    # Hooks stay active while their callback returns `Action::Rearm`; stop
    # them early with `#delete`, not `#cancel`. Prepare and check hooks do
    # not keep `#run` going on their own.
    def prepare(c : Completion, &block : Loop, Completion, Result -> Action?) : Nil
      add(c.prepare(Op::Prepare, block))
    end

    # Runs *block* on every iteration of `#run`, after the callbacks of the
    # I/O it waited for. See `#prepare`.
    def check(c : Completion, &block : Loop, Completion, Result -> Action?) : Nil
      add(c.prepare(Op::Check, block))
    end

    # Runs *block* on every iteration of `#run`, before the prepare hooks.
    # While an idle hook is active the loop polls for I/O without waiting,
    # and keeps running. See `#prepare`.
    def idle(c : Completion, &block : Loop, Completion, Result -> Action?) : Nil
      add(c.prepare(Op::Idle, block))
    end

    # Fires *block* once *after* has elapsed since `#now`.
    def timer(c : Completion, after : Time::Span, &block : Loop, Completion, Result -> Action?) : Nil
      c.prepare(Op::Timer, block)
      c.deadline = deadline(after)
      add(c)
    end

    # Fires *block* every *period*, the first time *period* after `#now`,
    # for as long as it returns `Action::Rearm`. Ticks a busy loop missed are
    # skipped, so the timer keeps its phase instead of firing in a burst.
    #
    # ```
    # loop.interval(c, 1.second) { |_, _, r| r.canceled? ? nil : Xev::Action::Rearm }
    # ```
    #
    # `#timer_reset` on a running interval moves its next tick; later ticks
    # follow from it. Raises `ArgumentError` unless *period* is positive.
    def interval(c : Completion, period : Time::Span, &block : Loop, Completion, Result -> Action?) : Nil
      raise ArgumentError.new("interval period must be positive") unless period.positive?
      c.prepare(Op::Timer, block, offset: period.total_nanoseconds.to_i64.clamp(1_i64, Int64::MAX))
      c.deadline = deadline(period)
      add(c)
    end

    # Moves timer *c* to fire *after* from `#now` with *block*, starting it
    # when it is not running.
    #
    # *c_cancel* is a dead completion the loop may use to stop the old
    # deadline; keep it alive until *c* fires. Raises `ArgumentError` when
    # *c* is running another operation.
    def timer_reset(c : Completion, c_cancel : Completion, after : Time::Span, &block : Loop, Completion, Result -> Action?) : Nil
      raise ArgumentError.new("completion is not a timer") unless c.state.dead? || c.op.timer?
      case c.state
      in .dead?
        timer(c, after, &block)
      in .adding?
        c.deadline = deadline(after)
        c.callback = block
      in .active?
        c.callback = block
        at = deadline(after)
        return if @impl.reschedule(c, at)
        c.reset = at
        if c_cancel.state.dead?
          c_cancel.prepare(Op::Cancel, IGNORE)
          c_cancel.target = c
          add(c_cancel)
        end
      end
    end

    # Cancels *target*, which finishes with `Result#canceled?`. *block*
    # receives the cancel's own result: failure means *target* already
    # finished or cannot be interrupted.
    def cancel(target : Completion, c : Completion, &block : Loop, Completion, Result -> Action?) : Nil
      raise ArgumentError.new("hooks stop with Loop#delete") if target.op.hook? && !target.state.dead?
      c.prepare(Op::Cancel, block)
      c.target = target
      if target.held
        # Waits in a chain, out of the backend's reach.
        check_open
        fail_pending(target, -Errno::ECANCELED.value)
        enqueue(c, 0)
      else
        add(c)
      end
    end

    # Stops *c* without running its callback; does nothing when *c* is dead.
    #
    # *c* may stay active until the kernel or the thread pool lets go of it;
    # reuse it once `Completion#state` is `State::Dead`.
    def delete(c : Completion) : Nil
      return if c.state.dead?
      if c.op.hook?
        remove_hook(c)
        return
      end
      c.reset = nil if c.op.timer?
      if c.state.adding? || @impl.delete(c)
        if (ring = c.buffer_ring) && (bid = c.buffer_id) >= 0
          c.buffer_id = -1
          ring.release(bid, 0, 0_u32)
        end
        finish_timeout(c) if c.timeout_ns > 0
        c.held = false
        c.state = State::Dead
        @active -= 1
        @live.remove(c)
        unchain(c, false) if c.chain_prev || c.chain_next
      else
        c.callback = IGNORE
        stop(c)
      end
    end

    # Cancels active *c* through a spare completion.
    private def stop(c : Completion) : Nil
      cancel = (@spare_cancels.pop? || Completion.new).prepare(Op::Cancel, SPARE)
      cancel.target = c
      enqueue(cancel)
    end

    # Adds *fd* to io_uring's fixed file table, which saves the kernel a file
    # table lookup and reference count per operation on it. Returns `false`
    # on epoll or when the table is full (1024 descriptors).
    #
    # Operations on *fd* then use the table transparently. `#close` with a
    # completion drops it; call `#unregister_fd` before closing *fd* any
    # other way, as the table keeps the file open.
    def register_fd(fd : Int32) : Bool
      check_open
      @impl.register_fd(fd)
    end

    # Drops *fd* from the fixed file table; returns `false` when it was not
    # in it.
    def unregister_fd(fd : Int32) : Bool
      @impl.unregister_fd(fd)
    end

    # Registers *buffers* with io_uring, replacing earlier ones, so reads and
    # writes on a slice of one skip mapping its pages on every operation.
    # Returns `false` on epoll or when the kernel refuses, for instance past
    # the locked memory limit. *buffers* must stay allocated until
    # `#unregister_buffers` or `#close`.
    def register_buffers(buffers : Array(Bytes)) : Bool
      check_open
      @impl.register_buffers(buffers)
    end

    # Drops the buffers `#register_buffers` registered.
    def unregister_buffers : Nil
      @impl.unregister_buffers
    end

    # Makes each wait of the loop for completions last until *count* have
    # arrived, or until *wait* has passed since the first, so a busy loop
    # runs its callbacks in fewer, larger batches; a *count* of `1` or a zero
    # *wait* turns it off. Returns `false` on epoll or when the kernel lacks
    # it (before Linux 6.12).
    #
    # Batching delays each completion by up to *wait*. *count* is capped at
    # the ring size.
    def batch_wait(count : Int32, wait : Time::Span) : Bool
      check_open
      @impl.batch_wait(count, wait)
    end

    # Makes the loop busy-poll the network devices of its sockets for up to
    # *timeout* when it waits for completions, which trades CPU time for
    # lower receive latency; `nil` turns it off. With *prefer*, the device's
    # interrupts stay off while the loop polls. Returns `false` on epoll or
    # when the kernel refuses (before Linux 6.9).
    #
    # With `UringSetup::SingleIssuer`, call it before the first `#run` or on
    # the loop's thread.
    def busy_poll(timeout : Time::Span?, prefer : Bool = false) : Bool
      check_open
      @impl.busy_poll(timeout, prefer)
    end

    protected def next_buffer_group : UInt16
      check_open
      group = @buffer_groups
      @buffer_groups &+= 1
      group
    end

    protected def register_buffer_ring(ring : BufferRing, incremental : Bool) : Bool
      @impl.register_buffer_ring(ring, incremental)
    end

    protected def unregister_buffer_ring(ring : BufferRing) : Nil
      @impl.unregister_buffer_ring(ring)
    end

    # :nodoc:
    def cached_now : LibUring::KernelTimespec
      read_now if @now_stale
      @now
    end

    # Reads the clock; a tick without timers never needs to.
    @[NoInline]
    private def read_now : Nil
      ts = uninitialized LibC::Timespec
      LibC.clock_gettime(LibC::CLOCK_MONOTONIC, pointerof(ts))
      @now = LibUring::KernelTimespec.new(tv_sec: ts.tv_sec.to_i64, tv_nsec: ts.tv_nsec.to_i64)
      @now_stale = false
    end

    private IGNORE = Callback.new { nil.as(Action?) }

    # Callback of the cancels `#delete` submits: keeps the completion for reuse.
    private SPARE = Callback.new { |loop, c| loop.spare_cancel(c); nil.as(Action?) }

    protected def spare_cancel(c : Completion) : Nil
      @spare_cancels << c
    end

    # Returns the statx buffer of a previous stat on *c*, or a new one.
    private def statx_buffer(c : Completion) : Bytes
      buffer = c.buffer
      c.op.stat? && buffer.size == sizeof(LibXev::Statx) ? buffer : Bytes.new(sizeof(LibXev::Statx))
    end

    private def check_open : Nil
      raise RuntimeError.new("Loop is closed") if @closed
    end

    # Deletes every live completion, waits until the backend released them
    # all, then closes the backend.
    private def release : Nil
      pending = [] of Completion
      @live.each { |c| pending << c }
      pending.each { |c| delete(c) }
      while @active > 0
        update_now
        @impl.tick(self, true)
      end
      @impl.close
    end

    # :nodoc:
    # Finishes *c* with the kernel-convention result *res* and the io_uring
    # CQE *flags*, and runs its callback. Called by the backends.
    def complete(c : Completion, res : Int32, flags : UInt32 = 0_u32) : Nil
      add(c) if deliver(c, res, flags)
    end

    # :nodoc:
    # Like `#complete`, but a rearmed *c* becomes active again without being
    # resubmitted. Returns `true` in that case; the epoll backend then keeps
    # the fd registered.
    def complete_rearmed(c : Completion, res : Int32) : Bool
      return false unless deliver(c, res, 0_u32)
      c.state = State::Active
      @active += 1
      @live.add(c)
      true
    end

    # :nodoc:
    # Runs the callback of multishot *c* for one result while it stays
    # active. Returns `true` when the callback asked for more.
    def complete_more(c : Completion, res : Int32, flags : UInt32) : Bool
      return false if @closed
      action = invoke(c, res, flags)
      action == Action::Rearm && c.state.active? && !@closed
    end

    # :nodoc:
    # Retires multishot *c*, which the callback stopped, without a callback.
    def complete_stopped(c : Completion) : Nil
      c.state = State::Dead
      @active -= 1
      @live.remove(c)
    end

    # Runs the callback of *c*; returns `true` when it asked to rearm and
    # *c* was not resubmitted in the meantime.
    private def deliver(c : Completion, res : Int32, flags : UInt32) : Bool
      c.state = State::Dead
      @active -= 1
      @live.remove(c)
      if @closed
        recycle(c, flags)
        return false
      end

      op = c.op
      if op.timer? && (reset = c.reset)
        c.reset = nil
        c.deadline = reset
        add(c)
        return false
      end
      if res == -Errno::EINTR.value && !op.timer? && !op.cancel? && !op.close?
        recycle(c, flags)
        add(c)
        return false
      end

      unchain(c, chain_ok?(c, res)) if c.chain_prev || c.chain_next
      action = invoke(c, res, flags)
      return false unless action == Action::Rearm && c.state.dead?
      next_tick(c) if op.timer? && c.offset > 0
      true
    end

    # Moves interval *c* to its first tick after `#now`.
    private def next_tick(c : Completion) : Nil
      period = c.offset.to_i128
      last = c.deadline
      at = last.tv_sec.to_i128 * 1_000_000_000 + last.tv_nsec + period
      now = cached_now
      current = now.tv_sec.to_i128 * 1_000_000_000 + now.tv_nsec
      at += ((current - at) // period + 1) * period if at <= current
      sec = at // 1_000_000_000
      c.deadline = if sec > Int64::MAX
                     LibUring::KernelTimespec.new(tv_sec: Int64::MAX, tv_nsec: 999_999_999)
                   else
                     LibUring::KernelTimespec.new(tv_sec: sec.to_i64, tv_nsec: (at % 1_000_000_000).to_i64) # semcheck:disable DivModPair
                   end
    end

    @[NoInline]
    private def finish_timeout(c : Completion) : Nil
      @impl.finish(c)
    end

    # Runs the callback of *c* with the result *res*.
    @[AlwaysInline]
    private def invoke(c : Completion, res : Int32, flags : UInt32) : Action?
      @delivered &+= 1
      finish_timeout(c) if c.timeout_ns > 0
      c.finish_msg
      op = c.op
      return invoke_ring(c, op, res, flags) if c.ring
      eof = op.reads? && res == 0 && !c.buffer.empty?
      c.callback.call(self, c, Result.new(op, res, eof))
    end

    @[NoInline]
    private def invoke_ring(c : Completion, op : Op, res : Int32, flags : UInt32) : Action?
      ring = c.buffer_ring.not_nil!
      # The kernel reports the buffer it picked in *flags*; a buffer taken in
      # user space is reported the same way.
      bid = c.buffer_id
      if flags & LibUring::IORING_CQE_F_BUFFER != 0
        bid = (flags >> LibUring::IORING_CQE_BUFFER_SHIFT).to_i32
      end
      c.buffer_id = -1
      c.buffer = Bytes.empty
      data = bid >= 0 ? ring.data(bid) : Pointer(UInt8).null
      begin
        c.callback.call(self, c, Result.new(op, res, res == 0, data))
      ensure
        ring.release(bid, res, flags) if bid >= 0
      end
    end

    # Returns the ring buffer *c* holds without running its callback.
    private def recycle(c : Completion, flags : UInt32) : Nil
      return unless ring = c.buffer_ring
      bid = flags & LibUring::IORING_CQE_F_BUFFER != 0 ? (flags >> LibUring::IORING_CQE_BUFFER_SHIFT).to_i32 : c.buffer_id
      c.buffer_id = -1
      c.buffer = Bytes.empty
      ring.release(bid, 0, flags) if bid >= 0
    end

    private def deadline(after : Time::Span) : LibUring::KernelTimespec
      span = after.to_i.to_i128 * 1_000_000_000 + after.nanoseconds
      now = cached_now
      total = now.tv_nsec.to_i128 + Math.max(span, 0_i128)
      sec = now.tv_sec.to_i128 + total // 1_000_000_000
      return LibUring::KernelTimespec.new(tv_sec: Int64::MAX, tv_nsec: 999_999_999) if sec > Int64::MAX
      LibUring::KernelTimespec.new(tv_sec: sec.to_i64, tv_nsec: (total % 1_000_000_000).to_i64) # semcheck:disable DivModPair (LLVM fuses the division)
    end
  end
end
