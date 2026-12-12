module Xev
  # :nodoc:
  # Counts the closes of each fd number, so a persistent epoll registration
  # notices that the fd it watches was closed and the number reused.
  # `EventLoop` bumps it before it closes or reopens an fd.
  module FdGeneration
    private PAGE  = 4096
    private PAGES = 1024

    @@pages = Pointer(Pointer(UInt32)).malloc(PAGES)

    # Returns the generation of *fd*, or `nil` when *fd* is out of range.
    def self.get(fd : Int32) : UInt32?
      return unless 0 <= fd < PAGE * PAGES
      page = Atomic::Ops.load(@@pages + fd // PAGE, :acquire, false)
      page ? Atomic::Ops.load(page + fd % PAGE, :acquire, false) : 0_u32
    end

    def self.bump(fd : Int32) : Nil
      return unless 0 <= fd < PAGE * PAGES
      slot = @@pages + fd // PAGE
      page = Atomic::Ops.load(slot, :acquire, false)
      unless page
        fresh = Pointer(UInt32).malloc(PAGE)
        page, installed = Atomic::Ops.cmpxchg(slot, Pointer(UInt32).null, fresh, :sequentially_consistent, :sequentially_consistent)
        page = fresh if installed
      end
      Atomic::Ops.atomicrmw(:add, page + fd % PAGE, 1_u32, :sequentially_consistent, false) # semcheck:disable DivModPair (a shift and a mask)
    end
  end

  # :nodoc:
  # epoll backend. Completions wait for readiness, then `Completion#perform`
  # runs the syscall. Timers live in a pairing heap, operation timeouts in a
  # binary heap with lazy deletion. Regular files, which epoll rejects, and
  # file system operations run on the thread pool. A second operation on an
  # already registered fd registers a dup(2) of it.
  #
  # With `#keep_registrations`, reads, writes, accepts and polls instead
  # share one edge-triggered registration per fd that stays until the fd is
  # closed, like the standard library's event loop: no `epoll_ctl` per
  # operation. Waiting operations queue on the fd and run in order when it
  # becomes ready, until one would block.
  class Backend::Epoll < Backend
    private EVENTS = 128

    # The persistent registration of one fd.
    private class Watch
      getter readers = Deque(Completion).new
      getter writers = Deque(Completion).new
      property generation = 0_u32
      property? registered = false
      # The fd cannot be watched (a blocking fd or a regular file); its
      # operations register on their own.
      property? unwatchable = false
      # The fd became ready while nothing waited, so the next operation
      # tries first. Only set while the matching queue is empty.
      property? readable = false
      property? writable = false
      # A TCP socket: a short read or write leaves it drained or full, so
      # the next operation waits for readiness without trying.
      property? stream = false
      # The peer hung up or the fd failed: no edge will follow, so the next
      # operation always tries (Tokio keeps its read-closed bit the same way).
      property? hung_up = false
    end

    @persistent = false
    @watches = [] of Watch?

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

    # Keeps fds registered between operations; see the class description.
    # The owner must call `FdGeneration.bump` before closing an fd.
    def keep_registrations : Nil
      @persistent = true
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
      # Timers armed by the callbacks below count from after the wait.
      loop.update_now if timeout != 0

      n.times do |i|
        data = @events[i].data.u64
        if data == 0
          drain_wakeup
          next
        end
        if data & 1 == 1
          w = @watches[(data >> 1) & 0x7fff_ffff]?
          serve(loop, w, @events[i].events) if w && w.registered? && w.generation == (data >> 32)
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
      return loop.complete(c, c.task_result) if c.failed
      return if @persistent && start_watched(loop, c)
      case c.op
      in .noop?
        loop.complete(c, 0)
      in .close?, .shutdown?, .socket?, .bind?, .listen?, .futex_wake?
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
      in .accept?, .read?, .pread?, .recv?, .recvmsg?, .splice?, .tee?, .readv?
        c.prepare_msg if c.op.recvmsg?
        register(loop, c, LibC::EPOLLIN | LibC::EPOLLRDHUP)
      in .write?, .pwrite?, .send?, .sendmsg?, .sendfile?, .writev?
        c.prepare_msg if c.op.sendmsg?
        register(loop, c, LibC::EPOLLOUT)
      in .poll?
        register(loop, c, c.flags.to_u32!)
      in .open?, .stat?, .fsync?, .rename?, .unlink?, .mkdir?, .work?, .ftruncate?, .fallocate?, .futex_wait?,
         .link?, .symlink?, .fadvise?, .sync_file_range?, .getxattr?, .setxattr?
        schedule(c)
      in .prepare?, .check?, .idle?
        raise "BUG: loop hook reached the backend"
      end
      arm_timeout(loop, c) if c.timeout_ns > 0
    end

    # Starts *c* on the persistent registration of its fd. Returns `false`
    # when *c* must register on its own.
    private def start_watched(loop : Loop, c : Completion) : Bool
      return false if c.ring || c.multishot || c.zerocopy
      reading = case c.op
                when .read?, .recv?, .accept? then true
                when .write?, .send?          then false
                when .poll?
                  case c.flags
                  when PollEvents::In.value  then true
                  when PollEvents::Out.value then false
                  else                            return false
                  end
                else
                  return false
                end
      fd = c.fd
      return false unless generation = FdGeneration.get(fd)
      (fd + 1 - @watches.size).times { @watches << nil }
      w = @watches[fd] ||= Watch.new
      if w.generation != generation
        # The fd was closed since it was registered: start over.
        strand(loop, w.readers)
        strand(loop, w.writers)
        w.registered = w.unwatchable = w.readable = w.writable = w.hung_up = false
        w.generation = generation
      end
      return false if w.unwatchable? || !(w.registered? || watch(w, fd))

      # Never block the loop thread, whatever the fd's mode.
      c.flags |= LibXev::MSG_DONTWAIT if c.op.recv? || c.op.send?
      if reading ? w.readable? : w.writable?
        res = perform_watched(c)
        unless res == -Errno::EAGAIN.value
          # Stays set, as the fd may still be ready for the next operation,
          # unless the operation drained it.
          (reading ? (w.readable = false) : (w.writable = false)) if exhausted?(w, c, res)
          loop.complete(c, res)
          return true
        end
        reading ? (w.readable = false) : (w.writable = false)
      end
      c.watched = true
      (reading ? w.readers : w.writers).push(c)
      arm_timeout(loop, c) if c.timeout_ns > 0
      true
    end

    # Registers *fd* for edge-triggered readiness. Returns `false` when it
    # cannot be watched.
    private def watch(w : Watch, fd : Int32) : Bool
      mode = LibC.fcntl(fd, LibC::F_GETFL)
      return false if mode < 0
      if mode & LibC::O_NONBLOCK == 0
        # Running operations until they would block would block the thread.
        w.unwatchable = true
        return false
      end
      ev = LibC::EpollEvent.new
      ev.events = LibC::EPOLLIN | LibC::EPOLLOUT | LibC::EPOLLRDHUP | LibC::EPOLLET
      ev.data.u64 = (w.generation.to_u64 << 32) | (fd.to_u64 << 1) | 1_u64
      if LibC.epoll_ctl(@fd, LibC::EPOLL_CTL_ADD, fd, pointerof(ev)) == 0
        w.registered = true
        w.stream = tcp?(fd)
        return true
      end
      # EPERM: a regular file. EEXIST: an operation registered it on its own.
      errno = Errno.value
      w.unwatchable = true if errno.eperm? || errno.eexist?
      false
    end

    # Runs the operations waiting on *w* that its new readiness *events*
    # allow.
    private def serve(loop : Loop, w : Watch, events : UInt32) : Nil
      w.hung_up = true if events & (LibC::EPOLLRDHUP | LibC::EPOLLHUP | LibC::EPOLLERR) != 0
      if events & (LibC::EPOLLIN | LibC::EPOLLRDHUP | LibC::EPOLLHUP | LibC::EPOLLERR) != 0
        serve(loop, w, w.readers) { w.readable = true }
      end
      if events & (LibC::EPOLLOUT | LibC::EPOLLHUP | LibC::EPOLLERR) != 0
        serve(loop, w, w.writers) { w.writable = true }
      end
    end

    # Runs the operations of *queue* in order until one would block or
    # drains the fd; yields when none is left, as the fd may still be ready.
    # A rearmed operation is resubmitted, so it runs again next tick at the
    # earliest.
    private def serve(loop : Loop, w : Watch, queue : Deque(Completion), &) : Nil
      while c = queue.first?
        res = perform_watched(c)
        return if res == -Errno::EAGAIN.value
        queue.shift
        c.watched = false
        exhausted = exhausted?(w, c, res)
        loop.complete(c, res)
        # Data arriving after the read raises a new edge.
        return if exhausted
      end
      yield
    end

    # Whether *c*, which returned *res*, drained the readable data or the
    # writable space of stream fd *w*: a short transfer, as Tokio treats it.
    # A peek leaves the data in place.
    private def exhausted?(w : Watch, c : Completion, res : Int32) : Bool
      return false unless w.stream? && !w.hung_up? && 0 < res < c.buffer.size
      case c.op
      when .read?, .write?, .send? then true
      when .recv?                  then c.flags & LibXev::MSG_PEEK == 0
      else                              false
      end
    end

    # Whether *fd* is a TCP socket, where a short transfer means no more
    # data or space was at hand. Not a pipe: a writer can switch it to
    # packet mode (`O_DIRECT`), whose reads stop at each packet (Tokio
    # #7051). Nor a Unix stream socket, whose reads stop where the sender's
    # credentials or passed fds change.
    private def tcp?(fd : Int32) : Bool
      stat = uninitialized LibC::Stat
      LibC.fstat(fd, pointerof(stat)) == 0 &&
        stat.st_mode & LibC::S_IFMT == LibC::S_IFSOCK &&
        socket_option(fd, LibXev::SO_TYPE) == LibC::SOCK_STREAM &&
        socket_option(fd, LibXev::SO_DOMAIN).in?(LibC::AF_INET, LibC::AF_INET6)
    end

    # Returns the integer socket option *name* of *fd*, or `-1`.
    private def socket_option(fd : Int32, name : Int32) : Int32
      value = 0
      size = LibC::SocklenT.new(sizeof(Int32))
      LibC.getsockopt(fd, LibC::SOL_SOCKET, name, pointerof(value), pointerof(size)) == 0 ? value : -1
    end

    private def perform_watched(c : Completion) : Int32
      while true
        if c.op.poll?
          pfd = LibXev::Pollfd.new(fd: c.fd, events: c.flags.to_i16!)
          n = LibXev.poll(pointerof(pfd), 1, 0)
          res = n < 0 ? -Errno.value.value : (n == 0 ? -Errno::EAGAIN.value : pfd.revents.to_i32!)
        else
          res = c.perform
        end
        return res unless res == -Errno::EINTR.value
      end
    end

    # Cancels the operations left waiting on an fd that was closed.
    private def strand(loop : Loop, queue : Deque(Completion)) : Nil
      while c = queue.shift?
        c.watched = false
        loop.complete(c, -Errno::ECANCELED.value)
      end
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
      if c.watched
        c.watched = false
        if w = @watches[c.fd]?
          w.readers.delete(c)
          w.writers.delete(c)
        end
      elsif (dup = c.dup_fd) >= 0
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
      return unless @timers.peek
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
