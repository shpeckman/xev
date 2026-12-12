{% if flag?("evloop=xev") %}
  {% if compare_versions(Crystal::VERSION, "1.22.0") < 0 %}
    {% raise "-Devloop=xev needs Crystal 1.22 or later" %}
  {% end %}

  abstract class Crystal::EventLoop
    # :nodoc:
    def self.backend_class
      Xev::EventLoop
    end
  end

  module Crystal::System::FileDescriptor
    # Fibers waiting in `Xev::EventLoop` on this fd; closing cancels them.
    @__xev_waiters = Atomic(Int32).new(0)

    # Whether io_uring reads try `RWF_NOWAIT` first; cleared when the file
    # system does not support it.
    # :nodoc:
    property? __xev_nowait = true

    # Whether io_uring writes try `RWF_NOWAIT` first; cleared when the file
    # system does not support it.
    # :nodoc:
    property? __xev_nowait_write = true

    # Whether the next read of this pipe waits in the event loop without
    # trying first.
    # :nodoc:
    property __xev_guess = Xev::EventLoop::ReadGuess.new

    # Whether the fd is a pipe: `nil` until a short read asks.
    # :nodoc:
    property __xev_pipe : Bool? = nil

    # :nodoc:
    def __xev_wait(&)
      @__xev_waiters.add(1, :sequentially_consistent)
      begin
        yield
      ensure
        @__xev_waiters.sub(1, :relaxed)
      end
    end

    # :nodoc:
    def __xev_waiting? : Bool
      @__xev_waiters.get(:sequentially_consistent) > 0
    end
  end

  module Crystal::System::Socket
    # Fibers waiting in `Xev::EventLoop` on this fd; closing cancels them.
    @__xev_waiters = Atomic(Int32).new(0)

    # Whether the next read of this stream socket waits in the event loop
    # without trying first.
    # :nodoc:
    property __xev_guess = Xev::EventLoop::ReadGuess.new

    # :nodoc:
    def __xev_wait(&)
      @__xev_waiters.add(1, :sequentially_consistent)
      begin
        yield
      ensure
        @__xev_waiters.sub(1, :relaxed)
      end
    end

    # :nodoc:
    def __xev_waiting? : Bool
      @__xev_waiters.get(:sequentially_consistent) > 0
    end
  end

  module Crystal::System::Addrinfo
    # Same as the standard library's, except that the lookup runs on the
    # event loop's thread pool: the calling fiber waits there while the
    # other fibers of its execution context keep running.
    def self.getaddrinfo(domain, service, family, type, protocol, timeout, flags = 0) : Handle
      hints = LibC::Addrinfo.new
      hints.ai_family = (family || ::Socket::Family::UNSPEC).to_i32
      hints.ai_socktype = type
      hints.ai_protocol = protocol

      if service.is_a?(Int)
        flags |= LibC::AI_NUMERICSERV
        # glibc mishandles out-of-range numeric services.
        unless 0 <= service <= UInt16::MAX
          raise ::Socket::Addrinfo::Error.from_os_error(nil, Errno.new(LibC::EAI_SERVICE), domain: domain, type: type, protocol: protocol, service: service)
        end
      end
      hints.ai_flags = flags

      ptr = Pointer(LibC::Addrinfo).null
      ret, errno = Xev::EventLoop.getaddrinfo(domain, service.to_s, pointerof(hints), pointerof(ptr))
      unless ret.zero?
        if ret == LibC::EAI_SYSTEM
          raise ::Socket::Addrinfo::Error.from_os_error nil, errno, domain: domain
        end
        raise ::Socket::Addrinfo::Error.from_os_error(nil, Errno.new(ret), domain: domain, type: type, protocol: protocol, service: service)
      end
      ptr
    end
  end

  # On Linux the standard library still compiles the epoll event loop. Its
  # timer events would call `add_timer` on any event loop; cast so they only
  # type against `Polling`, which never runs here.
  class Crystal::EventLoop::Polling::FiberEvent
    def add(timeout : Time::Span, timeout_select_action : Channel::TimeoutAction? = nil) : Nil
      now = Crystal::System::Time.instant
      @event.wake_at = now + timeout
      @event.timeout_select_action = timeout_select_action
      EventLoop.current.as(Crystal::EventLoop::Polling).add_timer(pointerof(@event))
    end

    def delete : Nil
      return unless @event.wake_at?

      EventLoop.current.as(Crystal::EventLoop::Polling).delete_timer(pointerof(@event))
      clear
    end
  end

  class Fiber
    # The request this fiber waits on; reused for each of its operations.
    # :nodoc:
    property __xev_request : Xev::EventLoop::Request?

    # The event behind this fiber's `select` timeouts; reused for each.
    # :nodoc:
    property __xev_timeout : Xev::EventLoop::TimeoutEvent?
  end

  module Xev
    # Crystal's event loop running on a `Loop`, so `IO::FileDescriptor`,
    # `File`, `Socket`, `sleep`, `select` timeouts and everything built on them
    # (`HTTP::Server`, `OpenSSL::SSL::Socket`, …) run on io_uring or epoll.
    #
    # Selected at compile time with `-Devloop=xev`; each execution context gets
    # its own loop. The `XEV_BACKEND` environment variable (`io_uring` or
    # `epoll`) overrides the automatic backend choice.
    #
    # Fibers on any thread submit operations through a lock-free queue; the
    # thread holding the event loop lock drives the `Loop` and resumes the
    # fibers whose operations finished. Sockets and pipes try the system call
    # first and only wait in the loop when it would block. On io_uring, file
    # reads, writes and opens run asynchronously in the kernel.
    class EventLoop < Crystal::EventLoop
      {% unless flag?(:without_mt) %}
        include Crystal::EventLoop::Lock
      {% end %}

      def self.default_file_blocking? : Bool
        false
      end

      def self.default_socket_blocking? : Bool
        false
      end

      # Returns the backend new event loops use, from `XEV_BACKEND`.
      def self.backend : BackendKind
        case ENV["XEV_BACKEND"]?
        when "io_uring", "uring" then BackendKind::IoUring
        when "epoll"             then BackendKind::Epoll
        else                          BackendKind::Auto
        end
      end

      # :nodoc:
      # Per-fd guess whether a read after a short one would fail, so it can
      # wait in the loop without trying. A short read means the pipe or
      # socket was drained, but a writer on the same thread often refills it
      # before the next read, so tries after short reads train a score: hits
      # lower it, misses raise it, and reads skip the try while it is high.
      # Every `EXPLORE`th skip tries anyway, so a changed pattern is learned.
      # A wrong skip only costs the trip to the loop, which tries before it
      # waits.
      #
      # Bits: 0 drained, 1-2 score (0-3, skips from `THRESHOLD`), 3-7 skips
      # since the last try.
      struct ReadGuess
        private DRAINED     = 1_u8
        private SCORE_SHIFT = 1
        private SCORE_MASK  = 0b11_u8
        private SKIP_SHIFT  = 3
        private THRESHOLD   = 2
        private EXPLORE     = 16

        def initialize(@bits : UInt8 = (THRESHOLD << SCORE_SHIFT).to_u8)
        end

        def skip? : Bool
          @bits & DRAINED != 0 && score >= THRESHOLD && @bits >> SKIP_SHIFT < EXPLORE - 1
        end

        # Counts a read that skipped its try.
        def skipped : self
          ReadGuess.new(@bits &+ (1_u8 << SKIP_SHIFT))
        end

        # Notes a try that found data.
        def hit : self
          trained(Math.max(score - 1, 0))
        end

        # Notes a try that would have blocked.
        def missed : self
          trained(Math.min(score + 1, SCORE_MASK.to_i32))
        end

        # Notes whether the read that finished was *short*.
        def read(short : Bool) : self
          ReadGuess.new(short ? @bits | DRAINED : @bits & ~DRAINED)
        end

        private def score : Int32
          ((@bits >> SCORE_SHIFT) & SCORE_MASK).to_i32
        end

        # Only a try right after a short read says anything about the next
        # one; it also restarts the skip count.
        private def trained(score : Int32) : self
          return self if @bits & DRAINED == 0
          ReadGuess.new(DRAINED | (score.to_u8 << SCORE_SHIFT))
        end
      end

      # A fiber's pending operation, or a message for the loop thread.
      # :nodoc:
      class Request
        enum Kind : UInt8
          # Adds the prepared completion.
          Submit
          # Starts a timer for `after`.
          Timer
          # Runs `call` with the loop.
          Call
          # Stops the select timeout timer `peer`.
          Cancel
          # Cancels every request waiting on `fd`.
          CancelFd
        end

        getter completion = Completion.new
        property kind = Kind::Submit
        property fiber : Fiber?
        property io : IO?
        property fd = -1
        property after = ::Time::Span.zero
        property call : Proc(Loop, Nil)?
        # A select timeout's timer and the request that cancels it.
        property peer : Request?
        property action : Channel::TimeoutAction?
        property result = Result.new(Op::Noop, 0)
        property qnext : Request?
        property? timeout_event = false
        # Loop thread only: the fiber side is done with this select timeout.
        property? disarmed = false
        # For a select timeout timer: `IDLE` for its fiber to arm, `QUEUED`
        # for the loop thread, `DROPPED` when deleted while still queued,
        # `STARTED` once the loop thread dispatched it, until it settles.
        getter stage = Atomic(UInt8).new(0)

        IDLE    = 0_u8
        QUEUED  = 1_u8
        STARTED = 2_u8
        DROPPED = 3_u8
        @callback : Callback?

        def initialize(@owner : EventLoop, @fiber : Fiber?)
        end

        def callback : Callback
          @callback ||= new_callback
        end

        # Apart from `#callback`: a method holding a closure allocates its
        # context on every call, even when the memo makes it unused.
        private def new_callback : Callback
          Callback.new do |_, _, result|
            @owner.complete(self, result)
            nil
          end
        end
      end

      # The event behind the `select` timeouts of one fiber, reused for each
      # of them. It owns its timer requests: a fiber arms one at a time, but
      # one the loop thread still holds waits there until it settles, so a
      # fiber needs a second one only while the loop thread lags behind.
      # :nodoc:
      class TimeoutEvent
        include Crystal::EventLoop::Event

        getter owner : EventLoop
        # The armed timer; `nil` between selects.
        @timer : Request?
        @timers = [] of Request

        def initialize(@owner : EventLoop, @fiber : Fiber)
        end

        def add(timeout : ::Time::Span, timeout_select_action : Channel::TimeoutAction? = nil) : Nil
          delete
          @timer = arm(timeout, timeout_select_action)
        end

        def delete : Nil
          return unless timer = @timer
          @timer = nil
          # Still queued: the loop thread drops it when it gets there.
          _, dropped = timer.stage.compare_and_set(Request::QUEUED, Request::DROPPED, :acquire_release, :acquire)
          @owner.push(timer.peer.not_nil!) unless dropped
        end

        def free : Nil
          delete
        end

        # Arms an idle timer request, or one deleted while still queued, which
        # needs no second push; makes a new one when the loop thread holds
        # them all. `after` and `action` are written while the loop thread
        # does not read them: before the release of `QUEUED`.
        private def arm(timeout : ::Time::Span, action : Channel::TimeoutAction?) : Request
          @timers.each do |timer|
            stage = timer.stage.get(:acquire)
            next unless stage == Request::IDLE || stage == Request::DROPPED
            timer.after = timeout
            timer.action = action
            if stage == Request::IDLE
              timer.stage.set(Request::QUEUED, :release)
              @owner.push(timer)
              return timer
            end
            _, revived = timer.stage.compare_and_set(Request::DROPPED, Request::QUEUED, :acquire_release, :acquire)
            return timer if revived
          end
          timer = new_timer
          timer.after = timeout
          timer.action = action
          timer.stage.set(Request::QUEUED, :release)
          @timers << timer
          @owner.push(timer)
          timer
        end

        # Returns a timer request with its cancel request as `Request#peer`.
        private def new_timer : Request
          timer = Request.new(@owner, @fiber)
          timer.kind = Request::Kind::Timer
          timer.timeout_event = true
          cancel = Request.new(@owner, nil)
          cancel.kind = Request::Kind::Cancel
          cancel.peer = timer
          timer.peer = cancel
          timer
        end
      end


      # Every open event loop, so closing an IO reaches the loop its fibers
      # wait in.
      @@loops = [] of EventLoop
      @@loops_lock = Thread::Mutex.new

      @loop : Loop
      @uring : Bool
      @wake : Async
      @wake_c = Completion.new
      # Requests from any thread, newest first.
      @head = Atomic(Request?).new(nil)
      # Whether the loop thread sleeps in the kernel and needs a wake-up.
      @polling = Atomic(Bool).new(false)
      # Loop thread only: fibers to resume.
      @runnables = [] of Fiber
      @spare = [] of Fiber

      def initialize(parallelism : Int32)
        @loop = Loop.new(self.class.backend)
        @loop.keep_registrations
        @uring = @loop.backend.io_uring?
        @wake = Async.new
        @wake.wait(@loop, @wake_c) { |_, _, r| Action::Rearm if r.ok? }
        @@loops_lock.synchronize { @@loops << self }
      end

      # Returns the backend this loop runs on.
      def backend : BackendKind
        @loop.backend
      end

      {% unless flag?(:without_mt) %}
        def run(blocking : Bool, & : Fiber ->) : Nil
          tick(blocking)
          each_runnable { |fiber| yield fiber }
        end
      {% end %}

      def run(blocking : Bool) : Bool
        tick(blocking)
        each_runnable(&.enqueue)
        true
      end

      def interrupt : Nil
        @wake.notify
      end

      def close : Nil
        @@loops_lock.synchronize { @@loops.delete(self) }
        @loop.close
        @wake.close
      end

      def sleep(duration : ::Time::Span) : Nil
        req = request
        req.kind = Request::Kind::Timer
        req.after = duration
        submit(req)
      end

      def create_timeout_event(fiber : Fiber) : Crystal::EventLoop::Event
        event = fiber.__xev_timeout
        return event if event && event.owner.same?(self)
        fiber.__xev_timeout = TimeoutEvent.new(self, fiber)
      end

      # Queues *req* for the loop thread. Safe from any thread.
      # :nodoc:
      def push(req : Request) : Nil
        head = @head.get(:relaxed)
        loop do
          req.qnext = head
          head, ok = @head.compare_and_set(head, req, :sequentially_consistent, :relaxed)
          break if ok
        end
        @wake.notify if @polling.get(:sequentially_consistent) && @polling.swap(false, :sequentially_consistent)
      end

      # Called on the loop thread when *req*'s completion finishes.
      # :nodoc:
      def complete(req : Request, result : Result) : Nil
        req.result = result
        if req.kind.cancel?
          settle_timeout(req.peer.not_nil!)
          return
        end
        fiber = req.fiber
        if req.timeout_event?
          wake = !result.canceled? && fiber
          if wake && (action = req.action)
            wake = action.time_expired?
          end
          settle_timeout(req)
          return unless wake
        end
        @runnables << fiber if fiber
      end

      # File descriptors

      def pipe(read_blocking : Bool?, write_blocking : Bool?) : {IO::FileDescriptor, IO::FileDescriptor}
        r, w = Crystal::System::FileDescriptor.system_pipe
        IO::FileDescriptor.set_blocking(r, false) unless read_blocking
        IO::FileDescriptor.set_blocking(w, false) unless write_blocking
        {IO::FileDescriptor.new(handle: r), IO::FileDescriptor.new(handle: w)}
      end

      # :nodoc:
      # Runs `getaddrinfo` on the thread pool of the current event loop and
      # returns its result with `errno`. Threads without an execution
      # context call it in place.
      def self.getaddrinfo(domain : String, service : String, hints : LibC::Addrinfo*, result : LibC::Addrinfo**) : {Int32, Errno}
        if (el = Crystal::EventLoop.current?).is_a?(EventLoop)
          el.getaddrinfo(domain, service, hints, result)
        else
          ret = ::Fiber.syscall { LibC.getaddrinfo(domain, service, hints, result) }
          {ret, Errno.value}
        end
      end

      # :nodoc:
      def getaddrinfo(domain : String, service : String, hints : LibC::Addrinfo*, result : LibC::Addrinfo**) : {Int32, Errno}
        ret = 0
        errno = Errno::NONE
        task = -> : Int32 do
          ret = LibC.getaddrinfo(domain, service, hints, result)
          errno = Errno.value
          0
        end
        req = request
        req.kind = Request::Kind::Call
        req.call = ->(l : Loop) { l.work(req.completion, task, &req.callback); nil }
        submit(req)
        req.call = nil
        {ret, errno}
      end

      def open(path : String, flags : Int32, permissions : ::File::Permissions, blocking : Bool?) : {Crystal::System::FileDescriptor::Handle, Bool} | Errno
        path.check_no_null_byte
        # io_uring waits on blocking descriptors without blocking the thread;
        # epoll needs them nonblocking.
        blocking = @uring if blocking.nil?
        if @uring
          req = request
          req.kind = Request::Kind::Call
          mode = permissions.value.to_i32
          req.call = ->(l : Loop) { l.open(req.completion, path, flags, mode, &req.callback); nil }
          fd = submit(req).raw
          req.call = nil
          return Errno.new(-fd) if fd < 0
        else
          fd, errno = Fiber.syscall do
            ret = LibC.open(path, flags | LibC::O_CLOEXEC, permissions)
            {ret, Errno.value}
          end
          return errno if fd == -1
        end
        IO::FileDescriptor.set_blocking(fd, false) unless blocking
        {fd, blocking}
      end

      def read(file_descriptor : Crystal::System::FileDescriptor, slice : Bytes) : Int32
        fd = file_descriptor.fd
        guess = file_descriptor.__xev_guess
        if guess.skip?
          file_descriptor.__xev_guess = guess.skipped
        elsif @uring
          if n = read_nowait(file_descriptor, slice, -1_i64)
            return note_read(file_descriptor, guess.hit, slice, n)
          end
          file_descriptor.__xev_guess = guess.missed
        else
          loop do
            ret = LibC.read(fd, slice, slice.size)
            return note_read(file_descriptor, guess.hit, slice, ret.to_i32) if ret >= 0
            errno = Errno.value
            break if errno.eagain?
            read_error(file_descriptor, errno) unless errno.eintr?
          end
          file_descriptor.__xev_guess = guess.missed
        end
        res = await_io(file_descriptor, fd, file_descriptor.@read_timeout) do |c, cb|
          c.prepare(Op::Read, cb, fd, slice)
        end
        res >= 0 ? note_read(file_descriptor, file_descriptor.__xev_guess, slice, res) : read_error(file_descriptor, Errno.new(-res))
      end

      def pread(file_descriptor : Crystal::System::FileDescriptor, slice : Bytes, offset : Int64) : Int32
        fd = file_descriptor.fd
        if @uring
          if n = read_nowait(file_descriptor, slice, offset)
            return n
          end
        else
          loop do
            ret = LibC.pread(fd, slice, slice.size, offset)
            return ret.to_i32 if ret >= 0
            errno = Errno.value
            break if errno.eagain?
            raise IO::Error.from_os_error("pread", errno, target: file_descriptor) unless errno.eintr?
          end
        end
        res = await_io(file_descriptor, fd, file_descriptor.@read_timeout) do |c, cb|
          c.prepare(Op::Pread, cb, fd, slice, offset: offset)
        end
        return res if res >= 0
        errno = Errno.new(-res)
        raise IO::TimeoutError.new("Read timed out") if errno.etimedout?
        raise IO::Error.new("Closed stream") if errno.ecanceled?
        raise IO::Error.from_os_error("pread", errno, target: file_descriptor)
      end

      def write(file_descriptor : Crystal::System::FileDescriptor, slice : Bytes) : Int32
        fd = file_descriptor.fd
        if @uring
          if n = write_nowait(file_descriptor, slice)
            return n
          end
        else
          loop do
            ret = LibC.write(fd, slice, slice.size)
            return ret.to_i32 if ret >= 0
            errno = Errno.value
            break if errno.eagain?
            write_error(file_descriptor, errno) unless errno.eintr?
          end
        end
        res = await_io(file_descriptor, fd, file_descriptor.@write_timeout) do |c, cb|
          c.prepare(Op::Write, cb, fd, slice)
        end
        res >= 0 ? res : write_error(file_descriptor, Errno.new(-res))
      end

      def wait_readable(file_descriptor : Crystal::System::FileDescriptor) : Nil
        wait_poll(file_descriptor, PollEvents::In, file_descriptor.@read_timeout) do
          raise IO::TimeoutError.new("Read timed out")
        end
      end

      def wait_writable(file_descriptor : Crystal::System::FileDescriptor) : Nil
        wait_poll(file_descriptor, PollEvents::Out, file_descriptor.@write_timeout) do
          raise IO::TimeoutError.new("Write timed out")
        end
      end

      def reopened(file_descriptor : Crystal::System::FileDescriptor) : Nil
        FdGeneration.bump(file_descriptor.fd)
        file_descriptor.__xev_nowait = true
        file_descriptor.__xev_nowait_write = true
        file_descriptor.__xev_guess = ReadGuess.new
        file_descriptor.__xev_pipe = nil
        cancel_waiters(file_descriptor)
      end

      def shutdown(file_descriptor : Crystal::System::FileDescriptor) : Nil
        cancel_waiters(file_descriptor)
      end

      # Called instead of `#close` when the GC finalizes an unclosed
      # descriptor; the number is about to be reused all the same.
      protected def self.remove_impl(file_descriptor : Crystal::System::FileDescriptor) : Nil
        FdGeneration.bump(file_descriptor.fd)
      end

      def close(file_descriptor : Crystal::System::FileDescriptor) : Nil
        # Before the number can be reused; see `Loop#keep_registrations`.
        FdGeneration.bump(file_descriptor.fd)
        file_descriptor.file_descriptor_close
      end

      # Returns *n*, storing *guess* updated with whether a read of *n*
      # bytes into *slice* drained pipe *file_descriptor*. Files and
      # terminals always try: a short read says little there.
      private def note_read(file_descriptor : Crystal::System::FileDescriptor, guess : ReadGuess, slice : Bytes, n : Int32) : Int32
        file_descriptor.__xev_guess = guess.read(0 < n < slice.size && pipe?(file_descriptor))
        n
      end

      # Same for a stream socket; a datagram's size says nothing.
      private def note_read(socket : ::Socket, guess : ReadGuess, slice : Bytes, n : Int32) : Int32
        socket.__xev_guess = guess.read(0 < n < slice.size && socket.type.stream?)
        n
      end

      private def pipe?(file_descriptor : Crystal::System::FileDescriptor) : Bool
        pipe = file_descriptor.__xev_pipe
        return pipe unless pipe.nil?
        stat = uninitialized LibC::Stat
        pipe = LibC.fstat(file_descriptor.fd, pointerof(stat)) == 0 && stat.st_mode & LibC::S_IFMT == LibC::S_IFIFO
        file_descriptor.__xev_pipe = pipe
      end

      # Reads what is at hand without blocking the thread (`RWF_NOWAIT`):
      # cached file data, or a pipe's buffer. Returns `nil` when the read has
      # to go through the ring, which also reports any error. *offset* `-1`
      # reads at the current position.
      private def read_nowait(file_descriptor, slice : Bytes, offset : Int64) : Int32?
        return unless file_descriptor.__xev_nowait?
        iov = LibC::Iovec.new(iov_base: slice.to_unsafe.as(Void*), iov_len: slice.size)
        ret = LibXev.preadv2(file_descriptor.fd, pointerof(iov), 1, offset, LibXev::RWF_NOWAIT)
        return ret.to_i32 if ret >= 0
        # tmpfs, terminals and old kernels; don't ask again for this fd.
        errno = Errno.value
        file_descriptor.__xev_nowait = false if errno.eopnotsupp? || errno.einval?
        nil
      end

      # Writes what fits without blocking the thread (`RWF_NOWAIT`): a pipe's
      # free space, or cached file pages. Returns `nil` when the write has to
      # go through the ring, which also reports any error.
      private def write_nowait(file_descriptor, slice : Bytes) : Int32?
        return unless file_descriptor.__xev_nowait_write?
        iov = LibC::Iovec.new(iov_base: slice.to_unsafe.as(Void*), iov_len: slice.size)
        ret = LibXev.pwritev2(file_descriptor.fd, pointerof(iov), 1, -1_i64, LibXev::RWF_NOWAIT)
        return ret.to_i32 if ret >= 0
        errno = Errno.value
        file_descriptor.__xev_nowait_write = false if errno.eopnotsupp? || errno.einval?
        nil
      end

      private def read_error(file_descriptor, errno : Errno) : NoReturn
        case errno
        when .etimedout? then raise IO::TimeoutError.new("Read timed out")
        when .ecanceled? then raise IO::Error.new("Closed stream")
        when .ebadf?     then raise IO::Error.new("File not open for reading", target: file_descriptor)
        else                  raise IO::Error.from_os_error("read", errno, target: file_descriptor)
        end
      end

      private def write_error(file_descriptor, errno : Errno) : NoReturn
        case errno
        when .etimedout? then raise IO::TimeoutError.new("Write timed out")
        when .ecanceled? then raise IO::Error.new("Closed stream")
        when .ebadf?     then raise IO::Error.new("File not open for writing", target: file_descriptor)
        else                  raise IO::Error.from_os_error("write", errno, target: file_descriptor)
        end
      end

      # Sockets

      def socket(family : ::Socket::Family, type : ::Socket::Type, protocol : ::Socket::Protocol, blocking : Bool?) : {::Socket::Handle, Bool}
        blocking = !!blocking
        {Crystal::System::Socket.socket(family, type, protocol, blocking), blocking}
      end

      def socketpair(type : ::Socket::Type, protocol : ::Socket::Protocol) : Tuple({::Socket::Handle, ::Socket::Handle}, Bool)
        {Crystal::System::Socket.socketpair(type, protocol, blocking: false), false}
      end

      def read(socket : ::Socket, slice : Bytes) : Int32
        fd = socket.fd
        guess = socket.__xev_guess
        if guess.skip?
          socket.__xev_guess = guess.skipped
        else
          loop do
            ret = LibC.recv(fd, slice, slice.size, LibXev::MSG_DONTWAIT)
            return note_read(socket, guess.hit, slice, ret.to_i32) if ret >= 0
            errno = Errno.value
            break if errno.eagain?
            raise IO::Error.from_os_error("read", errno, target: socket) unless errno.eintr?
          end
          socket.__xev_guess = guess.missed
        end
        res = await_io(socket, fd, socket.@read_timeout) do |c, cb|
          c.prepare(Op::Recv, cb, fd, slice)
        end
        return note_read(socket, socket.__xev_guess, slice, res) if res >= 0
        errno = Errno.new(-res)
        raise IO::TimeoutError.new("Read timed out") if errno.etimedout?
        raise IO::Error.new("Closed stream") if errno.ecanceled?
        raise IO::Error.from_os_error("read", errno, target: socket)
      end

      def write(socket : ::Socket, slice : Bytes) : Int32
        fd = socket.fd
        loop do
          ret = LibC.send(fd, slice, slice.size, LibXev::MSG_DONTWAIT | LibXev::MSG_NOSIGNAL)
          return ret.to_i32 if ret >= 0
          errno = Errno.value
          break if errno.eagain?
          raise IO::Error.from_os_error("write", errno, target: socket) unless errno.eintr?
        end
        res = await_io(socket, fd, socket.@write_timeout) do |c, cb|
          c.prepare(Op::Send, cb, fd, slice)
        end
        return res if res >= 0
        errno = Errno.new(-res)
        raise IO::TimeoutError.new("Write timed out") if errno.etimedout?
        raise IO::Error.new("Closed stream") if errno.ecanceled?
        raise IO::Error.from_os_error("write", errno, target: socket)
      end

      def wait_readable(socket : ::Socket) : Nil
        wait_poll(socket, PollEvents::In, socket.@read_timeout) do
          raise IO::TimeoutError.new("Read timed out")
        end
      end

      def wait_writable(socket : ::Socket) : Nil
        wait_poll(socket, PollEvents::Out, socket.@write_timeout) do
          raise IO::TimeoutError.new("Write timed out")
        end
      end

      def accept(socket : ::Socket) : {::Socket::Handle, Bool}?
        fd = socket.fd
        loop do
          client = LibC.accept4(fd, nil, nil, LibC::SOCK_CLOEXEC | LibC::SOCK_NONBLOCK)
          return {client, false} unless client == -1
          return if socket.closed?
          errno = Errno.value
          break if errno.eagain?
          raise ::Socket::Error.from_os_error("accept", errno) unless errno.eintr? || errno.econnaborted?
        end
        loop do
          res = await_io(socket, fd, socket.@read_timeout) do |c, cb|
            c.prepare(Op::Accept, cb, fd, flags: LibC::SOCK_CLOEXEC | LibC::SOCK_NONBLOCK)
          end
          return {res, false} if res >= 0
          return if socket.closed?
          errno = Errno.new(-res)
          raise IO::TimeoutError.new("Accept timed out") if errno.etimedout?
          raise ::Socket::Error.from_os_error("accept", errno) unless errno.eintr? || errno.econnaborted?
        end
      end

      def connect(socket : ::Socket, address : ::Socket::Addrinfo | ::Socket::Address, timeout : ::Time::Span?) : IO::Error?
        ret = LibC.connect(socket.fd, address, address.size)
        return if ret == 0
        errno = Errno.value
        loop do
          case errno
          when .einprogress?, .ealready?, .eintr?
            wait_poll(socket, PollEvents::Out, timeout) do
              return IO::TimeoutError.new("Connect timed out")
            end
            return IO::Error.new("Closed stream") if socket.closed?
            error = Crystal::System::Socket.system_error(socket.fd)
            return if error.nil? || error.none?
            errno = error
          else
            return ::Socket::ConnectError.from_os_error("connect", errno)
          end
        end
      end

      def send_to(socket : ::Socket, slice : Bytes, address : ::Socket::Address) : Int32
        loop do
          ret = LibC.sendto(socket.fd, slice.to_unsafe.as(Void*), slice.size, LibXev::MSG_DONTWAIT | LibXev::MSG_NOSIGNAL, address, address.size)
          return ret.to_i32 unless ret == -1
          errno = Errno.value
          if errno.eagain?
            wait_writable(socket)
            check_open(socket)
          elsif !errno.eintr?
            raise ::Socket::Error.from_os_error("Error sending datagram to #{address}", errno)
          end
        end
      end

      def receive_from(socket : ::Socket, slice : Bytes) : {Int32, ::Socket::Address}
        sockaddr = Pointer(LibC::SockaddrStorage).malloc.as(LibC::Sockaddr*)
        copy = sockaddr.value
        copy.sa_family = socket.family
        sockaddr.value = copy
        loop do
          addrlen = LibC::SocklenT.new(sizeof(LibC::SockaddrStorage))
          size = LibC.recvfrom(socket.fd, slice, slice.size, LibXev::MSG_DONTWAIT, sockaddr, pointerof(addrlen))
          return {size.to_i32, ::Socket::Address.from(sockaddr, addrlen)} unless size == -1
          errno = Errno.value
          if errno.eagain?
            wait_readable(socket)
            check_open(socket)
          elsif !errno.eintr?
            raise IO::Error.from_os_error("recvfrom", errno, target: socket)
          end
        end
      end

      # Extension for kernel TLS in `OpenSSL::BIO`.
      def recvmsg(socket : ::Socket, message : Pointer(LibC::Msghdr), flags : Int32) : Int32 | Errno
        loop do
          ret = LibC.recvmsg(socket.fd, message, flags | LibXev::MSG_DONTWAIT)
          return ret.to_i32 unless ret == -1
          errno = Errno.value
          if errno.eagain?
            wait_poll(socket, PollEvents::In, socket.@read_timeout) { return Errno::ETIMEDOUT }
            return Errno::EBADF if socket.closed?
          elsif !errno.eintr?
            return errno
          end
        end
      end

      # Extension for kernel TLS in `OpenSSL::BIO`.
      def sendmsg(socket : ::Socket, message : Pointer(LibC::Msghdr), flags : Int32) : Int32 | Errno
        loop do
          ret = LibC.sendmsg(socket.fd, message, flags | LibXev::MSG_DONTWAIT | LibXev::MSG_NOSIGNAL)
          return ret.to_i32 unless ret == -1
          errno = Errno.value
          if errno.eagain?
            wait_poll(socket, PollEvents::Out, socket.@write_timeout) { return Errno::ETIMEDOUT }
            return Errno::EBADF if socket.closed?
          elsif !errno.eintr?
            return errno
          end
        end
      end

      def sendfile(socket : ::Socket, fd : Crystal::System::FileDescriptor::Handle, offset : Int64, count : Int64, flags : Int32) : Int64 | Errno
        loop do
          ret, sent_bytes = Crystal::System::Socket.sendfile(socket.fd, fd, offset, count, flags)
          return sent_bytes unless ret == -1
          case errno = Errno.value
          when .eagain?
            return sent_bytes if sent_bytes > 0
            wait_poll(socket, PollEvents::Out, socket.@write_timeout) { return Errno::ETIMEDOUT }
            return Errno::EBADF if socket.closed?
          when .eintr?, .ebusy?
            return sent_bytes if sent_bytes > 0
          else
            return errno
          end
        end
      end

      def shutdown(socket : ::Socket) : Nil
        cancel_waiters(socket)
      end

      # Called instead of `#close` when the GC finalizes an unclosed socket.
      protected def self.remove_impl(socket : ::Socket) : Nil
        FdGeneration.bump(socket.fd)
      end

      def close(socket : ::Socket) : Nil
        FdGeneration.bump(socket.fd)
        socket.socket_close
      end

      # Fiber side

      private def request : Request
        fiber = Fiber.current
        fiber.__xev_request ||= Request.new(self, fiber)
      end

      private def submit(req : Request) : Result
        push(req)
        Fiber.suspend
        req.result
      end

      # Runs the operation the block prepares on the calling fiber's
      # completion and returns its raw result. Retries when `#reopened`
      # canceled it; returns `-ECANCELED` once *io* is closed.
      private def await_io(io, fd : Int32, timeout : ::Time::Span?, &) : Int32
        loop do
          req = request
          req.kind = Request::Kind::Submit
          req.io = io.as(IO)
          req.fd = fd
          c = req.completion
          yield c, req.callback
          c.timeout_ns = timeout if timeout
          result = io.__xev_wait { submit(req) }
          req.io = nil
          raw = result.raw
          return raw unless raw == -Errno::ECANCELED.value && !io.closed?
        end
      end

      # Waits until *io* is ready for *events*; yields on timeout.
      private def wait_poll(io, events : PollEvents, timeout : ::Time::Span?, &) : Nil
        fd = io.fd
        res = await_io(io, fd, timeout) do |c, cb|
          c.prepare(Op::Poll, cb, fd, flags: events.value)
        end
        yield if res == -Errno::ETIMEDOUT.value
      end

      private def check_open(io) : Nil
        raise IO::Error.new("Closed stream") if io.closed?
      end

      # Wakes the fibers waiting on *io* so a close or reopen can proceed.
      private def cancel_waiters(io) : Nil
        # Pairs with the increment in `__xev_wait`: either this sees the
        # waiter, or the loop sees the closed IO when the request arrives.
        Atomic::Ops.fence(:sequentially_consistent, false)
        return unless io.__xev_waiting?
        # The fibers may wait in the event loop of any execution context.
        fd = io.fd
        @@loops_lock.synchronize do
          @@loops.each do |event_loop|
            req = Request.new(event_loop, nil)
            req.kind = Request::Kind::CancelFd
            req.fd = fd
            event_loop.push(req)
          end
        end
      end

      # Loop thread

      private def tick(blocking : Bool) : Nil
        drain
        if blocking && @runnables.empty?
          @polling.set(true, :sequentially_consistent)
          if @head.get(:sequentially_consistent).nil?
            @loop.run(:once)
          else
            @loop.run(:no_wait)
          end
          @polling.set(false, :relaxed)
          @loop.run(:no_wait) if drain
        else
          @loop.run(:no_wait)
        end
      end

      private def each_runnable(&) : Nil
        return if @runnables.empty?
        fibers = @runnables
        @runnables = @spare
        begin
          fibers.each { |fiber| yield fiber }
        ensure
          fibers.clear
          @spare = fibers
        end
      end

      # Dispatches the queued requests in arrival order. Returns whether there
      # were any.
      private def drain : Bool
        head = @head.swap(nil, :acquire)
        return false unless head
        prev = nil
        while req = head
          head = req.qnext
          req.qnext = prev
          prev = req
        end
        while req = prev
          prev = req.qnext
          req.qnext = nil
          dispatch(req)
        end
        true
      end

      private def dispatch(req : Request) : Nil
        c = req.completion
        case req.kind
        in .submit?
          if (io = req.io) && io.closed?
            complete(req, Result.new(c.op, -Errno::ECANCELED.value))
          else
            @loop.add(c)
          end
        in .timer?
          if req.timeout_event? && req.stage.swap(Request::STARTED, :acquire_release) == Request::DROPPED
            req.disarmed = true
            settle_timeout(req)
            return
          end
          @loop.update_now
          @loop.timer(c, req.after, &req.callback)
        in .call?
          req.call.try &.call(@loop)
        in .cancel?
          timer = req.peer.not_nil!
          timer.disarmed = true
          target = timer.completion
          if target.state.dead?
            settle_timeout(timer)
          else
            @loop.cancel(target, c, &req.callback)
          end
        in .cancel_fd?
          @loop.stop_ops_on(req.fd)
        end
      rescue ex
        complete(req, Result.new(req.completion.op, -Errno::EINVAL.value))
      end

      # Hands select timeout *timer* back to its fiber once the fiber side gave
      # it up and neither it nor its cancel is running. Leaves `after` and
      # `action` alone: the fiber may write them meanwhile (see
      # `TimeoutEvent#arm`).
      private def settle_timeout(timer : Request) : Nil
        return unless timer.disarmed? && timer.completion.state.dead?
        return unless timer.peer.not_nil!.completion.state.dead?
        timer.disarmed = false
        timer.stage.set(Request::IDLE, :release)
      end
    end
  end
{% end %}
