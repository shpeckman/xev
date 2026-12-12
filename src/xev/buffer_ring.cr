require "weak_ref"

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
  #
  # Two modes make a ring of large buffers go further on io_uring; both
  # serve one read at a time:
  #
  # - *incremental* (Linux 6.12): a read fills only part of a buffer, and
  #   later reads continue in the rest of it, so small messages do not each
  #   use up a whole buffer.
  # - *bundle* (Linux 6.10): one `Loop#recv` fills several consecutive
  #   buffers, so a large burst arrives in one callback. `Result#buffer`
  #   is then one contiguous slice across them.
  class BufferRing
    # Returns the number of buffers.
    getter count : Int32

    # Returns the size of each buffer in bytes.
    getter size : Int32

    # :nodoc:
    getter group : UInt16

    # Returns `true` when one receive may fill several buffers.
    getter? bundle : Bool

    @loop : Loop
    @storage : Bytes
    @mirrored = false
    @ring : LibUring::Buf* = Pointer(LibUring::Buf).null
    @ring_size : LibC::SizeT = LibC::SizeT.new(0)
    @tail : UInt16 = 0
    @free = Deque(Int32).new
    @closed = false
    @incremental = false
    # Bytes the kernel already filled in each buffer, in incremental mode.
    @offsets = Slice(Int32).empty
    # The read that last used a ring of one-read-at-a-time mode; weak, as
    # the completion refers back to the ring.
    @owner : WeakRef(Completion)? = nil

    # Creates *count* buffers of *size* bytes for reads on *loop*, in
    # *incremental* or *bundle* mode when asked.
    #
    # Raises `ArgumentError` unless *count* is a power of two up to 32768
    # and *size* is positive, when both modes are asked, and in *bundle*
    # mode unless `count * size` is a multiple of the page size.
    def initialize(@loop : Loop, @count : Int32, @size : Int32, *, incremental : Bool = false, @bundle : Bool = false)
      unless 0 < count <= 32768 && count & (count - 1) == 0
        raise ArgumentError.new("buffer count must be a power of two up to 32768")
      end
      raise ArgumentError.new("buffer size must be positive") unless size > 0
      raise ArgumentError.new("a buffer ring is either incremental or bundled") if incremental && bundle
      @storage = bundle ? mirror(count.to_i64 * size) : Bytes.new(count.to_i64 * size)
      @mirrored = bundle
      @group = loop.next_buffer_group
      register(incremental)
    end

    # Returns `true` when the kernel picks the buffers (io_uring), `false`
    # when the loop does in user space.
    def kernel? : Bool
      !@ring.null?
    end

    # Returns `true` when reads fill buffers part by part; `false` when the
    # mode was not asked for or the kernel lacks it.
    def incremental? : Bool
      @incremental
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
      LibC.munmap(@ring.as(Void*), @ring_size) unless @ring.null?
      LibC.munmap(@storage.to_unsafe.as(Void*), LibC::SizeT.new(@storage.size) * 2) if @mirrored
    end

    # :nodoc:
    def ring_address : UInt64
      @ring.address
    end

    # Makes *c* the read of a one-read-at-a-time ring. Raises
    # `ArgumentError` while another read uses it.
    protected def claim(c : Completion) : Nil
      return unless @incremental || @bundle
      owner = @owner.try &.value
      return if owner.same?(c)
      if owner && !owner.state.dead?
        raise ArgumentError.new("an incremental or bundled buffer ring serves one read at a time")
      end
      @owner = WeakRef.new(c)
    end

    # Returns buffer *bid*.
    protected def slot(bid : Int32) : Bytes
      @storage[bid * @size, @size]
    end

    # Returns where the data of a read into buffer *bid* starts.
    protected def data(bid : Int32) : UInt8*
      ptr = slot(bid).to_unsafe
      @incremental ? ptr + @offsets[bid] : ptr
    end

    # Takes a free buffer in user space mode; `nil` when none is left.
    protected def take : Int32?
      @free.shift?
    end

    # Hands back the buffers a read of *res* bytes into *bid* used up once
    # its callback returned; *flags* are the read's completion flags.
    protected def release(bid : Int32, res : Int32, flags : UInt32) : Nil
      return if @closed
      if @ring.null?
        @free << bid
      elsif @incremental
        # The kernel keeps filling the buffer while it reports more room.
        if flags & LibUring::IORING_CQE_F_BUF_MORE != 0
          @offsets[bid] += Math.max(res, 0)
          return
        end
        @offsets[bid] = 0
        push(bid)
        publish
      else
        # A bundle fills buffers in ring order, each but the last in full.
        used = res > @size ? (res + @size - 1) // @size : 1
        used.times { |i| push((bid + i) & (@count - 1)) }
        publish
      end
    end

    private def register(incremental : Bool) : Nil
      page = LibC.sysconf(LibC::SC_PAGESIZE).to_u64
      bytes = @count.to_u64 * sizeof(LibUring::Buf)
      @ring_size = LibC::SizeT.new((bytes + page - 1) // page * page)
      ptr = LibC.mmap(nil, @ring_size, LibC::PROT_READ | LibC::PROT_WRITE, LibC::MAP_PRIVATE | LibC::MAP_ANONYMOUS, -1, 0)
      if ptr != LibC::MAP_FAILED
        @ring = ptr.as(LibUring::Buf*)
        if incremental && @loop.register_buffer_ring(self, incremental: true)
          @incremental = true
          @offsets = Slice(Int32).new(@count, 0)
        elsif !@loop.register_buffer_ring(self, incremental: false)
          LibC.munmap(ptr, @ring_size)
          @ring = Pointer(LibUring::Buf).null
        end
        unless @ring.null?
          @count.times { |bid| push(bid) }
          publish
          return
        end
      end
      @count.times { |bid| @free << bid }
    end

    # Maps *bytes* of memory twice in a row, so a slice that runs past the
    # last buffer continues in the first one.
    private def mirror(bytes : Int64) : Bytes
      page = LibC.sysconf(LibC::SC_PAGESIZE).to_i64
      unless bytes % page == 0
        raise ArgumentError.new("a bundled buffer ring needs count * size to be a multiple of #{page}")
      end
      size = LibC::SizeT.new(bytes)
      fd = LibXev.memfd_create("xev-buffer-ring", LibXev::MFD_CLOEXEC)
      raise RuntimeError.from_errno("memfd_create") if fd < 0
      begin
        raise RuntimeError.from_errno("ftruncate") if LibC.ftruncate(fd, bytes) != 0
        base = LibC.mmap(nil, size * 2, LibC::PROT_NONE, LibC::MAP_PRIVATE | LibC::MAP_ANONYMOUS, -1, 0)
        raise RuntimeError.from_errno("mmap") if base == LibC::MAP_FAILED
        2.times do |half|
          at = base.as(UInt8*) + size * half
          mapped = LibC.mmap(at.as(Void*), size, LibC::PROT_READ | LibC::PROT_WRITE, LibC::MAP_SHARED | LibC::MAP_FIXED, fd, 0)
          if mapped == LibC::MAP_FAILED
            errno = Errno.value
            LibC.munmap(base, size * 2)
            raise RuntimeError.from_os_error("mmap", errno)
          end
        end
        Bytes.new(base.as(UInt8*), bytes)
      ensure
        LibC.close(fd)
      end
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
