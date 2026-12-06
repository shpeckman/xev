module Xev
  # Threads that run regular-file operations for `Loop`s on the epoll backend.
  #
  # Any number of loops may share one pool. Threads start on first use and
  # stay parked for the life of the process once started.
  #
  # ```
  # pool = Xev::ThreadPool.new(8)
  # loops = Array.new(2) { Xev::Loop.new(:epoll, thread_pool: pool) }
  # ```
  class ThreadPool
    # Returns the maximum number of threads.
    getter size : Int32

    @context : Fiber::ExecutionContext::Parallel?
    @mutex = Thread::Mutex.new

    # Creates a pool of at most *size* threads.
    #
    # Raises `ArgumentError` when *size* is less than one.
    def initialize(@size : Int32 = 4)
      raise ArgumentError.new("thread pool size must be positive") if size < 1
    end

    private DEFAULT = new

    # Returns the pool loops use unless given another.
    def self.default : ThreadPool
      DEFAULT
    end

    protected def spawn(&block : ->) : Nil
      context.spawn(name: "xev-task", &block)
    end

    # The context starts on first use: with `-Devloop=xev` every context
    # creates a `Loop`, whose default pool must not need a context yet.
    private def context : Fiber::ExecutionContext::Parallel
      @mutex.synchronize do
        @context ||= Fiber::ExecutionContext::Parallel.new("xev-pool", @size)
      end
    end
  end
end
