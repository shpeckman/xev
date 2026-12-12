module Xev
  class Runner
    # The deadlines and scopes each fiber of a runner is inside, innermost
    # first, and the cancellation of their operations. Loop thread only.
    private class Bounds
      # One cancellation in the stack of those a fiber is inside.
      private class Bound
        getter cancellation : Cancellation
        getter outer : Bound?

        def initialize(@cancellation : Cancellation, @outer : Bound?)
        end
      end

      @bounds = {} of Fiber => Bound

      # *inflight* is the runner's completions in flight by fiber.
      def initialize(@inflight : Hash(Fiber, Completion))
      end

      # Puts *fiber* inside *cancellation*.
      def push(fiber : Fiber, cancellation : Cancellation) : Nil
        @bounds[fiber] = Bound.new(cancellation, @bounds[fiber]?)
      end

      # Takes *fiber* out of its innermost cancellation.
      def pop(fiber : Fiber) : Nil
        return unless bound = @bounds[fiber]?
        if outer = bound.outer
          @bounds[fiber] = outer
        else
          @bounds.delete(fiber)
        end
      end

      # Returns why the operations of *fiber* must end, if one of the
      # cancellations it is inside stopped.
      def stopped(fiber : Fiber) : Errno?
        return if @bounds.empty?
        bound = @bounds[fiber]?
        while bound
          if errno = bound.cancellation.errno
            return errno
          end
          bound = bound.outer
        end
      end

      # Stops *cancellation* at *at*.
      def arm(l : Loop, cancellation : Cancellation, at : Time::Instant) : Nil
        left = at - Time.instant
        return stop(l, cancellation, Errno::ETIMEDOUT) if left <= Time::Span.zero
        l.timer(cancellation.timer, left) do |l, _, result|
          stop(l, cancellation, Errno::ETIMEDOUT) unless result.canceled?
          nil
        end
      end

      def disarm(l : Loop, cancellation : Cancellation) : Nil
        timer = cancellation.timer
        l.delete(timer) unless timer.state.dead?
      end

      # Stops *cancellation* with *errno* and cancels the operations the
      # fibers inside it wait on.
      def stop(l : Loop, cancellation : Cancellation, errno : Errno) : Nil
        return if cancellation.errno
        cancellation.errno = errno
        @bounds.each do |fiber, bound|
          next unless inside?(bound, cancellation)
          if (c = @inflight[fiber]?) && (c.state.active? || c.state.adding?)
            l.cancel(c, Completion.new) { nil }
          end
        end
      end

      private def inside?(bound : Bound?, cancellation : Cancellation) : Bool
        while bound
          return true if bound.cancellation.same?(cancellation)
          bound = bound.outer
        end
        false
      end
    end
  end
end
