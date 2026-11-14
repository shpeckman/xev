module Xev
  # Wakes a `Loop` from any thread.
  #
  # `#notify` may run on any thread; `#wait` and its callback run on the
  # loop's thread. Notifications sent before or during a wait coalesce into one
  # callback.
  #
  # ```
  # async = Xev::Async.new
  # async.wait(loop, c) { puts "woken" }
  # spawn { async.notify }
  # ```
  class Async
    include Ops

    @fd : Int32
    @counter = Bytes.new(8)

    def initialize
      @fd = LibC.eventfd(0, LibC::EFD_CLOEXEC | LibC::O_NONBLOCK)
      raise RuntimeError.from_errno("eventfd") if @fd < 0
    end

    # Wakes the waiting completion. Safe to call from any thread.
    def notify : Nil
      one = 1_u64
      return if LibC.write(@fd, pointerof(one), sizeof(UInt64)) >= 0
      errno = Errno.value
      raise RuntimeError.from_os_error("eventfd write", errno) unless errno.eagain?
    end

    # Runs *block* on *loop* after the next `#notify`.
    def wait(loop : Loop, c : Completion, &block : Loop, Completion, Result -> Action?) : Nil
      loop.read(c, @fd, @counter, &block)
    end

    # Closes the eventfd. Call only while no wait is active.
    def close : Nil
      return if @fd < 0
      LibC.close(@fd)
      @fd = -1
    end

    def finalize
      close
    end
  end
end
