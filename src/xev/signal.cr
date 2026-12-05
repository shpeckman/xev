module Xev
  # Delivers a Unix signal to a `Loop` callback.
  #
  # Creating a watcher installs an async-signal-safe handler for its signal
  # that replaces the previous handler, including Crystal's `Signal#trap`,
  # until the last watcher of that signal closes. Several watchers, on any
  # loops, may watch the same signal; each sees every delivery.
  #
  # `SIGCHLD` belongs to Crystal's process handling (use `Process`
  # watchers), and `SIGSEGV`, `SIGBUS`, `SIGFPE`, `SIGILL`, `SIGKILL` and
  # `SIGSTOP` cannot be watched.
  #
  # ```
  # sig = Xev::Signal.new(::Signal::INT)
  # sig.wait(loop, c) do |l, _, count|
  #   l.stop
  #   nil
  # end
  # ```
  class Signal
    include Ops

    # Watchers allowed per signal.
    MAX_WATCHERS = 16

    private SLOTS     = 65
    private FORBIDDEN = {::Signal::CHLD, ::Signal::SEGV, ::Signal::BUS, ::Signal::FPE, ::Signal::ILL, ::Signal::KILL, ::Signal::STOP}

    # eventfds by signal and watcher, -1 for free; written by the handler.
    @@fds = Pointer(Int32).malloc(SLOTS * MAX_WATCHERS, -1)
    # Number of handlers running, so closing waits before reusing an fd.
    @@running = Atomic(Int32).new(0)
    @@previous = {} of Int32 => LibC::Sigaction
    @@mutex = Thread::Mutex.new

    getter signal : ::Signal

    @fd : Int32
    @slot : Int32 = -1
    @counter = Bytes.new(8)

    # Starts collecting *signal*. Raises `ArgumentError` for signals that
    # cannot be watched or when *signal* has `MAX_WATCHERS` watchers.
    def initialize(@signal : ::Signal)
      raise ArgumentError.new("cannot watch #{signal}") if FORBIDDEN.includes?(signal)
      @fd = LibC.eventfd(0, LibC::EFD_CLOEXEC | LibC::O_NONBLOCK)
      raise RuntimeError.from_errno("eventfd") if @fd < 0
      sig = signal.value
      @@mutex.synchronize do
        base = sig * MAX_WATCHERS
        free = (0...MAX_WATCHERS).find { |i| @@fds[base + i] < 0 }
        unless free
          LibC.close(@fd)
          raise ArgumentError.new("too many watchers for #{signal}")
        end
        install(sig) unless (0...MAX_WATCHERS).any? { |i| @@fds[base + i] >= 0 }
        @slot = base + free
        Atomic::Ops.store(@@fds + @slot, @fd, :release, volatile: true)
      end
    end

    # Runs *block* once the signal arrived, with the number of deliveries
    # since the previous wait; return `Action::Rearm` to keep waiting.
    def wait(loop : Loop, c : Completion, &block : Loop, Completion, Int32 | Error -> Action?) : Nil
      loop.read(c, @fd, @counter) do |l, comp, r|
        if error = r.error
          block.call(l, comp, error)
        else
          block.call(l, comp, @counter.to_unsafe.as(UInt64*).value.to_i32)
        end
      end
    end

    # Stops watching; restores the previous handler when this was the
    # signal's last watcher. Call only while no wait is active.
    def close : Nil
      return if @slot < 0
      sig = @signal.value
      @@mutex.synchronize do
        Atomic::Ops.store(@@fds + @slot, -1, :release, volatile: true)
        @slot = -1
        base = sig * MAX_WATCHERS
        restore(sig) unless (0...MAX_WATCHERS).any? { |i| @@fds[base + i] >= 0 }
      end
      # A handler may still hold the fd.
      while @@running.get(:acquire) > 0
        Thread.sleep(10.microseconds)
      end
      LibC.close(@fd)
    end

    def finalize
      close
    end

    # :nodoc:
    # Signal handler: bumps the eventfd of every watcher of *sig*.
    def self.handle(sig : Int32) : Nil
      return unless 0 < sig < SLOTS
      @@running.add(1, :acquire)
      errno = Errno.value
      base = sig * MAX_WATCHERS
      one = 1_u64
      MAX_WATCHERS.times do |i|
        fd = Atomic::Ops.load(@@fds + base + i, :acquire, volatile: true)
        LibC.write(fd, pointerof(one), sizeof(UInt64)) if fd >= 0
      end
      Errno.value = errno
      @@running.sub(1, :release)
    end

    private def install(sig : Int32) : Nil
      action = LibC::Sigaction.new
      action.sa_sigaction = LibC::SigactionHandlerT.new do |s, _, _|
        Xev::Signal.handle(s)
      end
      action.sa_flags = LibC::SA_SIGINFO | LibC::SA_RESTART
      LibC.sigemptyset(pointerof(action.@sa_mask))
      old = LibC::Sigaction.new
      if LibC.sigaction(sig, pointerof(action), pointerof(old)) != 0
        raise RuntimeError.from_errno("sigaction")
      end
      @@previous[sig] = old
    end

    private def restore(sig : Int32) : Nil
      return unless previous = @@previous.delete(sig)
      old : LibC::Sigaction = previous
      LibC.sigaction(sig, pointerof(old), nil)
    end
  end
end
