module Xev
  # :nodoc:
  # Kernel interface behind a `Loop`. A backend starts completions the loop
  # hands it and reports results through `Loop#complete`.
  abstract class Backend
    # Starts or queues *c*, whose state is `State::Adding`.
    abstract def submit(c : Completion) : Nil

    # Delivers ready results to *loop*; blocks for at least one result when *wait*.
    abstract def tick(loop : Loop, wait : Bool) : Nil

    # Moves an active timer to *deadline* in place. Returns `false` when the
    # backend needs a cancel round trip instead.
    def reschedule(c : Completion, deadline : LibUring::KernelTimespec) : Bool
      false
    end

    # Stops active *c* at once without a result. Returns `false` when the
    # backend needs a cancel round trip instead.
    def delete(c : Completion) : Bool
      false
    end

    # Releases kernel resources.
    abstract def close : Nil
  end
end

require "./backend/uring"
require "./backend/epoll"
