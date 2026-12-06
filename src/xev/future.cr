module Xev
  # Runs *block* in a new fiber and returns its `Future`; the fiber starts
  # in the current execution context.
  #
  # ```
  # a = Xev.async { File.read("a.txt") }
  # b = Xev.async { File.read("b.txt") }
  # a.await + b.await
  # ```
  def self.async(name : String? = nil, &block : -> T) : Future(T) forall T
    future = Future(T).new
    fiber = spawn(name: name) { future.complete { block.call } }
    future.attach(fiber)
    future
  end

  # The value, or the exception, a computation produces once it finishes.
  #
  # `Xev.async` and `Runner#async` run a block in a new fiber and return its
  # future; `Future.new` makes one to complete by hand with `#resolve` or
  # `#reject`. Any number of fibers, in any execution context, may `#await`
  # one future.
  class Future(T)
    # Raised by `#await` when its timeout passes first.
    class TimeoutError < Exception
    end

    # The fiber computing the value, for futures from `Xev.async` and
    # `Runner#async`.
    getter fiber : Fiber?

    @settled = Atomic(Bool).new(false)
    @finished = Atomic(Bool).new(false)
    @done = Channel(Nil).new
    @value : {T}?
    @error : Exception?
    @on_cancel : Proc(Nil)?

    # Returns a future that is already resolved to *value*.
    def self.resolved(value : U) : Future(U) forall U
      future = Future(U).new
      future.resolve(value)
      future
    end

    # Returns a future that already failed with *error*; give the value type,
    # as in `Future(Int32).rejected(error)`.
    def self.rejected(error : Exception) : self
      future = new
      future.reject(error)
      future
    end

    # Makes a pending future.
    def initialize
    end

    # Completes the future with *value*. Returns `false`, changing nothing,
    # when it was already complete.
    def resolve(value : T) : Bool
      return false if @settled.swap(true, :acquire)
      @value = {value}
      finish
    end

    # Completes the future with *error*, which `#await` raises. Returns
    # `false`, changing nothing, when it was already complete.
    def reject(error : Exception) : Bool
      return false if @settled.swap(true, :acquire)
      @error = error
      finish
    end

    # Resolves the future with the block's value, or rejects it with what the
    # block raises.
    def complete(& : -> T) : Bool
      value = begin
        yield
      rescue ex
        return reject(ex)
      end
      resolve(value)
    end

    # Returns whether the future is complete.
    def done? : Bool
      @finished.get(:acquire)
    end

    # Returns whether the future completed with an exception.
    def failed? : Bool
      done? && !@error.nil?
    end

    # Waits until the future is complete and returns its value, or raises its
    # exception.
    def await : T
      @done.receive? unless done?
      outcome
    end

    # Like `#await`, but raises `TimeoutError` when the future is not complete
    # after *timeout*. The computation itself goes on; see `#cancel`.
    def await(timeout : Time::Span) : T
      unless done?
        select
        when @done.receive?
        when timeout(timeout)
          raise TimeoutError.new("Future not complete after #{timeout}") unless done?
        end
      end
      outcome
    end

    # Returns the value when the future resolved, `nil` while it is pending,
    # or raises its exception.
    def value? : T?
      outcome if done?
    end

    # Asks the computation to stop: for a `Runner#async` future, cancels the
    # runner operation its fiber waits on at the time, which then returns a
    # canceled `Result`. Returns `false` when the future is complete or has
    # no way to be canceled.
    def cancel : Bool
      return false if done?
      return false unless on_cancel = @on_cancel
      on_cancel.call
      true
    end

    # :nodoc:
    def attach(@fiber : Fiber, &@on_cancel : -> Nil) : Nil
    end

    # :nodoc:
    def attach(@fiber : Fiber) : Nil
    end

    private def finish : Bool
      @finished.set(true, :release)
      @done.close
      true
    end

    private def outcome : T
      if error = @error
        raise error
      end
      @value.not_nil![0]
    end
  end
end
