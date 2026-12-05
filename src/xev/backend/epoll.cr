module Xev
  # :nodoc:
  # epoll backend. Completions wait for readiness, then `Completion#perform`
  # runs the syscall. Timers live in a pairing heap, operation timeouts in a
  # binary heap with lazy deletion. Regular files, which epoll rejects, and
  # file system operations run on the thread pool. A second operation on an
  # already registered fd registers a dup(2) of it.
  class Backend::Epoll < Backend
    private EVENTS = 128

    @fd : Int32
    @events : Pointer(LibC::EpollEvent)
    @submissions = Queue.new
    @timers = TimerHeap.new
    # Operation timeouts: the deadline of each timed completion, and a heap
    # of (deadline, completion) whose stale entries are skipped.
    @deadlines = {} of Completion => Int64
    @timeouts = [] of {Int64, Completion}
    @closed = false

    def initialize(pool : ThreadPool)
      super(pool)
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
      expire_timeouts(loop)
      drain_pool(loop) if @wake_fd >= 0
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
        fd = dup >= 0 ? dup : watched_fd(c)
        if loop.complete_rearmed(c, res)
          c.prepare_msg if c.op.recvmsg? || c.op.sendmsg?
          arm_timeout(loop, c) if c.timeout_ns > 0
          next
        end
        LibC.epoll_ctl(@fd, LibC::EPOLL_CTL_DEL, fd, nil)
        if dup >= 0
          LibC.close(dup)
          c.dup_fd = -1 if c.dup_fd == dup
        end
      end
      drain_pool(loop) if @wake_fd >= 0
    end

    def close : Nil
      return if @closed
      @closed = true
      close_pool
      LibC.close(@fd)
    end

    # Forgets the timeout of *c*, which finished.
    def finish(c : Completion) : Nil
      @deadlines.delete(c) unless @deadlines.empty?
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
      in .accept?, .read?, .pread?, .recv?, .recvmsg?, .splice?
        c.prepare_msg if c.op.recvmsg?
        register(loop, c, LibC::EPOLLIN | LibC::EPOLLRDHUP)
      in .write?, .pwrite?, .send?, .sendmsg?, .sendfile?
        c.prepare_msg if c.op.sendmsg?
        register(loop, c, LibC::EPOLLOUT)
      in .poll?
        register(loop, c, c.flags.to_u32!)
      in .open?, .stat?, .fsync?, .rename?, .unlink?, .mkdir?, .work?
        schedule(c)
      in .prepare?, .check?, .idle?
        raise "BUG: loop hook reached the backend"
      end
      arm_timeout(loop, c) if c.timeout_ns > 0
    end

    # The fd whose readiness *c* waits for: the output side of a sendfile.
    private def watched_fd(c : Completion) : Int32
      c.op.sendfile? ? c.splice.fd_out : c.fd
    end

    private def register(loop : Loop, c : Completion, events : UInt32) : Nil
      ev = LibC::EpollEvent.new
      ev.events = events
      ev.data.u64 = c.object_id
      fd = watched_fd(c)
      return if LibC.epoll_ctl(@fd, LibC::EPOLL_CTL_ADD, fd, pointerof(ev)) == 0

      case errno = Errno.value
      when .eexist?
        dup = LibC.fcntl(fd, LibXev::F_DUPFD_CLOEXEC, 0)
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
        LibC.epoll_ctl(@fd, LibC::EPOLL_CTL_DEL, watched_fd(c), nil)
      end
    end

    def delete(c : Completion) : Bool
      return false if c.pooled
      @deadlines.delete(c) unless @deadlines.empty?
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
      t = @timers.peek
      top = @timeouts.first?
      return -1 unless t || top
      now = loop.cached_now
      ns = Int128::MAX
      if t
        ns = (t.deadline.tv_sec - now.tv_sec).to_i128 * 1_000_000_000 + (t.deadline.tv_nsec - now.tv_nsec)
      end
      ns = Math.min(ns, (top[0] &- to_ns(now)).to_i128) if top
      return 0 if ns <= 0
      ((ns + 999_999) // 1_000_000).clamp(0, Int32::MAX).to_i32
    end

    private def watch_wakeup(fd : Int32) : Nil
      ev = LibC::EpollEvent.new
      ev.events = LibC::EPOLLIN
      ev.data.u64 = 0_u64
      if LibC.epoll_ctl(@fd, LibC::EPOLL_CTL_ADD, fd, pointerof(ev)) != 0
        raise RuntimeError.from_errno("epoll_ctl")
      end
    end

    # Starts the timeout of *c* when it waits for readiness. Pool tasks
    # cannot be interrupted and ignore it.
    private def arm_timeout(loop : Loop, c : Completion) : Nil
      ns = c.timeout_ns
      return if ns <= 0 || !c.state.active? || c.pooled
      deadline = to_ns(loop.cached_now) &+ ns
      @deadlines[c] = deadline
      heap_push({deadline, c})
    end

    private def expire_timeouts(loop : Loop) : Nil
      return if @timeouts.empty?
      now = to_ns(loop.cached_now)
      while (top = @timeouts.first?) && top[0] <= now
        heap_pop
        deadline, c = top
        next unless @deadlines[c]? == deadline && c.state.active? && !c.pooled
        @deadlines.delete(c)
        unregister(c)
        loop.complete(c, -Errno::ETIMEDOUT.value)
      end
    end

    private def to_ns(ts : LibUring::KernelTimespec) : Int64
      ts.tv_sec &* 1_000_000_000 &+ ts.tv_nsec
    end

    private def heap_push(entry : {Int64, Completion}) : Nil
      h = @timeouts
      h << entry
      i = h.size - 1
      while i > 0
        parent = (i - 1) // 2
        break if h[parent][0] <= h[i][0]
        h.swap(i, parent)
        i = parent
      end
    end

    private def heap_pop : Nil
      h = @timeouts
      last = h.pop
      return if h.empty?
      h[0] = last
      i = 0
      loop do
        l = 2 * i + 1
        break if l >= h.size
        r = l + 1
        m = r < h.size && h[r][0] < h[l][0] ? r : l
        break if h[i][0] <= h[m][0]
        h.swap(i, m)
        i = m
      end
    end
  end
end
