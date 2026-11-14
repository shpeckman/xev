module Xev
  # Runs a `Loop` on its own thread and lets fibers wait on its operations.
  #
  # Every operation suspends the calling fiber until it finishes and returns
  # its `Result`; other fibers keep running meanwhile. Any number of fibers,
  # in any execution context, may share one runner.
  #
  # ```
  # runner = Xev::Runner.new
  # spawn { runner.timer(10.milliseconds) }
  # reader, writer = IO.pipe
  # spawn { runner.write(writer.fd, "ping".to_slice) }
  # buffer = Bytes.new(4)
  # runner.read(reader.fd, buffer).value # => 4
  # runner.close
  # ```
  class Runner
    @loop : Loop
    @async = Async.new
    @wake = Completion.new
    @mutex = Mutex.new
    @pending = Deque(Loop ->).new
    @inflight = Set(Completion).new
    @closing = false
    @closed = false

    # Creates a runner whose loop uses *backend*, *entries* and
    # *thread_pool* like `Loop.new`, and starts its thread.
    def initialize(backend : BackendKind = :auto, entries : Int32 = 256, thread_pool : ThreadPool = ThreadPool.default)
      @loop = Loop.new(backend, entries, thread_pool)
      @async.wait(@loop, @wake) do |l, _, _|
        drain(l)
        Action::Rearm unless @closing
      end
      @context = Fiber::ExecutionContext::Isolated.new("xev-runner") do
        @loop.run
      ensure
        @loop.close
        @async.close
      end
    end

    # Returns the backend of the runner's loop.
    def backend : BackendKind
      @loop.backend
    end

    def closed? : Bool
      @closed
    end

    # Cancels every pending operation, whose fibers then receive a canceled
    # `Result`, and stops the runner's thread once they all returned.
    #
    # Later operations raise `RuntimeError`.
    def close : Nil
      @mutex.synchronize do
        return if @closed
        @closed = true
      end
      @async.notify
      @context.wait
    end

    # Waits for *fd* to be readable into *buffer*; see `Loop#read`.
    def read(fd : Int32, buffer : Bytes) : Result
      await { |l, c, cb| l.read(c, fd, buffer, &cb) }
    end

    # :ditto:
    def pread(fd : Int32, buffer : Bytes, offset : Int64) : Result
      await { |l, c, cb| l.pread(c, fd, buffer, offset, &cb) }
    end

    # Writes *buffer* to *fd*; see `Loop#write`.
    def write(fd : Int32, buffer : Bytes) : Result
      await { |l, c, cb| l.write(c, fd, buffer, &cb) }
    end

    # :ditto:
    def pwrite(fd : Int32, buffer : Bytes, offset : Int64) : Result
      await { |l, c, cb| l.pwrite(c, fd, buffer, offset, &cb) }
    end

    # Receives into *buffer* from socket *fd*; see `Loop#recv`.
    def recv(fd : Int32, buffer : Bytes, flags : Int32 = 0) : Result
      await { |l, c, cb| l.recv(c, fd, buffer, flags, &cb) }
    end

    # Sends *buffer* on socket *fd*; see `Loop#send`.
    def send(fd : Int32, buffer : Bytes, flags : Int32 = 0) : Result
      await { |l, c, cb| l.send(c, fd, buffer, flags, &cb) }
    end

    # Receives a datagram into *buffer* and returns the result with the
    # sender's address; see `Loop#recvmsg`.
    def recvmsg(fd : Int32, buffer : Bytes, flags : Int32 = 0) : {Result, ::Socket::IPAddress?}
      address = nil
      result = await do |l, c, cb|
        l.recvmsg(c, fd, buffer, flags) do |loop, comp, r|
          address = comp.address
          cb.call(loop, comp, r)
        end
      end
      {result, address}
    end

    # Receives with the caller-owned *message*; see `Loop#recvmsg`.
    def recvmsg(fd : Int32, message : LibC::Msghdr*, flags : Int32 = 0) : Result
      await { |l, c, cb| l.recvmsg(c, fd, message, flags, &cb) }
    end

    # Sends *buffer* to *address*; see `Loop#sendmsg`.
    def sendmsg(fd : Int32, buffer : Bytes, address : ::Socket::Address, flags : Int32 = 0) : Result
      await { |l, c, cb| l.sendmsg(c, fd, buffer, address, flags, &cb) }
    end

    # Sends the caller-owned *message*; see `Loop#sendmsg`.
    def sendmsg(fd : Int32, message : LibC::Msghdr*, flags : Int32 = 0) : Result
      await { |l, c, cb| l.sendmsg(c, fd, message, flags, &cb) }
    end

    # Accepts a connection on *fd*; the result's value is the new socket.
    def accept(fd : Int32) : Result
      await { |l, c, cb| l.accept(c, fd, &cb) }
    end

    # Connects socket *fd* to *address*; see `Loop#connect`.
    def connect(fd : Int32, address : ::Socket::Address) : Result
      await { |l, c, cb| l.connect(c, fd, address, &cb) }
    end

    # Closes *fd*; see `Loop#close`.
    def close(fd : Int32) : Result
      await { |l, c, cb| l.close(c, fd, &cb) }
    end

    # Shuts down socket *fd*; see `Loop#shutdown`.
    def shutdown(fd : Int32, how : Shutdown = :both) : Result
      await { |l, c, cb| l.shutdown(c, fd, how, &cb) }
    end

    # Waits until *fd* is ready for *events*; see `Loop#poll`.
    def poll(fd : Int32, events : PollEvents = :in) : Result
      await { |l, c, cb| l.poll(c, fd, events, &cb) }
    end

    # Waits *after*; the result's `Result#trigger` tells expiry from
    # cancellation by `#close`.
    def timer(after : Time::Span) : Result
      await { |l, c, cb| l.timer(c, after, &cb) }
    end

    # Hands *op* to the loop thread and suspends until its callback runs.
    private def await(&op : Loop, Completion, Callback ->) : Result
      done = Channel(Result | Exception).new(1)
      submit = ->(l : Loop) do
        c = Completion.new
        begin
          op.call(l, c, Callback.new do |_, comp, r|
            @inflight.delete(comp)
            done.send(r)
            nil
          end)
          @inflight << c
        rescue ex
          done.send(ex)
        end
        nil
      end
      @mutex.synchronize do
        raise RuntimeError.new("Runner is closed") if @closed
        @pending << submit
      end
      @async.notify
      result = done.receive
      raise result if result.is_a?(Exception)
      result
    end

    # Runs on the loop thread: submits queued operations and, once `#close`
    # was called, cancels everything still in flight.
    private def drain(l : Loop) : Nil
      ops, closed = @mutex.synchronize do
        batch = @pending.dup
        @pending.clear
        {batch, @closed}
      end
      ops.each &.call(l)
      return unless closed
      @closing = true
      @inflight.each { |c| l.cancel(c, Completion.new) { nil } }
    end
  end
end
