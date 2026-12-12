module Xev
  # :nodoc:
  # A block to run once a future completes, in a future's lock-free list.
  class FutureCallback
    getter proc : Proc(Nil)
    property next : FutureCallback?

    def initialize(@proc : Proc(Nil))
    end

    # Heads the list of a complete future: later callbacks run at once.
    DONE = new(-> { })
  end
end
