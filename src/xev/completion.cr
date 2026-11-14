module Xev
  # Operation a `Completion` carries out.
  enum Op : UInt8
    Noop
    Accept
    Close
    Connect
    Poll
    Read
    Pread
    Recv
    Recvmsg
    Send
    Sendmsg
    Shutdown
    Write
    Pwrite
    Timer
    Cancel

    # :nodoc:
    # True for operations whose zero result means end of file.
    def reads? : Bool
      read? || pread? || recv? || recvmsg?
    end
  end

  # Lifecycle state of a `Completion`.
  enum State : UInt8
    # Idle: the completion may be reused or freed.
    Dead
    # Queued in the loop, not yet started.
    Adding
    # Started and waiting for the result.
    Active
  end

  # Decision a callback returns about its completion.
  #
  # A callback returning `nil` disarms, so blocks that end in an unrelated
  # value stop the completion.
  enum Action : UInt8
    # Stops the completion; it becomes `State::Dead`.
    Disarm
    # Submits the completion again with its current operation.
    Rearm
  end

  # Mode for `Loop#run`.
  enum RunMode : UInt8
    # Processes ready completions and returns without blocking.
    NoWait
    # Blocks until at least one completion finishes.
    Once
    # Runs until no completion is active or the loop is stopped.
    UntilDone
  end

  # Direction for `Loop#shutdown`.
  enum Shutdown : Int32
    Read
    Write
    Both
  end

  # Readiness events for `Loop#poll`, as in poll(2).
  @[Flags]
  enum PollEvents : Int32
    In    =  0x001
    Pri   =  0x002
    Out   =  0x004
    Err   =  0x008
    Hup   =  0x010
    RdHup = 0x2000
  end

  # Reason a timer completion finished.
  enum TimerTrigger : UInt8
    # The deadline passed.
    Expiration
    # The timer was canceled.
    Cancel
    # The timer failed before it could expire.
    Failure
  end

  # Callback invoked when a completion finishes.
  alias Callback = Proc(Loop, Completion, Result, Action?)

  # Raised by `Result#value` when an operation failed.
  class Error < Exception
    getter op : Op
    getter errno : Errno

    def initialize(@op : Op, @errno : Errno)
      super("#{op.to_s.downcase}: #{errno.message}")
    end

    # Returns `true` when the operation was canceled.
    def canceled? : Bool
      errno.ecanceled?
    end
  end

  # Outcome of a finished `Completion`.
  #
  # Both backends report the kernel convention: a non-negative value on
  # success, a negated errno on failure.
  struct Result
    getter op : Op

    # :nodoc:
    getter raw : Int32

    # :nodoc:
    def initialize(@op : Op, @raw : Int32, @eof : Bool = false)
    end

    # Returns `true` when the operation succeeded; an expired timer succeeds.
    def ok? : Bool
      @raw >= 0 || (@op.timer? && @raw == -Errno::ETIME.value)
    end

    # Returns `true` when the operation was canceled.
    def canceled? : Bool
      @raw == -Errno::ECANCELED.value
    end

    # Returns `true` when a read reached end of file or the peer closed.
    def eof? : Bool
      @eof
    end

    # Returns the operation's value: bytes transferred, the accepted socket,
    # the returned poll events, or `0`.
    #
    # Raises `IO::EOFError` at end of file and `Error` when the operation
    # failed.
    def value : Int32
      raise IO::EOFError.new if @eof
      raise Error.new(@op, Errno.new(-@raw)) unless ok?
      @raw < 0 ? 0 : @raw
    end

    # Returns the operation's value, or `nil` at end of file or on failure.
    def value? : Int32?
      return if @eof || !ok?
      @raw < 0 ? 0 : @raw
    end

    # Returns the failure's errno, or `nil` when the operation succeeded.
    def errno : Errno?
      Errno.new(-@raw) unless ok?
    end

    # Returns the failure as an `Error`, or `nil` when the operation succeeded.
    def error : Error?
      Error.new(@op, Errno.new(-@raw)) unless ok?
    end

    # Returns why a timer finished.
    def trigger : TimerTrigger
      if ok?
        TimerTrigger::Expiration
      elsif canceled?
        TimerTrigger::Cancel
      else
        TimerTrigger::Failure
      end
    end
  end

  # Unit of work submitted to a `Loop`.
  #
  # A completion holds one operation at a time. The loop keeps it alive while
  # it is queued or active; once its callback disarms it the completion can be
  # reused for another operation. Never reuse an `Active` completion.
  class Completion
    getter op : Op = Op::Noop
    getter state : State = State::Dead

    @fd : Int32 = -1
    @buffer : Bytes = Bytes.empty
    @offset : Int64 = 0
    @flags : Int32 = 0
    @addr = LibC::SockaddrStorage.new
    @addrlen : LibC::SocklenT = 0
    @iov = LibC::Iovec.new
    @msg = LibC::Msghdr.new
    @message : LibC::Msghdr* = Pointer(LibC::Msghdr).null
    @deadline = LibUring::KernelTimespec.new
    @reset : LibUring::KernelTimespec? = nil
    @target : Completion? = nil
    @callback : Callback = NOOP
    @dup_fd : Int32 = -1
    @queued = false
    @task_result : Int32 = 0
    @pooled = false

    # Intrusive links: run queue, live list and timer heap.
    @link : Completion? = nil
    @live_prev : Completion? = nil
    @live_next : Completion? = nil
    @heap_child : Completion? = nil
    @heap_sibling : Completion? = nil
    @heap_prev : Completion? = nil

    private NOOP = Callback.new { nil.as(Action?) }

    # Returns the peer address of an accepted, connected or datagram
    # completion, or `nil` when the completion holds no address.
    def address : ::Socket::IPAddress?
      return unless @op.accept? || @op.connect? || @op.recvmsg? || @op.sendmsg?
      return unless @message.null?
      family = @addr.ss_family
      return unless family == LibC::AF_INET || family == LibC::AF_INET6
      ::Socket::IPAddress.from(pointerof(@addr).as(LibC::Sockaddr*), @addrlen)
    end

    protected property fd, buffer, offset, flags, addrlen, deadline, reset,
      target, callback, dup_fd, task_result, queued, pooled, message
    protected property link, live_prev, live_next, heap_child, heap_sibling, heap_prev
    protected setter op, state

    protected def addr_ptr : LibC::Sockaddr*
      pointerof(@addr).as(LibC::Sockaddr*)
    end

    protected def addrlen_ptr : LibC::SocklenT*
      pointerof(@addrlen)
    end

    protected def msg_ptr : LibC::Msghdr*
      @message.null? ? pointerof(@msg) : @message
    end

    protected def deadline_ptr : LibUring::KernelTimespec*
      pointerof(@deadline)
    end

    # Resets the operation fields for a new submission.
    protected def prepare(op : Op, callback : Callback, fd : Int32 = -1, buffer : Bytes = Bytes.empty,
                          offset : Int64 = 0, flags : Int32 = 0) : self
      raise ArgumentError.new("completion is already active") unless @state.dead?
      @op = op
      @callback = callback
      @fd = fd
      @buffer = buffer
      @offset = offset
      @flags = flags
      @target = nil
      @reset = nil
      @dup_fd = -1
      @message = Pointer(LibC::Msghdr).null
      self
    end

    protected def store_address(address : ::Socket::Address) : Nil
      size = address.size
      LibIntrinsics.memcpy(addr_ptr.as(Void*), address.to_unsafe.as(Void*), size, false)
      @addrlen = LibC::SocklenT.new(size)
    end

    # Builds the msghdr for `Recvmsg`/`Sendmsg` over `@buffer` and `@addr`.
    protected def prepare_msg : Nil
      return unless @message.null?
      @addrlen = LibC::SocklenT.new(sizeof(LibC::SockaddrStorage)) if @op.recvmsg?
      @iov.iov_base = @buffer.to_unsafe.as(Void*)
      @iov.iov_len = @buffer.size
      @msg = LibC::Msghdr.new
      @msg.msg_name = addr_ptr.as(Void*)
      @msg.msg_namelen = @addrlen
      @msg.msg_iov = pointerof(@iov)
      @msg.msg_iovlen = 1
    end

    # Copies the source address length written by `recvmsg` back.
    protected def finish_msg : Nil
      @addrlen = @msg.msg_namelen if @op.recvmsg? && @message.null?
    end

    # Performs the operation synchronously with a blocking or ready fd and
    # returns the kernel-convention result. Used by the epoll backend and the
    # thread pool.
    protected def perform : Int32
      fd = @dup_fd >= 0 ? @dup_fd : @fd
      ret = case @op
            when .accept?
              @addrlen = LibC::SocklenT.new(sizeof(LibC::SockaddrStorage))
              LibC.accept4(fd, addr_ptr, addrlen_ptr, @flags).to_i64
            when .connect?
              error = 0
              len = LibC::SocklenT.new(sizeof(Int32))
              r = LibC.getsockopt(fd, LibC::SOL_SOCKET, LibC::SO_ERROR, pointerof(error).as(Void*), pointerof(len))
              return r < 0 ? -Errno.value.value : -error
            when .read?     then LibC.read(fd, @buffer, @buffer.size).to_i64
            when .pread?    then LibC.pread(fd, @buffer, @buffer.size, @offset).to_i64
            when .recv?     then LibC.recv(fd, @buffer, @buffer.size, @flags).to_i64
            when .write?    then LibC.write(fd, @buffer, @buffer.size).to_i64
            when .pwrite?   then LibXev.pwrite(fd, @buffer, @buffer.size, @offset).to_i64
            when .send?     then LibC.send(fd, @buffer, @buffer.size, @flags | LibXev::MSG_NOSIGNAL).to_i64
            when .recvmsg?  then LibC.recvmsg(fd, msg_ptr, @flags).to_i64
            when .sendmsg?  then LibC.sendmsg(fd, msg_ptr, @flags | LibXev::MSG_NOSIGNAL).to_i64
            when .close?    then LibC.close(fd).to_i64
            when .shutdown? then LibC.shutdown(fd, @flags).to_i64
            when .poll?     then @flags.to_i64
            else                 0_i64
            end
      ret < 0 ? -Errno.value.value : ret.clamp(0_i64, Int32::MAX.to_i64).to_i32
    end
  end
end
