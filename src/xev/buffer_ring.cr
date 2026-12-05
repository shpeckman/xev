module Xev
  # Pool of equally sized buffers that reads pick from when data arrives,
  # instead of each read holding its own buffer while it waits.
  #
  # On io_uring the ring is registered with the kernel as a provided buffer
  # ring (`IORING_REGISTER_PBUF_RING`, Linux 5.19), which multishot receives
  # need. Elsewhere the loop takes a free buffer right before the read in
  # user space. A read that finds no free buffer fails with `Errno::ENOBUFS`.
  #
  # `Result#buffer` holds the received bytes; the buffer returns to the ring
  # when the callback returns.
  #
  # ```
  # ring = Xev::BufferRing.new(loop, count: 64, size: 4096)
  # loop.recv(c, fd, ring, multishot: true) do |_, _, r|
  #   if data = r.buffer
  #     handle(data)
  #     Xev::Action::Rearm
  #   end
  # end
  # ```
  class BufferRing
    # Returns the number of buffers.
    getter count : Int32

    # Returns the size of each buffer in bytes.
    getter size : Int32

    # :nodoc:
    getter group : UInt16

    @loop : Loop
    @storage : Bytes
    @ring : LibUring::Buf* = Pointer(LibUring::Buf).null
    @ring_size : LibC::SizeT = LibC::SizeT.new(0)
    @tail : UInt16 = 0
    @free = Deque(Int32).new
    @closed = false

    # Creates *count* buffers of *size* bytes for reads on *loop*.
    #
    # Raises `ArgumentError` unless *count* is a power of two up to 32768
    # and *size* is positive.
    def initialize(@loop : Loop, @count : Int32, @size : Int32)
      unless 0 < count <= 32768 && count & (count - 1) == 0
        raise ArgumentError.new("buffer count must be a power of two up to 32768")
      end
      raise ArgumentError.new("buffer size must be positive") unless size > 0
      @storage = Bytes.new(count.to_i64 * size)
      @group = loop.next_buffer_group
      register
    end

    # Returns `true` when the kernel picks the buffers (io_uring), `false`
    # when the loop does in user space.
    def kernel? : Bool
      !@ring.null?
    end

    # Unregisters the ring. Call only while no read uses it.
    def close : Nil
      return if @closed
      @closed = true
      return if @ring.null?
      @loop.unregister_buffer_ring(self) unless @loop.closed?
      LibC.munmap(@ring.as(Void*), @ring_size)
      @ring = Pointer(LibUring::Buf).null
    end

    def finalize
      return if @ring.null?
      LibC.munmap(@ring.as(Void*), @ring_size)
    end

    # :nodoc:
    def ring_address : UInt64
      @ring.address
    end

    # Returns buffer *bid*.
    protected def slot(bid : Int32) : Bytes
      @storage[bid * @size, @size]
    end

    # Takes a free buffer in user space mode; `nil` when none is left.
    protected def take : Int32?
      @free.shift?
    end

    # Hands buffer *bid* back after its callback returned.
    protected def recycle(bid : Int32) : Nil
      return if @closed
      if @ring.null?
        @free << bid
      else
        push(bid)
        publish
      end
    end

    private def register : Nil
      page = LibC.sysconf(LibC::SC_PAGESIZE).to_u64
      bytes = @count.to_u64 * sizeof(LibUring::Buf)
      @ring_size = LibC::SizeT.new((bytes + page - 1) // page * page)
      ptr = LibC.mmap(nil, @ring_size, LibC::PROT_READ | LibC::PROT_WRITE, LibC::MAP_PRIVATE | LibC::MAP_ANONYMOUS, -1, 0)
      if ptr != LibC::MAP_FAILED
        @ring = ptr.as(LibUring::Buf*)
        if @loop.register_buffer_ring(self)
          @count.times { |bid| push(bid) }
          publish
          return
        end
        LibC.munmap(ptr, @ring_size)
        @ring = Pointer(LibUring::Buf).null
      end
      @count.times { |bid| @free << bid }
    end

    # Writes entry *bid* at the local tail. The tail field shares the first
    # entry's reserved bytes, so only the other fields are written.
    private def push(bid : Int32) : Nil
      entry = (@ring + (@tail & (@count - 1))).as(UInt8*)
      entry.as(UInt64*).value = slot(bid).to_unsafe.address
      (entry + 8).as(UInt32*).value = @size.to_u32
      (entry + 12).as(UInt16*).value = bid.to_u16
      @tail &+= 1
    end

    private def publish : Nil
      Atomic::Ops.store((@ring.as(UInt8*) + 14).as(UInt16*), @tail, :release, volatile: true)
    end
  end
end
