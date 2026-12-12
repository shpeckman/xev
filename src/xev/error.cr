module Xev
  # Raised by `Result#value` when an operation failed.
  class Error < Exception
    getter op : Op
    getter errno : Errno

    def initialize(@op : Op, @errno : Errno)
      super("#{op.to_s.downcase}: #{errno.message}")
    end

    # Returns `true` when the operation was canceled.
    def canceled? : Bool
      errno.ecanceled?
    end
  end
end
