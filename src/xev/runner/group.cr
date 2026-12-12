module Xev
  class Runner
    # :nodoc:
    # The operations of one `Stream` or `Listener`, so closing it cancels
    # them. `ops` is only touched on the loop thread.
    class Group
      @closed = Atomic(Bool).new(false)
      getter ops = [] of Completion

      def closed? : Bool
        @closed.get(:acquire)
      end

      # Marks the group closed; returns whether it was open.
      def close : Bool
        !@closed.swap(true, :acquire_release)
      end
    end
  end
end
