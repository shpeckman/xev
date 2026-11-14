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
  class Loop
    include Ops

    # Returns the backend chosen at construction.
    getter backend : BackendKind

    @impl : Backend
    @live = LiveList.new
    @now = LibUring::KernelTimespec.new
    @stopped = false
    @in_run = false
    @closed = false

    # :nodoc:
    getter active : Int32 = 0

    # :nodoc:
    getter delivered : UInt64 = 0

    # Creates a loop on *backend*.
    #
    # *entries* sizes the io_uring submission ring. *thread_pool* runs
    # regular-file operations under epoll. Raises `RuntimeError` when
    # `BackendKind::IoUring` is requested but unavailable.
    def initialize(backend : BackendKind = :auto, entries : Int32 = 256, thread_pool : ThreadPool = ThreadPool.default)
      impl = (Backend::Uring.open(entries) unless backend.epoll?)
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
          break if @stopped || @closed || @active == 0
          before = @delivered
          update_now
          @impl.tick(self, !mode.no_wait?)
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

    # Returns the monotonic time cached at the start of the current tick.
    def now : Time::Span
      Time::Span.new(seconds: @now.tv_sec, nanoseconds: @now.tv_nsec.to_i32)
    end

    # Refreshes the cached time returned by `#now`.
    def update_now : Nil
      ts = uninitialized LibC::Timespec
      LibC.clock_gettime(LibC::CLOCK_MONOTONIC, pointerof(ts))
      @now = LibUring::KernelTimespec.new(tv_sec: ts.tv_sec.to_i64, tv_nsec: ts.tv_nsec.to_i64)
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
      raise ArgumentError.new("completion is already active") unless c.state.dead?
      c.state = State::Adding
      @active += 1
      @live.add(c)
      @impl.submit(c)
    end

    # Runs *block* on the next tick without doing I/O.
    def noop(c : Completion, &block : Loop, Completion, Result -> Action?) : Nil
      add(c.prepare(Op::Noop, block))
    end

    # Reads from *fd* at its current position into *buffer*.
    def read(c : Completion, fd : Int32, buffer : Bytes, &block : Loop, Completion, Result -> Action?) : Nil
      add(c.prepare(Op::Read, block, fd, buffer))
    end

    # Reads from *fd* at *offset* into *buffer*.
    def pread(c : Completion, fd : Int32, buffer : Bytes, offset : Int64, &block : Loop, Completion, Result -> Action?) : Nil
      add(c.prepare(Op::Pread, block, fd, buffer, offset))
    end

    # Writes *buffer* to *fd* at its current position.
    def write(c : Completion, fd : Int32, buffer : Bytes, &block : Loop, Completion, Result -> Action?) : Nil
      add(c.prepare(Op::Write, block, fd, buffer))
    end

    # Writes *buffer* to *fd* at *offset*.
    def pwrite(c : Completion, fd : Int32, buffer : Bytes, offset : Int64, &block : Loop, Completion, Result -> Action?) : Nil
      add(c.prepare(Op::Pwrite, block, fd, buffer, offset))
    end

    # Receives from socket *fd* into *buffer* with recv(2) *flags*.
    def recv(c : Completion, fd : Int32, buffer : Bytes, flags : Int32 = 0, &block : Loop, Completion, Result -> Action?) : Nil
      add(c.prepare(Op::Recv, block, fd, buffer, flags: flags))
    end

    # Sends *buffer* on socket *fd* with send(2) *flags*; never raises SIGPIPE.
    def send(c : Completion, fd : Int32, buffer : Bytes, flags : Int32 = 0, &block : Loop, Completion, Result -> Action?) : Nil
      add(c.prepare(Op::Send, block, fd, buffer, flags: flags))
    end

    # Receives one datagram from *fd* into *buffer*; `Completion#address`
    # returns its sender.
    def recvmsg(c : Completion, fd : Int32, buffer : Bytes, flags : Int32 = 0, &block : Loop, Completion, Result -> Action?) : Nil
      add(c.prepare(Op::Recvmsg, block, fd, buffer, flags: flags))
    end

    # Sends *buffer* as one datagram on *fd* to *address*.
    def sendmsg(c : Completion, fd : Int32, buffer : Bytes, address : ::Socket::Address, flags : Int32 = 0, &block : Loop, Completion, Result -> Action?) : Nil
      c.prepare(Op::Sendmsg, block, fd, buffer, flags: flags)
      c.store_address(address)
      add(c)
    end

    # Receives into the caller's *message*, which may hold several buffers,
    # an address and a control buffer. *message* must stay valid until the
    # callback runs; the kernel updates its lengths and `msg_flags`.
    def recvmsg(c : Completion, fd : Int32, message : LibC::Msghdr*, flags : Int32 = 0, &block : Loop, Completion, Result -> Action?) : Nil
      c.prepare(Op::Recvmsg, block, fd, flags: flags)
      c.message = message
      add(c)
    end

    # Sends the caller's *message*, which may hold several buffers, an
    # address and control messages such as `SCM_RIGHTS`. *message* must stay
    # valid until the callback runs.
    def sendmsg(c : Completion, fd : Int32, message : LibC::Msghdr*, flags : Int32 = 0, &block : Loop, Completion, Result -> Action?) : Nil
      c.prepare(Op::Sendmsg, block, fd, flags: flags)
      c.message = message
      add(c)
    end

    # Accepts a connection on listening socket *fd*; `Result#value` returns
    # the new non-blocking socket and `Completion#address` its peer.
    def accept(c : Completion, fd : Int32, &block : Loop, Completion, Result -> Action?) : Nil
      add(c.prepare(Op::Accept, block, fd, flags: LibC::SOCK_CLOEXEC | LibC::SOCK_NONBLOCK))
    end

    # Connects non-blocking socket *fd* to *address*.
    def connect(c : Completion, fd : Int32, address : ::Socket::Address, &block : Loop, Completion, Result -> Action?) : Nil
      c.prepare(Op::Connect, block, fd)
      c.store_address(address)
      add(c)
    end

    # Closes *fd*.
    def close(c : Completion, fd : Int32, &block : Loop, Completion, Result -> Action?) : Nil
      add(c.prepare(Op::Close, block, fd))
    end

    # Shuts down *how* of socket *fd*.
    def shutdown(c : Completion, fd : Int32, how : Shutdown = :both, &block : Loop, Completion, Result -> Action?) : Nil
      add(c.prepare(Op::Shutdown, block, fd, flags: how.value))
    end

    # Waits until *fd* reports *events*; `Result#value` holds the
    # `PollEvents` that fired.
    def poll(c : Completion, fd : Int32, events : PollEvents = :in, &block : Loop, Completion, Result -> Action?) : Nil
      add(c.prepare(Op::Poll, block, fd, flags: events.value))
    end

    # Fires *block* once *after* has elapsed since `#now`.
    def timer(c : Completion, after : Time::Span, &block : Loop, Completion, Result -> Action?) : Nil
      c.prepare(Op::Timer, block)
      c.deadline = deadline(after)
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
      c.prepare(Op::Cancel, block)
      c.target = target
      add(c)
    end

    # Stops *c* without running its callback; does nothing when *c* is dead.
    #
    # *c* may stay active until the kernel or the thread pool lets go of it;
    # reuse it once `Completion#state` is `State::Dead`.
    def delete(c : Completion) : Nil
      return if c.state.dead?
      c.reset = nil if c.op.timer?
      if c.state.adding? || @impl.delete(c)
        c.state = State::Dead
        @active -= 1
        @live.remove(c)
      else
        c.callback = IGNORE
        cancel = Completion.new.prepare(Op::Cancel, IGNORE)
        cancel.target = c
        submit(cancel)
      end
    end

    # :nodoc:
    def cached_now : LibUring::KernelTimespec
      @now
    end

    private IGNORE = Callback.new { nil.as(Action?) }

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
    # Finishes *c* with the kernel-convention result *res* and runs its
    # callback. Called by the backends.
    def complete(c : Completion, res : Int32) : Nil
      add(c) if deliver(c, res)
    end

    # :nodoc:
    # Like `#complete`, but a rearmed *c* becomes active again without being
    # resubmitted. Returns `true` in that case; the epoll backend then keeps
    # the fd registered.
    def complete_rearmed(c : Completion, res : Int32) : Bool
      return false unless deliver(c, res)
      c.state = State::Active
      @active += 1
      @live.add(c)
      true
    end

    # Runs the callback of *c*; returns `true` when it asked to rearm and
    # *c* was not resubmitted in the meantime.
    private def deliver(c : Completion, res : Int32) : Bool
      c.state = State::Dead
      @active -= 1
      @live.remove(c)
      return false if @closed

      op = c.op
      if op.timer? && (reset = c.reset)
        c.reset = nil
        c.deadline = reset
        add(c)
        return false
      end
      if res == -Errno::EINTR.value && !op.timer? && !op.cancel? && !op.close?
        add(c)
        return false
      end

      @delivered &+= 1
      c.finish_msg
      eof = op.reads? && res == 0 && !c.buffer.empty?
      action = c.callback.call(self, c, Result.new(op, res, eof))
      action == Action::Rearm && c.state.dead?
    end

    private def deadline(after : Time::Span) : LibUring::KernelTimespec
      span = after.to_i.to_i128 * 1_000_000_000 + after.nanoseconds
      total = @now.tv_nsec.to_i128 + Math.max(span, 0_i128)
      sec = @now.tv_sec.to_i128 + total // 1_000_000_000
      return LibUring::KernelTimespec.new(tv_sec: Int64::MAX, tv_nsec: 999_999_999) if sec > Int64::MAX
      LibUring::KernelTimespec.new(tv_sec: sec.to_i64, tv_nsec: (total % 1_000_000_000).to_i64)
    end
  end
end
