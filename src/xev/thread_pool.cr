module Xev
  # Threads that run blocking work for `Loop`s: regular-file operations on
  # the epoll backend, operations the kernel lacks, and `Loop#work` tasks.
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

    @tasks = Deque(->).new
    @mutex = Thread::Mutex.new
    @ready = Thread::ConditionVariable.new
    @threads = 0
    @idle = 0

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

    # Runs *block* on a pool thread. Safe from any thread or fiber: it
    # creates no fiber, since the loop may run on the stack of a dying fiber,
    # which a new fiber in the same thread would reuse.
    protected def spawn(&block : ->) : Nil
      index = @mutex.synchronize do
        @tasks.push(block)
        if @idle > 0
          @ready.signal
          nil
        elsif @threads < @size
          @threads += 1
          @threads - 1
        end
      end
      Fiber::ExecutionContext::Isolated.new("xev-pool-#{index}") { work } if index
    end

    private def work : Nil
      loop do
        task = @mutex.synchronize do
          while @tasks.empty?
            @idle += 1
            @ready.wait(@mutex)
            @idle -= 1
          end
          @tasks.shift
        end
        task.call
      end
    end
  end
end
