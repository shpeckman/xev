module Xev
  # Ordered writes to one fd.
  #
  # `TCP#queue_write`, `File#queue_write` and `File#queue_pwrite` append to
  # a queue. Writes queued behind one in flight go out together in one
  # vectored write once it finishes; a short write resubmits the rest. Each
  # callback runs after its whole buffer was written, in submission order,
  # with `Result#value` returning the buffer size. A failed write reports the
  # error to the first unfinished buffer and the queue moves on.
  #
  # A callback returning `Action::Rearm` appends the same buffer again.
  #
  # The queue writes through a completion of its own: the one given to each
  # write is only handed back to its callback.
  #
  # ```
  # queue = Xev::WriteQueue.new
  # tcp.queue_write(loop, queue, Xev::Completion.new, "hello ".to_slice) { nil }
  # tcp.queue_write(loop, queue, Xev::Completion.new, "world".to_slice) { nil }
  # ```
  class WriteQueue
    private record Request, completion : Completion, op : Op, fd : Int32,
      buffer : Bytes, offset : Int64, callback : Callback

    # Most buffers one vectored write carries (IOV_MAX).
    private MAX_BATCH = 1024

    @requests = Deque(Request).new
    # Bytes of the first request already written.
    @written = 0
    # Requests the write in flight carries; 0 when none is in flight.
    @batch = 0
    @completion = Completion.new
    @iov = Pointer(LibC::Iovec).null
    @iov_capacity = 0
    @on_write : Callback

    def initialize
      @on_write = Callback.new { |loop, _, result| written(loop, result) }
    end

    # Returns the number of writes not yet finished.
    def size : Int32
      @requests.size
    end

    def empty? : Bool
      @requests.empty?
    end

    protected def push(loop : Loop, c : Completion, op : Op, fd : Int32, buffer : Bytes,
                       offset : Int64, callback : Callback) : Nil
      raise ArgumentError.new("completion is already active") unless c.state.dead?
      @requests.push(Request.new(c, op, fd, buffer, offset, callback))
      submit(loop)
    end

    private def submit(loop : Loop) : Nil
      return if @batch > 0
      return unless first = @requests.first?
      head = first.buffer + @written
      offset = first.op.pwrite? ? first.offset + @written : 0_i64
      @batch = batch_size(first)
      if @batch == 1
        loop.add(@completion.prepare(first.op, @on_write, first.fd, head, offset))
      else
        loop.add(@completion.prepare(Op::Writev, @on_write, first.fd, iovecs(head), first.op.pwrite? ? offset : -1_i64))
      end
    end

    # Counts the requests, from the first on, that one write can carry: those
    # on the same fd with the same op and, for positioned writes, each
    # starting where the previous one ends.
    private def batch_size(first : Request) : Int32
      count = 1
      next_offset = first.offset + first.buffer.size
      while count < MAX_BATCH && (r = @requests[count]?)
        break unless r.fd == first.fd && r.op == first.op
        if r.op.pwrite?
          break unless r.offset == next_offset
          next_offset += r.buffer.size
        end
        count += 1
      end
      count
    end

    # Fills the iovec array with *head*, the rest of the first request, and
    # the buffers of the other requests of the batch.
    private def iovecs(head : Bytes) : Bytes
      if @iov_capacity < @batch
        @iov_capacity = Math.pw2ceil(@batch)
        @iov = Pointer(LibC::Iovec).malloc(@iov_capacity)
      end
      @iov[0] = LibC::Iovec.new(iov_base: head.to_unsafe.as(Void*), iov_len: head.size)
      (1...@batch).each do |i|
        b = @requests[i].buffer
        @iov[i] = LibC::Iovec.new(iov_base: b.to_unsafe.as(Void*), iov_len: b.size)
      end
      Bytes.new(@iov.as(UInt8*), @batch * sizeof(LibC::Iovec))
    end

    private def written(loop : Loop, result : Result) : Action?
      batch = @batch
      if result.ok?
        left = result.raw
        batch.times do
          r = @requests.first
          rest = r.buffer.size - @written
          if rest > left
            @written += left
            break
          end
          left -= rest
          finish(loop, r, Result.new(r.op, r.buffer.size))
        end
      else
        finish(loop, @requests.first, result)
      end
      # Writes queued by the callbacks above wait for this point to join
      # the next batch.
      @batch = 0
      submit(loop)
      nil
    end

    private def finish(loop : Loop, r : Request, result : Result) : Nil
      @requests.shift
      @written = 0
      @requests.push(r) if r.callback.call(loop, r.completion, result) == Action::Rearm
    end
  end
end
