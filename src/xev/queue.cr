module Xev
  # :nodoc:
  # Intrusive FIFO of completions linked through `Completion#link`. The
  # `queued` flag guards against pushing a completion twice.
  struct Queue
    @head : Completion? = nil
    @tail : Completion? = nil

    def push(c : Completion) : Nil
      return if c.queued
      c.queued = true
      c.link = nil
      if tail = @tail
        tail.link = c
      else
        @head = c
      end
      @tail = c
    end

    def pop : Completion?
      return unless c = @head
      @head = c.link
      @tail = nil unless @head
      c.link = nil
      c.queued = false
      c
    end

    def peek : Completion?
      @head
    end

    def empty? : Bool
      @head.nil?
    end
  end

  # :nodoc:
  # Intrusive doubly linked lists holding every queued or active completion,
  # which keeps them reachable by the GC while only the kernel references
  # them. Operations on a descriptor are listed per descriptor, so closing
  # it finds them without a scan.
  struct LiveSet
    @other : Completion? = nil
    # Heads of the per-descriptor lists, indexed by descriptor. A raw
    # buffer rather than an `Array`: the array's bounds checks and growth
    # loop cost the runner benchmark about 10% under eight fibers.
    @heads = Pointer(Completion?).null
    @capacity = 0

    def add(c : Completion) : Nil
      key = c.live_fd
      c.live_prev = nil
      if key < 0
        c.live_next = @other
        @other.try &.live_prev = c
        @other = c
      else
        grow(key) if key >= @capacity
        head = @heads[key]
        c.live_next = head
        head.try &.live_prev = c
        @heads[key] = c
      end
    end

    @[NoInline]
    private def grow(key : Int32) : Nil
      capacity = Math.max(64, Math.pw2ceil(key + 1))
      heads = Pointer(Completion?).malloc(capacity)
      heads.copy_from(@heads, @capacity)
      @heads = heads
      @capacity = capacity
    end

    # Yields every completion; *block* may remove the yielded one.
    def each(& : Completion ->) : Nil
      walk(@other) { |c| yield c }
      @capacity.times { |i| walk(@heads[i]) { |c| yield c } }
    end

    # Yields the completions listed under *fd*; *block* may remove the
    # yielded one.
    def each_on(fd : Int32, & : Completion ->) : Nil
      walk(@heads[fd]) { |c| yield c } if 0 <= fd < @capacity
    end

    private def walk(node : Completion?, &) : Nil
      while c = node
        node = c.live_next
        yield c
      end
    end

    def remove(c : Completion) : Nil
      prev = c.live_prev
      succ = c.live_next
      if prev
        prev.live_next = succ
      else
        key = c.live_fd
        if key < 0
          return unless @other.same?(c)
          @other = succ
        else
          return unless key < @capacity && @heads[key].same?(c)
          @heads[key] = succ
        end
      end
      succ.try &.live_prev = prev
      c.live_prev = nil
      c.live_next = nil
    end
  end

  # :nodoc:
  # Intrusive pairing heap of timer completions ordered by deadline, after
  # libxev's heap.zig (two-pass sibling combine).
  struct TimerHeap
    @root : Completion? = nil

    def peek : Completion?
      @root
    end

    def insert(c : Completion) : Nil
      c.heap_child = nil
      c.heap_sibling = nil
      c.heap_prev = nil
      @root = (root = @root) ? meld(root, c) : c
    end

    def delete_min : Completion?
      return unless root = @root
      @root = (child = root.heap_child) ? combine_siblings(child) : nil
      clear(root)
      root
    end

    def remove(c : Completion) : Nil
      if c.same?(@root)
        delete_min
        return
      end
      return unless prev = c.heap_prev

      # Detach c from its parent or left sibling.
      if prev.heap_child.same?(c)
        prev.heap_child = c.heap_sibling
      else
        prev.heap_sibling = c.heap_sibling
      end
      c.heap_sibling.try &.heap_prev = prev

      if child = c.heap_child
        sub = combine_siblings(child)
        @root = (root = @root) ? meld(root, sub) : sub
      end
      clear(c)
    end

    private def clear(c : Completion) : Nil
      c.heap_child = nil
      c.heap_sibling = nil
      c.heap_prev = nil
    end

    private def less?(a : Completion, b : Completion) : Bool
      x = a.deadline
      y = b.deadline
      x.tv_sec < y.tv_sec || (x.tv_sec == y.tv_sec && x.tv_nsec < y.tv_nsec)
    end

    # Melds two heap roots; *a* and *b* must have no siblings.
    private def meld(a : Completion, b : Completion) : Completion
      parent, child = less?(b, a) ? {b, a} : {a, b}
      child.heap_sibling = parent.heap_child
      parent.heap_child.try &.heap_prev = child
      child.heap_prev = parent
      parent.heap_child = child
      parent.heap_sibling = nil
      parent.heap_prev = nil
      parent
    end

    private def combine_siblings(first : Completion) : Completion
      # Pass 1: meld pairs left to right, linking results through heap_prev.
      pairs : Completion? = nil
      node : Completion? = first
      while a = node
        b = a.heap_sibling
        unless b
          a.heap_prev = pairs
          pairs = a
          break
        end
        node = b.heap_sibling
        a.heap_sibling = nil
        b.heap_sibling = nil
        m = meld(a, b)
        m.heap_prev = pairs
        pairs = m
      end

      # Pass 2: meld right to left.
      result = pairs.not_nil!
      rest = result.heap_prev
      result.heap_prev = nil
      result.heap_sibling = nil
      while m = rest
        rest = m.heap_prev
        m.heap_prev = nil
        m.heap_sibling = nil
        result = meld(result, m)
      end
      result
    end
  end
end
