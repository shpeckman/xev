module Xev
  # Watches a child process for exit through a pidfd.
  #
  # ```
  # child = Process.new("true")
  # watcher = Xev::Process.new(child.pid)
  # watcher.wait(loop, c) { |_, _, status| p status }
  # ```
  class Process
    @fd : Int32

    # Opens a pidfd for *pid*, which must be a child of this process.
    def initialize(pid : Int64 | Int32)
      @fd = LibC.syscall(LibXev::SYS_PIDFD_OPEN, pid.to_i32, LibC::O_NONBLOCK).to_i32
      raise RuntimeError.from_errno("pidfd_open") if @fd < 0
    end

    # Runs *block* on *loop* once the process exits, with its status or the
    # `Error` that ended the wait. The block's `Action::Rearm` is ignored: a
    # process exits once.
    def wait(loop : Loop, c : Completion, &block : Loop, Completion, ::Process::Status | Error -> Action?) : Nil
      fd = @fd
      loop.poll(c, fd) do |l, comp, r|
        if error = r.error
          block.call(l, comp, error)
        else
          block.call(l, comp, reap(fd))
        end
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

    private def reap(fd : Int32) : ::Process::Status | Error
      info = LibXev::SiginfoChild.new
      if LibXev.waitid(LibXev::P_PIDFD, fd.to_u32, pointerof(info), LibXev::WEXITED) < 0
        return Error.new(Op::Poll, Errno.value)
      end
      case info.si_code
      when LibXev::CLD_EXITED
        ::Process::Status[info.si_status]
      else
        ::Process::Status[Signal.new(info.si_status)]
      end
    end
  end
end
