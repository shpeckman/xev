module Xev
  # File descriptor for regular files, pipes and terminals driven by a `Loop`.
  #
  # Regular files cannot be polled; on the epoll backend their operations run
  # on the loop's thread pool.
  #
  # ```
  # file = Xev::File.new(::File.open("data.txt"))
  # file.pread(loop, c, Bytes.new(4096), 0) { |_, _, result| p result.value }
  # ```
  class File
    getter fd : Int32

    # Wraps *file*, which must stay open while operations are active.
    def self.new(file : ::IO::FileDescriptor) : self
      new(file.fd)
    end

    # Wraps the descriptor *fd*.
    def initialize(@fd : Int32)
    end

    # Reads into *buffer* at the current position.
    def read(loop : Loop, c : Completion, buffer : Bytes, &block : Loop, Completion, Result -> Action?) : Nil
      loop.read(c, @fd, buffer, &block)
    end

    # Reads into *buffer* at *offset*.
    def pread(loop : Loop, c : Completion, buffer : Bytes, offset : Int64, &block : Loop, Completion, Result -> Action?) : Nil
      loop.pread(c, @fd, buffer, offset, &block)
    end

    # Writes *buffer* at the current position.
    def write(loop : Loop, c : Completion, buffer : Bytes, &block : Loop, Completion, Result -> Action?) : Nil
      loop.write(c, @fd, buffer, &block)
    end

    # Writes *buffer* at *offset*.
    def pwrite(loop : Loop, c : Completion, buffer : Bytes, offset : Int64, &block : Loop, Completion, Result -> Action?) : Nil
      loop.pwrite(c, @fd, buffer, offset, &block)
    end

    # Appends *buffer* to *queue* for writing at the current position;
    # *block* runs once all of it was written. See `WriteQueue`.
    def queue_write(loop : Loop, queue : WriteQueue, c : Completion, buffer : Bytes, &block : Loop, Completion, Result -> Action?) : Nil
      queue.push(loop, c, Op::Write, @fd, buffer, 0_i64, block)
    end

    # Appends *buffer* to *queue* for writing at *offset*; *block* runs once
    # all of it was written. See `WriteQueue`.
    def queue_pwrite(loop : Loop, queue : WriteQueue, c : Completion, buffer : Bytes, offset : Int64, &block : Loop, Completion, Result -> Action?) : Nil
      queue.push(loop, c, Op::Pwrite, @fd, buffer, offset, block)
    end

    # Waits until the descriptor reports *events*; `Result#value` holds the
    # `PollEvents` that fired. A regular file is always ready.
    def poll(loop : Loop, c : Completion, events : PollEvents = :in, &block : Loop, Completion, Result -> Action?) : Nil
      loop.poll(c, @fd, events, &block)
    end

    # Closes the descriptor.
    def close(loop : Loop, c : Completion, &block : Loop, Completion, Result -> Action?) : Nil
      loop.close(c, @fd, &block)
    end
  end
end
