require "./future_callback"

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
  #
  # `Future.all` and `Future.any` combine futures and `#then` transforms
  # one's value, without a fiber per future:
  #
  # ```
  # a = Xev.async { File.read("a.txt") }
  # b = Xev.async { File.read("b.txt").to_i }
  # Xev::Future.all(a, b).await              # => {"…", 42}
  # Xev::Future.any(a, b.then(&.to_s)).await # => whichever is read first
  # ```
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
    @on_cancel : Proc(Bool)?
    @callbacks = Atomic(FutureCallback?).new(nil)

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

    # Returns a future that resolves to an array of the values of *futures*,
    # in their order, once all of them resolved; or that fails with the
    # first exception one of them raises.
    #
    # `#cancel` on it cancels every one of *futures*.
    def self.all(futures : Enumerable(Future(U))) : Future(Array(U)) forall U
      list = futures.to_a
      join(list, Future(Array(U)).new, -> { list.map(&.outcome) })
    end

    # Returns a future that resolves to a tuple of the values of *futures*,
    # each with its own type, once all of them resolved; or that fails with
    # the first exception one of them raises.
    #
    # ```
    # count = Xev.async { 1 }
    # name = Xev.async { "one" }
    # Xev::Future.all(count, name).await # => {1, "one"}
    # ```
    def self.all(*futures : *F) : Future forall F
      {% for f in F %}
        {% raise "Future.all takes futures, not #{f}" unless f < ::Xev::Future %}
      {% end %}
      {% begin %}
        join(futures, Future(typeof(Tuple.new({{ (0...F.size).map { |i| "futures[#{i}].outcome".id }.splat }}))).new,
          -> { Tuple.new({{ (0...F.size).map { |i| "futures[#{i}].outcome".id }.splat }}) })
      {% end %}
    end

    # Returns a future that resolves to the value of the first of *futures*
    # to resolve, or fails with the last exception once all of them failed.
    # The others keep running; cancel them when their work is no longer
    # needed. Raises `ArgumentError` when *futures* is empty.
    #
    # `#cancel` on it cancels every one of *futures*.
    def self.any(futures : Enumerable(Future(U))) : Future(U) forall U
      race(futures.to_a, Future(U).new)
    end

    # Same for futures of different types: the value type is their union.
    def self.any(*futures : *F) : Future forall F
      {% raise "Future.any needs a future" if F.size == 0 %}
      {% for f in F %}
        {% raise "Future.any takes futures, not #{f}" unless f < ::Xev::Future %}
      {% end %}
      {% begin %}
        race(futures, Future(typeof({{ (0...F.size).map { |i| "futures[#{i}].outcome".id }.splat }})).new)
      {% end %}
    end

    # Makes a pending future.
    def initialize
    end

    # Returns a future that resolves to the block's value for this future's
    # value, or fails with what this future or the block raises.
    #
    # The block runs in the fiber that completes this future, or at once when
    # it is complete already: keep it short, and start longer work with
    # `Xev.async`. `#cancel` on the new future cancels this one.
    #
    # ```
    # size = Xev.async { File.read("a.txt") }.then(&.bytesize)
    # size.await # => 1024
    # ```
    def then(&block : T -> U) : Future(U) forall U
      result = Future(U).new
      result.on_cancel { cancel }
      on_done { result.complete { block.call(outcome) } }
      result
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
    end

    # :nodoc:
    def attach(@fiber : Fiber, &@on_cancel : -> Bool) : Nil
    end

    # :nodoc:
    def attach(@fiber : Fiber) : Nil
    end

    # Runs *block* once the future is complete, at once when it is already.
    protected def on_done(&block : -> Nil) : Nil
      node = FutureCallback.new(block)
      head = @callbacks.get(:acquire)
      loop do
        break block.call if head.same?(FutureCallback::DONE)
        node.next = head
        head, ok = @callbacks.compare_and_set(head, node, :acquire_release, :acquire)
        break if ok
      end
    end

    # Sets what `#cancel` does: *block* returns whether it canceled anything.
    protected def on_cancel(&@on_cancel : -> Bool) : Nil
    end

    # The exception the future failed with; read once it is complete.
    protected def error : Exception?
      @error
    end

    protected def outcome : T
      if error = @error
        raise error
      end
      @value.not_nil![0]
    end

    # Completes *result* with *build*'s value once every one of *futures*
    # resolved, or with the first exception.
    private def self.join(futures : Indexable, result : Future(V), build : -> V) : Future(V) forall V
      result.on_cancel { cancel_all(futures) }
      return result.tap(&.complete { build.call }) if futures.empty?
      left = Atomic(Int32).new(futures.size)
      futures.each do |future|
        future.on_done do
          if error = future.error
            result.reject(error)
          elsif left.sub(1, :acquire_release) == 1
            result.complete { build.call }
          end
          nil
        end
      end
      result
    end

    # Completes *result* with the first value one of *futures* resolves to,
    # or with the last exception once all of them failed.
    private def self.race(futures : Indexable, result : Future(V)) : Future(V) forall V
      raise ArgumentError.new("Future.any needs a future") if futures.empty?
      result.on_cancel { cancel_all(futures) }
      left = Atomic(Int32).new(futures.size)
      futures.each do |future|
        future.on_done do
          if error = future.error
            result.reject(error) if left.sub(1, :acquire_release) == 1
          else
            result.resolve(future.outcome)
          end
          nil
        end
      end
      result
    end

    # Cancels each of *futures*; returns whether any was canceled.
    private def self.cancel_all(futures : Indexable) : Bool
      futures.reduce(false) { |canceled, future| future.cancel || canceled }
    end

    private def finish : Bool
      @finished.set(true, :release)
      @done.close
      run_callbacks
      true
    end

    # Runs the blocks `#on_done` registered, oldest first.
    private def run_callbacks : Nil
      newest = @callbacks.swap(FutureCallback::DONE, :acquire_release)
      oldest = nil
      while node = newest
        newest = node.next
        node.next = oldest
        oldest = node
      end
      while node = oldest
        oldest = node.next
        node.proc.call
      end
    end
  end
end
