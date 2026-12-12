require "wait_group"

module Xev
  class Runner
    # The fibers of one `Runner#scope`, which waits for them all and cancels
    # them together.
    class Scope
      @cancellation = Cancellation.new
      @children = WaitGroup.new
      @error = Atomic(Exception?).new(nil)
      @canceled = Atomic(Bool).new(false)
      @finished = Atomic(Bool).new(false)

      protected def initialize(@runner : Runner, timeout : Time::Span?)
        @runner.schedule(@cancellation, Time.instant + timeout) if timeout
        @runner.enter(@cancellation)
      end

      # Runs *block* in a new fiber of the scope and returns its `Future`.
      # Child fibers may start more children. Raises `RuntimeError` once
      # `Runner#scope` returned.
      def async(name : String? = nil, &block : -> T) : Future(T) forall T
        raise RuntimeError.new("Scope is finished") if @finished.get(:acquire)
        @children.add
        @runner.async(name) do
          begin
            @runner.enter(@cancellation)
            block.call
          rescue ex
            fail(ex)
            raise ex
          ensure
            quietly { @runner.leave }
            @children.done
          end
        end
      end

      # Cancels the runner operations of the block and of the children, also
      # those they start later. Exceptions the children raise afterwards do
      # not make `Runner#scope` raise.
      def cancel : Nil
        return if @canceled.swap(true, :acquire_release)
        quietly { @runner.cancel(@cancellation) }
      end

      def canceled? : Bool
        @canceled.get(:acquire)
      end

      # Records *error* unless one came first or the scope was canceled, and
      # cancels the others.
      protected def fail(error : Exception) : Nil
        return if canceled?
        _, recorded = @error.compare_and_set(nil, error, :acquire_release, :acquire)
        quietly { @runner.cancel(@cancellation) } if recorded
      end

      # Waits for the children, leaves the scope and raises its error, if
      # any.
      protected def finish : Nil
        @children.wait
        @finished.set(true, :release)
        quietly do
          @runner.leave
          @runner.unschedule(@cancellation)
        end
        if error = @error.get(:acquire)
          raise error
        end
      end

      # A closed runner holds no scope and canceled everything already.
      private def quietly(&) : Nil
        yield
      rescue RuntimeError
      end
    end
  end
end
