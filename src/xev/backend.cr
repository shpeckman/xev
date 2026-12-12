module Xev
  # :nodoc:
  # Kernel interface behind a `Loop`. A backend starts completions the loop
  # hands it and reports results through `Loop#complete`.
  #
  # Both backends share the thread pool bridge: operations the kernel cannot
  # run asynchronously go to the pool, whose tasks push the finished
  # completion on a lock-free stack and wake the loop through an eventfd.
  abstract class Backend
    @pool : ThreadPool
    @pool_done = Atomic(UInt64).new(0_u64)
    @pool_pending = Atomic(Int32).new(0)
    @wake_fd : Int32 = -1
    @resources = Resources.new

    def initialize(@pool : ThreadPool)
    end

    # Starts or queues *c*, whose state is `State::Adding`.
    abstract def submit(c : Completion) : Nil

    # Starts *head*, the first queued operation of a `Loop#chain`; the
    # operations held after it start once it finished.
    def submit_chain(head : Completion) : Nil
      submit(head)
    end

    # Delivers ready results to *loop*; blocks for at least one result when *wait*.
    abstract def tick(loop : Loop, wait : Bool) : Nil

    # Moves an active timer to *deadline* in place. Returns `false` when the
    # backend needs a cancel round trip instead.
    def reschedule(c : Completion, deadline : LibUring::KernelTimespec) : Bool
      false
    end

    # Stops active *c* at once without a result. Returns `false` when the
    # backend needs a cancel round trip instead.
    def delete(c : Completion) : Bool
      false
    end

    # Called before the callback of *c*, which had a timeout, runs.
    def finish(c : Completion) : Nil
    end

    # Registers the provided buffer ring *ring* with the kernel. Returns
    # `false` when the backend picks buffers in user space instead.
    def register_buffer_ring(ring : BufferRing, incremental : Bool) : Bool
      false
    end

    def unregister_buffer_ring(ring : BufferRing) : Nil
    end

    # Registers *fd* in the kernel's fixed file table. Returns `false` when
    # unsupported.
    def register_fd(fd : Int32) : Bool
      false
    end

    def unregister_fd(fd : Int32) : Bool
      false
    end

    # Registers *buffers* for fixed-buffer reads and writes. Returns `false`
    # when unsupported.
    def register_buffers(buffers : Array(Bytes)) : Bool
      false
    end

    def unregister_buffers : Nil
    end

    # Sets the batch wait; see `Loop#batch_wait`. Returns `false` when
    # unsupported.
    def batch_wait(count : Int32, wait : Time::Span) : Bool
      false
    end

    # Sets NAPI busy polling; see `Loop#busy_poll`. Returns `false` when
    # unsupported.
    def busy_poll(timeout : Time::Span?, prefer : Bool) : Bool
      false
    end

    # Releases kernel resources.
    abstract def close : Nil

    # Starts watching the pool's wakeup eventfd *fd*.
    private abstract def watch_wakeup(fd : Int32) : Nil

    # Waits for running pool tasks, which still write the wakeup eventfd,
    # then closes it.
    private def close_pool : Nil
      while @pool_pending.get(:acquire) > 0
        Thread.sleep(1.millisecond)
      end
      @resources.close(@wake_fd) if @wake_fd >= 0
      @wake_fd = -1
    end

    # Runs *c* on the thread pool; `#drain_pool` delivers its result.
    private def schedule(c : Completion) : Nil
      if @wake_fd < 0
        wake_fd = LibC.eventfd(0, LibC::EFD_CLOEXEC | LibC::O_NONBLOCK)
        raise RuntimeError.from_errno("eventfd") if wake_fd < 0
        @wake_fd = @resources.adopt(wake_fd)
        watch_wakeup(wake_fd)
      end
      c.state = State::Active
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

    @[NoInline]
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

require "./backend/uring"
require "./backend/epoll"
