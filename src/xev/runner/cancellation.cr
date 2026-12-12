module Xev
  class Runner
    # :nodoc:
    # A deadline, or the cancellation of a `Scope`'s fibers. Loop thread
    # only, once handed to the runner.
    class Cancellation
      # Why the operations of the fibers inside end, once they must.
      property errno : Errno? = nil

      getter timer : Completion { Completion.new }
    end
  end
end
