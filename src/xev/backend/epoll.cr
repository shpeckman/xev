module Xev
  # :nodoc:
  # epoll backend. Completions wait for readiness, then `Completion#perform`
  # runs the syscall. Timers live in a pairing heap. Regular files, which
  # epoll rejects, run on a thread pool that reports back through an eventfd.
  # A second operation on an already registered fd registers a dup(2) of it.
  class Backend::Epoll < Backend
    private EVENTS = 128

    @fd : Int32
    @events : Pointer(LibC::EpollEvent)
    @submissions = Queue.new
    @timers = TimerHeap.new
    @pool_done = Atomic(UInt64).new(0_u64)
    @pool_pending = Atomic(Int32).new(0)
    @wake_fd : Int32 = -1
    @closed = false

    def initialize(@pool : ThreadPool)
      @fd = LibC.epoll_create1(LibC::EPOLL_CLOEXEC)
      raise RuntimeError.from_errno("epoll_create1") if @fd < 0
      @events = Pointer(LibC::EpollEvent).malloc(EVENTS)
    end

    def submit(c : Completion) : Nil
      @submissions.push(c)
    end

    def reschedule(c : Completion, deadline : LibUring::KernelTimespec) : Bool
      @timers.remove(c)
      c.deadline = deadline
      @timers.insert(c)
      true
    end

    def tick(loop : Loop, wait : Bool) : Nil
      started = loop.delivered

      queued = @submissions
      @submissions = Queue.new
      while c = queued.pop
        start(loop, c) if c.state.adding?
      end

      expire_timers(loop)
      drain_pool(loop)
      return if loop.active == 0

      timeout = !wait || loop.delivered != started ? 0 : next_timeout(loop)
      n = LibC.epoll_wait(@fd, @events, EVENTS, timeout)
      if n < 0
        errno = Errno.value
        return if errno.eintr?
        raise RuntimeError.from_os_error("epoll_wait", errno)
      end

      n.times do |i|
        data = @events[i].data.u64
        if data == 0
          drain_wakeup
          next
        end
        c = Pointer(Void).new(data).as(Completion)
        # `Loop#delete` from an earlier callback in this batch.
        next unless c.state.active?
        res = c.op.poll? ? @events[i].events.to_i32! : c.perform
        next if res == -Errno::EAGAIN.value || res == -Errno::EINTR.value
        # The callback may reuse or free *c*, so capture its registration
        # first. A rearmed completion stays registered.
        dup = c.dup_fd
        fd = dup >= 0 ? dup : c.fd
        if loop.complete_rearmed(c, res)
          c.prepare_msg if c.op.recvmsg? || c.op.sendmsg?
          next
        end
        LibC.epoll_ctl(@fd, LibC::EPOLL_CTL_DEL, fd, nil)
        if dup >= 0
          LibC.close(dup)
          c.dup_fd = -1 if c.dup_fd == dup
        end
      end
      drain_pool(loop)
    end

    # Waits for running pool tasks, which still write the wakeup eventfd,
    # before releasing the descriptors.
    def close : Nil
      return if @closed
      @closed = true
      while @pool_pending.get(:acquire) > 0
        Thread.sleep(1.millisecond)
      end
      LibC.close(@wake_fd) if @wake_fd >= 0
      LibC.close(@fd)
    end

    def finalize
      close
    end

    private def start(loop : Loop, c : Completion) : Nil
      c.state = State::Active
      case c.op
      in .noop?
        loop.complete(c, 0)
      in .close?, .shutdown?
        loop.complete(c, c.perform)
      in .timer?
        @timers.insert(c)
      in .cancel?
        loop.complete(c, cancel(loop, c.target.not_nil!))
      in .connect?
        if LibC.connect(c.fd, c.addr_ptr, c.addrlen) == 0
          loop.complete(c, 0)
        elsif (errno = Errno.value).einprogress?
          register(loop, c, LibC::EPOLLOUT)
        else
          loop.complete(c, -errno.value)
        end
      in .accept?, .read?, .pread?, .recv?, .recvmsg?
        c.prepare_msg if c.op.recvmsg?
        register(loop, c, LibC::EPOLLIN | LibC::EPOLLRDHUP)
      in .write?, .pwrite?, .send?, .sendmsg?
        c.prepare_msg if c.op.sendmsg?
        register(loop, c, LibC::EPOLLOUT)
      in .poll?
        register(loop, c, c.flags.to_u32!)
      end
    end

    private def register(loop : Loop, c : Completion, events : UInt32) : Nil
      ev = LibC::EpollEvent.new
      ev.events = events
      ev.data.u64 = c.object_id
      return if LibC.epoll_ctl(@fd, LibC::EPOLL_CTL_ADD, c.fd, pointerof(ev)) == 0

      case errno = Errno.value
      when .eexist?
        dup = LibC.fcntl(c.fd, LibXev::F_DUPFD_CLOEXEC, 0)
        if dup < 0
          loop.complete(c, -Errno.value.value)
        elsif LibC.epoll_ctl(@fd, LibC::EPOLL_CTL_ADD, dup, pointerof(ev)) == 0
          c.dup_fd = dup
        else
          res = -Errno.value.value
          LibC.close(dup)
          loop.complete(c, res)
        end
      when .eperm?
        schedule(c)
      else
        loop.complete(c, -errno.value)
      end
    end

    private def unregister(c : Completion) : Nil
      if (dup = c.dup_fd) >= 0
        LibC.epoll_ctl(@fd, LibC::EPOLL_CTL_DEL, dup, nil)
        LibC.close(dup)
        c.dup_fd = -1
      else
        LibC.epoll_ctl(@fd, LibC::EPOLL_CTL_DEL, c.fd, nil)
      end
    end

    def delete(c : Completion) : Bool
      return false if c.pooled
      if c.op.timer?
        @timers.remove(c)
      elsif !c.op.cancel?
        unregister(c)
      end
      true
    end

    # Stops *target* and returns the cancel operation's result.
    private def cancel(loop : Loop, target : Completion) : Int32
      case target.state
      in .dead?
        -Errno::ENOENT.value
      in .adding?
        loop.complete(target, -Errno::ECANCELED.value)
        0
      in .active?
        return -Errno::EALREADY.value if target.pooled
        if target.op.timer?
          @timers.remove(target)
        elsif !target.op.cancel?
          unregister(target)
        end
        loop.complete(target, -Errno::ECANCELED.value)
        0
      end
    end

    private def expire_timers(loop : Loop) : Nil
      now = loop.cached_now
      while (t = @timers.peek) && !later?(t.deadline, now)
        @timers.delete_min
        loop.complete(t, -Errno::ETIME.value)
      end
    end

    private def later?(a : LibUring::KernelTimespec, b : LibUring::KernelTimespec) : Bool
      a.tv_sec > b.tv_sec || (a.tv_sec == b.tv_sec && a.tv_nsec > b.tv_nsec)
    end

    # Milliseconds until the earliest timer, rounded up; `-1` without timers.
    private def next_timeout(loop : Loop) : Int32
      return -1 unless t = @timers.peek
      now = loop.cached_now
      ns = (t.deadline.tv_sec - now.tv_sec).to_i128 * 1_000_000_000 + (t.deadline.tv_nsec - now.tv_nsec)
      return 0 if ns <= 0
      ((ns + 999_999) // 1_000_000).clamp(0, Int32::MAX).to_i32
    end

    private def schedule(c : Completion) : Nil
      if @wake_fd < 0
        wake_fd = LibC.eventfd(0, LibC::EFD_CLOEXEC)
        raise RuntimeError.from_errno("eventfd") if wake_fd < 0
        ev = LibC::EpollEvent.new
        ev.events = LibC::EPOLLIN
        ev.data.u64 = 0_u64
        if LibC.epoll_ctl(@fd, LibC::EPOLL_CTL_ADD, wake_fd, pointerof(ev)) != 0
          errno = Errno.value
          LibC.close(wake_fd)
          raise RuntimeError.from_os_error("epoll_ctl", errno)
        end
        @wake_fd = wake_fd
      end
      c.pooled = true
      @pool_pending.add(1, :relaxed)
      @pool.spawn do
        c.task_result = c.perform
        push_done(c)
        @pool_pending.sub(1, :release)
      end
    end

    # Pushes a finished pool task onto the lock-free stack linked through
    # `Completion#link` and wakes the loop.
    private def push_done(c : Completion) : Nil
      head = @pool_done.get(:acquire)
      loop do
        c.link = head == 0 ? nil : Pointer(Void).new(head).as(Completion)
        head, ok = @pool_done.compare_and_set(head, c.object_id, :acquire_release, :acquire)
        break if ok
      end
      one = 1_u64
      LibC.write(@wake_fd, pointerof(one), sizeof(UInt64))
    end

    private def drain_pool(loop : Loop) : Nil
      return if @wake_fd < 0
      head = @pool_done.swap(0_u64, :acquire)
      node = head == 0 ? nil : Pointer(Void).new(head).as(Completion)
      while c = node
        node = c.link
        c.link = nil
        c.pooled = false
        loop.complete(c, c.task_result)
      end
    end

    private def drain_wakeup : Nil
      value = 0_u64
      LibC.read(@wake_fd, pointerof(value), sizeof(UInt64))
    end
  end
end
