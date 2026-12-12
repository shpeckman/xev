module Xev
  class Runner
    # One `#await` call: the completion, the channel the fiber waits on and
    # the callback that fills it. Reused by later calls once the fiber has
    # its result, so an operation whose start block captures nothing
    # allocates nothing.
    private class Request
      getter completion = Completion.new
      getter done = Channel(Result | Exception).new(1)
      getter callback : Callback = NOOP
      property fiber : Fiber = Fiber.current
      property op : Start? = nil
      # The arguments *op* reads, on the waiting fiber's stack.
      property args : Void* = Pointer(Void).null
      property group : Group? = nil

      private NOOP = Callback.new { nil.as(Action?) }

      def initialize(runner : Runner)
        @callback = Callback.new do |_, c, r|
          runner.finish(self, c, r)
          nil
        end
      end

      # Replaces a completion the loop still holds; it then stays with the
      # operation that holds it.
      def renew : Completion
        @completion = Completion.new unless @completion.state.dead?
        @completion
      end
    end
  end
end
