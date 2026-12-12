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
    include Ops

    getter fd : Int32

    # Wraps *file*, which must stay open while operations are active.
    def self.new(file : ::IO::FileDescriptor) : self
      new(file.fd)
    end

    # Wraps the descriptor *fd*.
    def initialize(@fd : Int32)
    end

    # Reads into *buffer* at the current position.
    fd_op read

    # Reads into *buffer* at *offset*.
    fd_op pread

    # Writes *buffer* at the current position.
    fd_op write

    # Writes *buffer* at *offset*.
    fd_op pwrite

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

    # Reads into *buffers* in order, at *offset* or the current position.
    fd_op readv

    # Writes *buffers* in order, at *offset* or the current position.
    fd_op writev

    # Truncates or extends the file to *length* bytes.
    fd_op ftruncate

    # Allocates *length* bytes of the file from *offset*.
    fd_op fallocate

    # Declares how *length* bytes from *offset* will be used; see
    # `Loop#fadvise`.
    fd_op fadvise

    # Writes back *length* bytes from *offset*; see `Loop#sync_file_range`.
    fd_op sync_file_range

    # Reads extended attribute *name* into *buffer*; see `Loop#getxattr`.
    fd_op getxattr

    # Sets extended attribute *name* to *value*; see `Loop#setxattr`.
    fd_op setxattr

    # Waits until the descriptor reports *events*; `Result#value` holds the
    # `PollEvents` that fired. A regular file is always ready.
    fd_op poll

    # Closes the descriptor; operations still waiting on it stop first.
    fd_op close
  end
end
