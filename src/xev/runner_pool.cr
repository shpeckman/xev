module Xev
  # A fixed set of `Runner`s, each with its own loop thread, to spread I/O
  # over several cores.
  #
  # `#pick` hands out the runners in turn. `Listener.tcp` accepts a pool
  # and opens one listener per runner on a shared port, so the kernel
  # spreads incoming connections over the runners.
  #
  # ```
  # pool = Xev::RunnerPool.new(4)
  # server = HTTP::Server.new { |ctx| ctx.response.print "hello" }
  # Xev::Listener.tcp(pool, "127.0.0.1", 8080).each { |l| server.bind l }
  # server.listen
  # ```
  class RunnerPool
    include Indexable(Runner)

    @runners : Array(Runner)
    @turn = Atomic(UInt32).new(0)

    # Creates *size* runners, each built like `Runner.new` with *backend*,
    # *entries*, *thread_pool*, *setup* and *spin*. *size* defaults to the
    # number of CPUs.
    #
    # Raises `ArgumentError` when *size* is less than one.
    def initialize(size : Int32 = System.cpu_count.to_i32, backend : BackendKind = :auto, entries : Int32 = 256,
                   thread_pool : ThreadPool = ThreadPool.default, setup : UringSetup = UringSetup::None,
                   spin : Time::Span = Time::Span.zero)
      raise ArgumentError.new("runner pool size must be positive") if size < 1
      @runners = Array(Runner).new(size)
      begin
        size.times { @runners << Runner.new(backend, entries, thread_pool, setup, spin) }
      rescue ex
        @runners.each(&.close)
        raise ex
      end
    end

    # Returns the number of runners.
    def size : Int32
      @runners.size
    end

    # :nodoc:
    def unsafe_fetch(index : Int) : Runner
      @runners.unsafe_fetch(index)
    end

    # Returns the next runner in turn.
    def pick : Runner
      @runners.unsafe_fetch(@turn.add(1, :relaxed) % @runners.size)
    end

    # Returns `true` once `#close` ran.
    def closed? : Bool
      @runners.first.closed?
    end

    # Closes every runner; see `Runner#close`.
    def close : Nil
      @runners.each(&.close)
    end
  end
end
