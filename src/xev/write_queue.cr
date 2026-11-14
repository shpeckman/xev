module Xev
  # Ordered writes to one fd.
  #
  # `TCP#queue_write`, `File#queue_write` and `File#queue_pwrite` append to
  # a queue. One write is in flight at a time; a short write resubmits the
  # rest of its buffer, so each callback runs after its whole buffer was
  # written, in submission order, with `Result#value` returning the buffer
  # size. A failed write reports the error and the queue moves on.
  #
  # A callback returning `Action::Rearm` appends the same buffer again.
  #
  # ```
  # queue = Xev::WriteQueue.new
  # tcp.queue_write(loop, queue, Xev::Completion.new, "hello ".to_slice) { nil }
  # tcp.queue_write(loop, queue, Xev::Completion.new, "world".to_slice) { nil }
  # ```
  class WriteQueue
    private record Request, completion : Completion, op : Op, fd : Int32,
      buffer : Bytes, offset : Int64, callback : Callback

    @requests = Deque(Request).new
    @written = 0
    @in_flight = false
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
      return if @in_flight
      return unless r = @requests.first?
      @in_flight = true
      offset = r.op.pwrite? ? r.offset + @written : 0_i64
      loop.add(r.completion.prepare(r.op, @on_write, r.fd, r.buffer + @written, offset))
    end

    private def written(loop : Loop, result : Result) : Action?
      deliver(loop, result)
      nil
    end

    private def deliver(loop : Loop, result : Result) : Nil
      r = @requests.first
      @in_flight = false
      if result.ok?
        @written += result.raw
        if @written < r.buffer.size
          submit(loop)
          return
        end
        result = Result.new(r.op, r.buffer.size)
      end

      @requests.shift
      @written = 0
      if r.callback.call(loop, r.completion, result) == Action::Rearm
        @requests.push(r)
      end
      submit(loop)
    end
  end
end
