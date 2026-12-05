module Xev
  # Watches a child process for exit through a pidfd.
  #
  # Crystal's runtime reaps every child itself. Watch a `::Process` to get
  # its status reliably; watching a bare pid only reads the status while the
  # child is still a zombie.
  #
  # ```
  # child = Process.new("true")
  # watcher = Xev::Process.new(child)
  # watcher.wait(loop, c) { |_, _, status| p status }
  # ```
  class Process
    include Ops

    @fd : Int32
    @process : ::Process?

    # Watches *process*. Its status comes from `::Process#wait`, so do not
    # call that yourself.
    def self.new(process : ::Process) : self
      new(process.pid, process)
    end

    # Watches the child *pid*.
    #
    # The status is read without reaping the child. When the runtime reaps it
    # first, the wait ends with an `Error` for `Errno::ECHILD`.
    def self.new(pid : Int64 | Int32) : self
      new(pid, nil)
    end

    private def initialize(pid : Int64 | Int32, @process : ::Process?)
      @fd = LibC.syscall(LibXev::SYS_PIDFD_OPEN, pid.to_i32, LibC::O_NONBLOCK).to_i32
      raise RuntimeError.from_errno("pidfd_open") if @fd < 0
    end

    # Runs *block* on *loop* once the process exits, with its status or the
    # `Error` that ended the wait. The block's `Action::Rearm` is ignored: a
    # process exits once.
    #
    # For a watched `::Process`, the loop's fiber may briefly yield to the
    # runtime's reaper before *block* runs.
    def wait(loop : Loop, c : Completion, &block : Loop, Completion, ::Process::Status | Error -> Action?) : Nil
      fd = @fd
      process = @process
      loop.poll(c, fd) do |l, comp, r|
        if error = r.error
          block.call(l, comp, error)
          next
        end
        status = process ? process.wait : peek(fd)
        next Action::Rearm if status.nil?
        block.call(l, comp, status)
        nil
      end
    end

    # Closes the pidfd. Call only while no wait is active.
    def close : Nil
      return if @fd < 0
      LibC.close(@fd)
      @fd = -1
    end

    def finalize
      close
    end

    # Reads the exit status without reaping; `nil` while still running.
    private def peek(fd : Int32) : ::Process::Status | Error | Nil
      info = LibXev::SiginfoChild.new
      flags = LibXev::WEXITED | LibXev::WNOWAIT | LibXev::WNOHANG
      if LibXev.waitid(LibXev::P_PIDFD, fd.to_u32, pointerof(info), flags) < 0
        return Error.new(Op::Poll, Errno.value)
      end
      return if info.si_pid == 0
      case info.si_code
      when LibXev::CLD_EXITED
        ::Process::Status[info.si_status]
      else
        ::Process::Status[::Signal.new(info.si_status)]
      end
    end
  end
end
