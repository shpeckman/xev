module Xev
  # Kernel resources of one object: fds and memory mappings, released by
  # `#release` or by the GC once the object is gone.
  #
  # The holder references nothing that could lead back to its owner. The GC
  # never finalizes objects in a cycle of finalizable objects, and owners
  # such as backends reach themselves through completion callbacks that
  # capture their loop, so a finalizer on the owner would leak its fds.
  private class Resources
    @fds = [] of Int32
    @maps = [] of {Void*, LibC::SizeT}

    # Takes ownership of *fd* and returns it.
    def adopt(fd : Int32) : Int32
      @fds << fd
      fd
    end

    # Takes ownership of the mapping at *ptr* of *size* bytes and returns
    # *ptr*.
    def adopt(ptr : Void*, size : LibC::SizeT) : Void*
      @maps << {ptr, size}
      ptr
    end

    # Closes *fd* now.
    def close(fd : Int32) : Nil
      LibC.close(fd) if @fds.delete(fd)
    end

    # Unmaps the mapping at *ptr* now.
    def unmap(ptr : Void*) : Nil
      if index = @maps.index { |map| map[0] == ptr }
        ptr, size = @maps.delete_at(index)
        LibC.munmap(ptr, size)
      end
    end

    # Unmaps every mapping, then closes every fd.
    def release : Nil
      @maps.each { |(ptr, size)| LibC.munmap(ptr, size) }
      @maps.clear
      @fds.each { |fd| LibC.close(fd) }
      @fds.clear
    end

    def finalize
      release
    end
  end
end
