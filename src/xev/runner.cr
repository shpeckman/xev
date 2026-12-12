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
    include Ops

    @loop : Loop
    @async = Async.new
    @wake = Completion.new
    @mutex = Mutex.new
    @pending = Deque(Request | Proc(Loop, Nil)).new
    # The batch `#drain` runs, swapped with `@pending`; loop thread only.
    @draining = Deque(Request | Proc(Loop, Nil)).new
    # Requests of finished `#await` calls, kept for the next ones.
    @idle = [] of Request
    # Completions in flight by the fiber waiting on them; loop thread only.
    @inflight = {} of Fiber => Completion
    @closing = false
    @closed = false
    # `@pending.size`, readable without the lock.
    @queued = Atomic(Int32).new(0)
    # With `@spin`: whether the loop thread may be waiting in the kernel, so
    # `#enqueue` has to wake it.
    @blocking = Atomic(Bool).new(true)
    # Whether an operation finished since the last wait; loop thread only.
    @busy = false
    @spin : Time::Span
    @prepare = Completion.new
    @check = Completion.new

    # Creates a runner whose loop uses *backend*, *entries*, *thread_pool*
    # and *setup* like `Loop.new`, and starts its thread.
    #
    # With a positive *spin*, the thread busy-waits up to *spin* for the next
    # operation after one finishes instead of sleeping in the kernel. That
    # cuts the latency of a fiber issuing operations one after another, at
    # the cost of CPU time and of throughput with many concurrent fibers;
    # a few microseconds is enough.
    def initialize(backend : BackendKind = :auto, entries : Int32 = 256, thread_pool : ThreadPool = ThreadPool.default,
                   setup : UringSetup = UringSetup::None, spin : Time::Span = Time::Span.zero)
      @spin = spin
      @loop = Loop.new(backend, entries, thread_pool, setup)
      @async.wait(@loop, @wake) do |l, _, _|
        drain(l)
        Action::Rearm unless @closing
      end
      if spin > Time::Span.zero
        @loop.prepare(@prepare) do |l, _, _|
          before_wait(l)
          Action::Rearm
        end
        @loop.check(@check) do |_, _, _|
          @blocking.set(false, :relaxed)
          Action::Rearm
        end
      end
      @context = Fiber::ExecutionContext::Isolated.new("xev-runner") do
        @loop.run
      ensure
        @loop.close
      end
    end

    # Returns the backend of the runner's loop.
    def backend : BackendKind
      @loop.backend
    end

    def closed? : Bool
      @closed
    end

    # Cancels the operation *fiber* is waiting on, if any; that fiber then
    # receives a canceled `Result` or, for the watcher waits, raises the
    # `Error`. Operations that already finished, or that run on the thread
    # pool, are not affected.
    def cancel(fiber : Fiber) : Nil
      post do |l|
        if c = @inflight[fiber]?
          l.cancel(c, Completion.new) { nil } if c.state.active? || c.state.adding?
        end
      end
    end

    # Cancels every pending operation, whose fibers then receive a canceled
    # `Result`, and stops the runner's thread once they all returned.
    #
    # Later operations raise `RuntimeError`.
    def close : Nil
      @mutex.synchronize do
        return if @closed
        @closed = true
        # Under the lock: the thread stops once `#drain` sees `@closed`, and
        # the eventfd closes below only after no `#post` can still write it.
        @async.notify
      end
      @context.wait
      @async.close
    end

    # Reads from *fd* into *buffer*; see `Loop#read`.
    await_op read, having: buffer

    # Reads from *fd* at *offset* into *buffer*; see `Loop#pread`.
    await_op pread

    # Writes *buffer* to *fd*; see `Loop#write`.
    await_op write

    # Writes *buffer* to *fd* at *offset*; see `Loop#pwrite`.
    await_op pwrite

    # Receives into *buffer* from socket *fd*; see `Loop#recv`.
    await_op recv, having: buffer

    # Sends *buffer* on socket *fd*; see `Loop#send`.
    await_op send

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

    # Like `#recvmsg`, but also returns Unix socket peers; see
    # `Completion#socket_address`.
    def recv_from(fd : Int32, buffer : Bytes, flags : Int32 = 0, timeout : Time::Span? = nil) : {Result, ::Socket::Address?}
      address = nil
      result = await do |l, c, cb|
        c.wide_address = true
        l.recvmsg(c, fd, buffer, flags, timeout) do |loop, comp, r|
          address = comp.socket_address
          cb.call(loop, comp, r)
        end
      end
      {result, address}
    end

    # Receives with the caller-owned *message*; see `Loop#recvmsg`.
    await_op recvmsg, having: message

    # Sends *buffer* to *address*; see `Loop#sendmsg`.
    await_op sendmsg, having: buffer

    # Sends the caller-owned *message*; see `Loop#sendmsg`.
    await_op sendmsg, having: message

    # Accepts a connection on *fd*; the result's value is the new socket.
    await_op accept, skip: [multishot]

    # Connects socket *fd* to *address*; see `Loop#connect`.
    await_op connect

    # Closes *fd*; see `Loop#close`.
    await_op close

    # Shuts down socket *fd*; see `Loop#shutdown`.
    await_op shutdown

    # Waits until *fd* is ready for *events*; see `Loop#poll`.
    await_op poll

    # Waits *after*; the result's `Result#trigger` tells expiry from
    # cancellation by `#close`.
    await_op timer

    # Moves bytes between *fd_in* and *fd_out*, one of them a pipe; see
    # `Loop#splice`.
    await_op splice

    # Sends file *fd_in* to socket *fd_out*; see `Loop#sendfile`.
    await_op sendfile

    # Opens *path*; the result's value is the new fd. See `Loop#open`.
    await_op open

    # Flushes *fd* to storage; see `Loop#fsync`.
    await_op fsync

    # Renames *from* to *to*; see `Loop#rename`.
    await_op rename

    # Removes *path*; see `Loop#unlink`.
    await_op unlink

    # Creates directory *path*; see `Loop#mkdir`.
    await_op mkdir

    # Returns the metadata of *path*, or `nil` with the failed result; see
    # `Loop#stat`.
    def stat(path : String, follow_symlinks : Bool = true, dir : Int32 = LibXev::AT_FDCWD) : {Result, Stat?}
      stat = nil
      result = await do |l, c, cb|
        l.stat(c, path, follow_symlinks, dir) do |loop, comp, r|
          stat = comp.stat
          cb.call(loop, comp, r)
        end
      end
      {result, stat}
    end

    # Returns the metadata of open *fd*; see `Loop#fstat`.
    def fstat(fd : Int32) : {Result, Stat?}
      stat = nil
      result = await do |l, c, cb|
        l.fstat(c, fd) do |loop, comp, r|
          stat = comp.stat
          cb.call(loop, comp, r)
        end
      end
      {result, stat}
    end

    # Runs *task* on the loop's thread pool and returns its result as the
    # result's value; negative values are `-errno`. See `Loop#work`.
    def work(&task : -> Int32) : Result
      await { |l, c, cb| l.work(c, task, &cb) }
    end

    # Resolves *host*; see `DNS.resolve`. Raises `Socket::Addrinfo::Error`
    # when the lookup fails.
    def resolve(host : String, service : Int32 | String | Nil = nil,
                family : ::Socket::Family = ::Socket::Family::UNSPEC,
                type : ::Socket::Type = ::Socket::Type::STREAM,
                protocol : ::Socket::Protocol = ::Socket::Protocol::IP) : Array(::Socket::Addrinfo)
      value = nil
      await do |l, c, cb|
        DNS.resolve(l, c, host, service, family, type, protocol) do |loop, comp, v|
          value = v
          cb.call(loop, comp, Result.new(Op::Work, 0))
        end
      end
      case outcome = value
      in Exception then raise outcome
      in Array     then outcome
      in Nil       then raise Error.new(Op::Work, Errno::ECANCELED)
      end
    end

    # Waits for *async*'s next `Async#notify`.
    def wait(async : Async) : Result
      await { |l, c, cb| async.wait(l, c, &cb) }
    end

    # Waits until *process* exits and returns its status. Raises `Error`
    # when canceled.
    def wait(process : Process) : ::Process::Status
      watch(process)
    end

    # Waits for the next delivery of *signal*'s signal and returns how many
    # arrived. Raises `Error` when canceled.
    def wait(signal : Signal) : Int32
      watch(signal)
    end

    # Waits for the next events of *inotify*. Raises `Error` when canceled.
    def wait(inotify : Inotify) : Array(Inotify::Event)
      watch(inotify)
    end

    # Waits on a watcher whose callback yields a value or an `Error`.
    private def watch(watcher)
      value = nil
      await do |l, c, cb|
        watcher.wait(l, c) do |loop, comp, v|
          value = v
          cb.call(loop, comp, Result.new(Op::Noop, 0))
        end
      end
      outcome = value
      raise outcome if outcome.is_a?(Error)
      outcome.not_nil!
    end

    # Runs *block* in a new fiber and returns its `Future`, whose
    # `Future#cancel` cancels the operation of this runner that fiber waits
    # on at the time.
    #
    # ```
    # runner = Xev::Runner.new
    # page = runner.async { runner.read(fd, buffer).value }
    # # … other work …
    # page.await # => bytes read
    # ```
    def async(name : String? = nil, &block : -> T) : Future(T) forall T
      future = Future(T).new
      fiber = spawn(name: name) { future.complete { block.call } }
      future.attach(fiber) do
        cancel(fiber)
      rescue RuntimeError
        # A closed runner already canceled its operations.
      end
      future
    end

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

    # Like `#await`, for an operation of *group*: fails with `ECANCELED`
    # without starting once the group is closed.
    protected def await(group : Group, &op : Loop, Completion, Callback ->) : Result
      await(op, group)
    end

    # Closes *group* and cancels its operations in flight. Operations of the
    # group submitted later fail with `ECANCELED`. Returns `false` when the
    # group was already closed.
    protected def close(group : Group) : Bool
      return false unless group.close
      begin
        post do |l|
          group.ops.each do |c|
            l.cancel(c, Completion.new) { nil } if c.state.active? || c.state.adding?
          end
        end
      rescue RuntimeError
        # The runner closed, which cancels everything anyway.
      end
      true
    end

    # One `#await` call: the completion, the channel the fiber waits on and
    # the callback that fills it. Reused by later calls once the fiber has
    # its result, so an operation allocates nothing beyond its own block.
    private class Request
      getter completion = Completion.new
      getter done = Channel(Result | Exception).new(1)
      getter callback : Callback = NOOP
      property fiber : Fiber = Fiber.current
      property op : Proc(Loop, Completion, Callback, Nil)? = nil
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

    # Idle requests kept beyond this many are left to the garbage collector.
    private MAX_IDLE = 1024

    # Hands *op* to the loop thread and suspends until its callback runs.
    private def await(&op : Loop, Completion, Callback ->) : Result
      await(op, nil)
    end

    private def await(op : Proc(Loop, Completion, Callback, Nil), group : Group?) : Result
      request = @mutex.synchronize do
        raise RuntimeError.new("Runner is closed") if @closed
        r = @idle.pop? || Request.new(self)
        r.fiber = Fiber.current
        r.op = op
        r.group = group
        enqueue(r)
        r
      end
      result = request.done.receive
      request.op = nil
      request.group = nil
      c = request.completion
      c.buffer = Bytes.empty unless c.op.stat?
      @mutex.synchronize { @idle << request if @idle.size < MAX_IDLE }
      raise result if result.is_a?(Exception)
      result
    end

    # Runs on the loop thread: starts the operation of *request*.
    private def start(l : Loop, request : Request) : Nil
      c = request.renew
      c.wide_address = false
      group = request.group
      if group && group.closed?
        request.done.send(Result.new(Op::Noop, -Errno::ECANCELED.value))
        return
      end
      @inflight[request.fiber] = c
      group.ops << c if group
      request.op.not_nil!.call(l, c, request.callback)
    rescue ex
      @inflight.delete(request.fiber) if @inflight[request.fiber]?.same?(c)
      group.ops.delete(c) if group && c
      request.done.send(ex)
    end

    # Runs on the loop thread when the operation of *request* finished.
    protected def finish(request : Request, c : Completion, result : Result) : Nil
      @busy = true
      @inflight.delete(request.fiber) if @inflight[request.fiber]?.same?(c)
      request.group.try &.ops.delete(c)
      request.done.send(result)
    end

    # Runs *block* on the loop thread.
    private def post(&block : Loop ->) : Nil
      @mutex.synchronize do
        raise RuntimeError.new("Runner is closed") if @closed
        enqueue(block)
      end
    end

    # Queues *item* for `#drain`; the caller holds `@mutex`.
    private def enqueue(item : Request | Proc(Loop, Nil)) : Nil
      @pending << item
      @queued.set(@pending.size, :sequentially_consistent)
      if @spin > Time::Span.zero
        # Pairs with `#before_wait`: either the loop thread sees the queued
        # item before it waits, or this sees it may wait and wakes it.
        @async.notify if @blocking.get(:sequentially_consistent) && @blocking.swap(false, :sequentially_consistent)
      elsif @pending.size == 1
        # A non-empty queue was already signalled and not yet drained.
        @async.notify
      end
    end

    # Runs on the loop thread before each wait in the kernel when spinning:
    # after a round that finished operations, waits up to `@spin` for the
    # next one, then submits what is queued.
    private def before_wait(l : Loop) : Nil
      if @busy
        @busy = false
        deadline = Time.instant + @spin
        until @queued.get(:relaxed) > 0 || Time.instant >= deadline
          Intrinsics.pause
        end
      end
      drain(l) if @queued.get(:acquire) > 0
      @blocking.set(true, :sequentially_consistent)
      drain(l) if @queued.get(:sequentially_consistent) > 0
    end

    # Runs on the loop thread: submits queued operations and, once `#close`
    # was called, cancels everything still in flight.
    private def drain(l : Loop) : Nil
      ops, closed = @mutex.synchronize do
        batch = @pending
        @pending = @draining
        @queued.set(0, :relaxed)
        {batch, @closed}
      end
      begin
        ops.each do |item|
          case item
          in Request then start(l, item)
          in Proc    then item.call(l)
          end
        end
      ensure
        ops.clear
        @draining = ops
      end
      return unless closed
      @closing = true
      @inflight.each_value { |c| l.cancel(c, Completion.new) { nil } }
    end
  end
end
