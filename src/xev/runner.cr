require "./runner/*"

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

    # Starts an operation on the loop thread from the arguments its last
    # argument points to; see `#await`.
    private alias Start = Proc(Loop, Completion, Callback, Void*, Nil)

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
    # The deadlines and scopes fibers are inside; loop thread only.
    @bounds : Bounds
    @closing = false
    @closed = false
    @spinner : Spinner? = nil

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
      @loop = Loop.new(backend, entries, thread_pool, setup)
      @bounds = Bounds.new(@inflight)
      @async.wait(@loop, @wake) do |l, _, _|
        drain(l)
        Action::Rearm unless @closing
      end
      @spinner = Spinner.new(@loop, spin) { |l| drain(l) } if spin > Time::Span.zero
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

    # Runs the block and returns its value; the operations the calling fiber
    # waits on once *span* passed end with a timed-out `Result`
    # (`Result#timed_out?`), so the `IO` of `Stream` raises
    # `IO::TimeoutError`. Operations of other fibers, and those on the thread
    # pool, are not affected. An inner deadline cannot outlast an outer one.
    #
    # ```
    # runner.deadline(5.seconds) do
    #   request = stream.gets
    #   stream.puts(handle(request))
    # end
    # ```
    def deadline(span : Time::Span, & : -> T) : T forall T
      deadline(Time.instant + span) { yield }
    end

    # Runs the block with the calling fiber's operations ending at *at*.
    private def deadline(at : Time::Instant, & : -> T) : T forall T
      fiber = Fiber.current
      cancellation = Cancellation.new
      post do |l|
        @bounds.arm(l, cancellation, at)
        @bounds.push(fiber, cancellation)
      end
      begin
        yield
      ensure
        begin
          post do |l|
            @bounds.pop(fiber)
            @bounds.disarm(l, cancellation)
          end
        rescue RuntimeError
          # The runner closed: its loop thread holds no deadline any more.
        end
      end
    end

    # Runs the block with a `Scope` and returns its value once every fiber
    # the block started with `Scope#async` finished.
    #
    # The first exception the block or a child fiber raises cancels the
    # runner operations of the block and of the other children, also those
    # they start later: they receive a canceled `Result`, and `Stream`s raise
    # `IO::Error`. `#scope` raises that exception once every child finished.
    #
    # With *timeout*, those operations end like those of `#deadline` once
    # *timeout* passed.
    #
    # ```
    # page = runner.scope(timeout: 2.seconds) do |s|
    #   user = s.async { fetch_user(stream_a) }
    #   posts = s.async { fetch_posts(stream_b) }
    #   render(user.await, posts.await)
    # end
    # ```
    #
    # Cancellation reaches only operations on this runner: a child blocked
    # in a `Channel`, `sleep` or another event loop keeps the scope open
    # until it returns.
    def scope(timeout : Time::Span? = nil, & : Scope -> T) : T forall T
      scope = Scope.new(self, timeout)
      value = begin
        yield scope
      rescue ex
        scope.fail(ex)
        scope.finish
        raise ex
      end
      scope.finish
      value
    end

    # Ends the operations of the fibers inside *cancellation* at *at*.
    protected def schedule(cancellation : Cancellation, at : Time::Instant) : Nil
      post { |l| @bounds.arm(l, cancellation, at) }
    end

    # Stops waiting for the time of *cancellation*.
    protected def unschedule(cancellation : Cancellation) : Nil
      post { |l| @bounds.disarm(l, cancellation) }
    end

    # Puts the calling fiber inside *cancellation*.
    protected def enter(cancellation : Cancellation) : Nil
      fiber = Fiber.current
      post { |_| @bounds.push(fiber, cancellation) }
    end

    # Takes the calling fiber out of the innermost cancellation it entered.
    protected def leave : Nil
      fiber = Fiber.current
      post { |_| @bounds.pop(fiber) }
    end

    # Cancels the operations of the fibers inside *cancellation*, now and
    # later.
    protected def cancel(cancellation : Cancellation) : Nil
      post { |l| @bounds.stop(l, cancellation, Errno::ECANCELED) }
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
      args = {fd, buffer, flags}
      request, outcome = submit(nil, pointerof(args)) { |l, c, cb, a| l.recvmsg(c, *a.value, &cb) }
      address = request.completion.address if outcome.is_a?(Result)
      {release(request, outcome), address}
    end

    # Like `#recvmsg`, but also returns Unix socket peers; see
    # `Completion#socket_address`.
    def recv_from(fd : Int32, buffer : Bytes, flags : Int32 = 0, timeout : Time::Span? = nil) : {Result, ::Socket::Address?}
      args = {fd, buffer, flags, timeout}
      request, outcome = submit(nil, pointerof(args)) do |l, c, cb, a|
        c.wide_address = true
        l.recvmsg(c, *a.value, &cb)
      end
      address = request.completion.socket_address if outcome.is_a?(Result)
      {release(request, outcome), address}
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

    # Reads from *fd* into *buffers* in order; see `Loop#readv`.
    await_op readv

    # Writes *buffers* to *fd* in order; see `Loop#writev`.
    await_op writev

    # Truncates or extends file *fd* to *length* bytes; see `Loop#ftruncate`.
    await_op ftruncate

    # Allocates *length* bytes of file *fd*; see `Loop#fallocate`.
    await_op fallocate

    # Creates hard link *to* for *from*; see `Loop#link`.
    await_op link

    # Creates symbolic link *path* to *target*; see `Loop#symlink`.
    await_op symlink

    # Declares how a range of file *fd* will be used; see `Loop#fadvise`.
    await_op fadvise

    # Writes back a range of file *fd*; see `Loop#sync_file_range`.
    await_op sync_file_range

    # Copies bytes between pipes without consuming them; see `Loop#tee`.
    await_op tee

    # Reads an extended attribute; the result's value is its size. See
    # `Loop#getxattr`.
    await_op getxattr

    # Sets an extended attribute; see `Loop#setxattr`.
    await_op setxattr

    # Creates a socket; the result's value is the new fd. See `Loop#socket`.
    await_op socket

    # Binds socket *fd* to *address*; see `Loop#bind`.
    await_op bind

    # Marks socket *fd* as accepting connections; see `Loop#listen`.
    await_op listen

    # Waits for a wake on *address* while it holds *expected*; see
    # `Loop#futex_wait`.
    await_op futex_wait

    # Wakes up to *count* waiters on *address*; see `Loop#futex_wake`.
    await_op futex_wake

    # Returns the metadata of *path*, or `nil` with the failed result; see
    # `Loop#stat`.
    def stat(path : String, follow_symlinks : Bool = true, dir : Int32 = LibXev::AT_FDCWD) : {Result, Stat?}
      args = {path, follow_symlinks, dir}
      request, outcome = submit(nil, pointerof(args)) { |l, c, cb, a| l.stat(c, *a.value, &cb) }
      stat = request.completion.stat if outcome.is_a?(Result)
      {release(request, outcome), stat}
    end

    # Returns the metadata of open *fd*; see `Loop#fstat`.
    def fstat(fd : Int32) : {Result, Stat?}
      request, outcome = submit(nil, pointerof(fd)) { |l, c, cb, a| l.fstat(c, a.value, &cb) }
      stat = request.completion.stat if outcome.is_a?(Result)
      {release(request, outcome), stat}
    end

    # Runs *task* on the loop's thread pool and returns its result as the
    # result's value; negative values are `-errno`. See `Loop#work`.
    def work(&task : -> Int32) : Result
      await(nil, pointerof(task)) { |l, c, cb, a| l.work(c, a.value, &cb) }
    end

    # Resolves *host*; see `DNS.resolve`. Raises `Socket::Addrinfo::Error`
    # when the lookup fails.
    def resolve(host : String, service : Int32 | String | Nil = nil,
                family : ::Socket::Family = ::Socket::Family::UNSPEC,
                type : ::Socket::Type = ::Socket::Type::STREAM,
                protocol : ::Socket::Protocol = ::Socket::Protocol::IP) : Array(::Socket::Addrinfo)
      value = nil
      # Captures *value*, so a lookup allocates its closure.
      await(nil, Pointer(Void).null) do |l, c, cb, _|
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
      await(nil, pointerof(async)) { |l, c, cb, a| a.value.wait(l, c, &cb) }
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
      # Captures *value*, so a wait allocates its closure.
      await(nil, Pointer(Void).null) do |l, c, cb, _|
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
        true
      rescue RuntimeError
        # A closed runner already canceled its operations.
        false
      end
      future
    end

    # Runs the operation *start* begins with *args* on the loop thread and
    # suspends until its callback ran. With a *group*, fails with
    # `ECANCELED` without starting once the group is closed.
    #
    # *args* points to the calling fiber's stack, which outlives the operation
    # since the fiber waits for it. A *start* block that captures nothing, but
    # reads its arguments through *args*, keeps the operation allocation-free.
    protected def await(group : Group?, args : T*, &start : Loop, Completion, Callback, T* ->) : Result forall T
      request, outcome = submit(group, args, &start)
      release(request, outcome)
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

    # Idle requests kept beyond this many are left to the garbage collector.
    private MAX_IDLE = 1024

    # Hands the operation of `#await` to the loop thread and suspends until
    # its callback ran. Returns the request, whose completion the caller may
    # read until `#release`, and the outcome.
    private def submit(group : Group?, args : T*, &start : Loop, Completion, Callback, T* ->) : {Request, Result | Exception} forall T
      # Erases T: a pointer argument passes the same way whatever it points to.
      op = Start.new(start.pointer, start.closure_data)
      request = @mutex.synchronize do
        raise RuntimeError.new("Runner is closed") if @closed
        r = @idle.pop? || Request.new(self)
        r.fiber = Fiber.current
        r.op = op
        r.args = args.as(Void*)
        r.group = group
        enqueue(r)
        r
      end
      {request, request.done.receive}
    end

    # Pools *request* and returns *outcome*, raising it when it is an
    # exception.
    private def release(request : Request, outcome : Result | Exception) : Result
      request.op = nil
      request.args = Pointer(Void).null
      request.group = nil
      c = request.completion
      c.buffer = Bytes.empty unless c.op.stat?
      @mutex.synchronize { @idle << request if @idle.size < MAX_IDLE }
      raise outcome if outcome.is_a?(Exception)
      outcome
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
      if errno = @bounds.stopped(request.fiber)
        request.done.send(Result.new(Op::Noop, -errno.value))
        return
      end
      @inflight[request.fiber] = c
      group.ops << c if group
      request.op.not_nil!.call(l, c, request.callback, request.args)
    rescue ex
      @inflight.delete(request.fiber) if @inflight[request.fiber]?.same?(c)
      group.ops.delete(c) if group && c
      request.done.send(ex)
    end

    # Runs on the loop thread when the operation of *request* finished.
    protected def finish(request : Request, c : Completion, result : Result) : Nil
      @spinner.try &.finished
      @inflight.delete(request.fiber) if @inflight[request.fiber]?.same?(c)
      request.group.try &.ops.delete(c)
      if result.canceled? && (errno = @bounds.stopped(request.fiber))
        result = Result.new(result.op, -errno.value)
      end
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
      if spinner = @spinner
        @async.notify if spinner.queued(@pending.size)
      elsif @pending.size == 1
        # A non-empty queue was already signalled and not yet drained.
        @async.notify
      end
    end

    # Runs on the loop thread: submits queued operations and, once `#close`
    # was called, cancels everything still in flight.
    private def drain(l : Loop) : Nil
      ops, closed = @mutex.synchronize do
        batch = @pending
        @pending = @draining
        @spinner.try &.drained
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
