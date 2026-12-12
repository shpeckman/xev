module Xev
  class Runner
    # Keeps the loop thread busy-waiting for the next operation after one
    # finished, instead of sleeping in the kernel until `Runner#enqueue`
    # wakes it.
    private class Spinner
      # `Runner`'s count of queued operations, readable without its lock.
      @queued = Atomic(Int32).new(0)
      # Whether the loop thread may be waiting in the kernel, so a queued
      # operation has to wake it.
      @blocking = Atomic(Bool).new(true)
      # Whether an operation finished since the last wait; loop thread only.
      @busy = false
      @prepare = Completion.new
      @check = Completion.new

      # Spins on *loop* for up to *span* before each wait; *drain* submits
      # the queued operations.
      def initialize(loop : Loop, @span : Time::Span, &@drain : Loop ->)
        loop.prepare(@prepare) do |l, _, _|
          before_wait(l)
          Action::Rearm
        end
        loop.check(@check) do |_, _, _|
          @blocking.set(false, :relaxed)
          Action::Rearm
        end
      end

      # Records that *size* operations are queued; returns whether the loop
      # thread has to be woken. The caller holds the runner's lock.
      def queued(size : Int32) : Bool
        @queued.set(size, :sequentially_consistent)
        # Pairs with `#before_wait`: either the loop thread sees the queued
        # operation before it waits, or this sees it may wait and wakes it.
        @blocking.get(:sequentially_consistent) && @blocking.swap(false, :sequentially_consistent)
      end

      # Records that the queue was emptied; the caller holds the runner's
      # lock.
      def drained : Nil
        @queued.set(0, :relaxed)
      end

      # Records that an operation finished; loop thread only.
      def finished : Nil
        @busy = true
      end

      # Runs on the loop thread before each wait in the kernel: after a round
      # that finished operations, waits up to `@span` for the next one, then
      # submits what is queued.
      private def before_wait(l : Loop) : Nil
        if @busy
          @busy = false
          deadline = Time.instant + @span
          until @queued.get(:relaxed) > 0 || Time.instant >= deadline
            Intrinsics.pause
          end
        end
        @drain.call(l) if @queued.get(:acquire) > 0
        @blocking.set(true, :sequentially_consistent)
        @drain.call(l) if @queued.get(:sequentially_consistent) > 0
      end
    end
  end
end
