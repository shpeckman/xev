The loop
========

.. contents::
   :local:

Creating and running a loop
---------------------------

.. code-block:: crystal

   require "xev"

   loop = Xev::Loop.new
   c = Xev::Completion.new

   loop.timer(c, 100.milliseconds) do |loop, completion, result|
     puts "fired: #{result.trigger}"
     nil # disarm; return Xev::Action::Rearm to run the same operation again
   end

   loop.run
   loop.close

.. list-table::
   :header-rows: 1
   :widths: 35 65

   * - Method
     - Purpose
   * - ``Loop.new(backend = :auto, entries = 256, thread_pool = ThreadPool.default, setup = UringSetup::None)``
     - Creates a loop on ``BackendKind::Auto``, ``IoUring`` or ``Epoll``. See
       `io_uring <io_uring.rst>`_ for *setup*.
   * - ``#run(mode = :until_done)``
     - ``NoWait`` processes ready work, ``Once`` waits for at least one
       completion, ``UntilDone`` runs until nothing is active or ``#stop`` is
       called.
   * - ``#stop``, ``#stopped?``
     - Stops ``#run`` after the current tick.
   * - ``#now``, ``#update_now``
     - Cached monotonic time used for timer deadlines.
   * - ``#close``, ``#closed?``
     - Stops pending operations without running their callbacks, waits until
       the kernel and the pool release their buffers, then releases the
       backend. Inside a callback it takes effect when ``#run`` returns.
       Afterwards ``#run`` and every operation raise ``RuntimeError``.

Operations
----------

Each operation takes a ``Completion`` and a block: ``noop``, ``read``,
``pread``, ``write``, ``pwrite``, ``recv``, ``send``, ``recvmsg``,
``sendmsg``, ``accept``, ``connect``, ``close``, ``shutdown``, ``poll``,
``readv``, ``writev``, ``socket``, ``bind``, ``listen``, ``futex_wait``,
``futex_wake``, ``timer``, ``timer_reset``, ``cancel``, and ``add`` to
resubmit a completion as is. File system operations are covered in
`Files <files.rst>`_.

``readv`` and ``writev`` take several buffers and fill or drain them in
order, at the current position or at *offset*. The buffer list is copied, but
the buffers themselves must stay alive until the callback runs.

.. code-block:: crystal

   loop.writev(c, fd, [header, body]) { |_, _, r| puts r.value; nil }

``socket`` yields a new non-blocking, close-on-exec descriptor in
``Result#value``; ``bind`` and ``listen`` set it up. ``futex_wait`` finishes
once another thread calls ``futex_wake`` on the same 32-bit word, or at once
with ``Errno::EAGAIN`` when the word no longer holds *expected*. Without
io_uring's futex opcodes (Linux 6.7), a wait occupies a thread of the pool
and cannot be canceled, so give it a *timeout*.

``close(c, fd)`` first stops the operations still waiting on *fd*: their
callbacks see ``Result#canceled?``, and the descriptor closes after them.
Operations already running on the thread pool cannot be interrupted and
finish on their own.

``delete(c)`` stops *c* without running its callback; *c* may stay active
until the kernel or the thread pool lets go of it, so reuse it once
``Completion#state`` is ``State::Dead``.

Every loop and watcher operation that takes a completion *c* also has an
overload without it: that one allocates the completion and returns it, so you
can still cancel or reuse it. Pass your own completions on hot paths to avoid
the allocation; ``timer_reset`` and ``cancel`` always take them.

.. code-block:: crystal

   c = loop.timer(1.second) { puts "tick"; Xev::Action::Rearm }
   loop.cancel(c, Xev::Completion.new) { }

``recvmsg`` and ``sendmsg`` take either one buffer (plus the destination
address for ``sendmsg``) or a pointer to your own ``LibC::Msghdr`` with
several buffers, an address and control messages. The ``msghdr`` must stay
valid until the callback runs; after ``recvmsg`` the kernel has updated its
lengths and ``msg_flags`` (for example ``MSG_TRUNC``).

Callbacks
---------

Every block receives ``(Loop, Completion, Result)`` and returns ``Action?``:

- ``nil`` or ``Action::Disarm``: the completion is done and may be reused.
- ``Action::Rearm``: the same operation is submitted again.

A ``Completion`` is a single in-flight operation. Reuse it only after its
callback has run; submitting an active completion raises ``ArgumentError``.
Buffers must stay untouched until the callback runs.

Results
-------

``Result`` holds the kernel's raw outcome:

.. list-table::
   :header-rows: 1
   :widths: 25 75

   * - Method
     - Returns
   * - ``#ok?``
     - Success, including an expired timer.
   * - ``#value``
     - Bytes transferred, accepted fd, or poll events; raises ``Xev::Error``
       on failure and ``IO::EOFError`` at end of file.
   * - ``#value?``
     - Value or ``nil``.
   * - ``#eof?``
     - A read returned 0 bytes into a non-empty buffer.
   * - ``#errno``, ``#error``
     - Failure as ``Errno`` or ``Xev::Error``.
   * - ``#canceled?``
     - The operation was canceled.
   * - ``#timed_out?``
     - The operation's *timeout* passed first (``Errno::ETIMEDOUT``).
   * - ``#buffer``
     - For operations on a ``BufferRing``: the filled part of the buffer the
       kernel picked.
   * - ``#trigger``
     - For timers: ``Expiration``, ``Cancel`` or ``Failure``.

``Completion#socket_address`` returns the peer address after ``accept``,
``connect``, ``recvmsg`` and ``sendmsg`` (a ``Socket::IPAddress`` or a
``Socket::UNIXAddress``); ``Completion#address`` returns it only when it is an
IP address. ``Completion#stat`` returns the ``Xev::Stat`` of a finished
``stat`` or ``fstat``.

Timeouts
--------

The I/O operations (``read``, ``write``, ``recv``, ``send``, ``accept``,
``connect``, ``poll``, and the rest) take an optional *timeout*. When it passes
first, the operation is canceled and the callback sees ``Result#timed_out?``.
The timeout starts again on every rearm.

.. code-block:: crystal

   loop.read(c, fd, buffer, timeout: 5.seconds) do |_, _, r|
     puts "idle client" if r.timed_out?
     nil
   end

io_uring links an ``IORING_OP_LINK_TIMEOUT`` to the operation; epoll keeps a
deadline heap next to its timers.

Timers
------

.. code-block:: crystal

   timer = Xev::Completion.new
   cancel = Xev::Completion.new
   loop.timer(timer, 5.seconds) { puts "late"; nil }
   loop.timer_reset(timer, cancel, 10.milliseconds) { puts "early"; nil }

``timer_reset`` moves an active timer, or starts it when idle, and raises
``ArgumentError`` for a completion running another operation. Keep *cancel*
alive until the timer fires. ``cancel(target, c)`` finishes *target* with
``TimerTrigger::Cancel`` (timers) or ``Result#canceled?`` (I/O).

Chains
------

``chain`` submits the operations its block starts as a chain: each starts
once the one before it succeeded. When one fails, or reads or writes fewer
bytes than its buffers hold, the rest finish with ``Errno::ECANCELED``.

.. code-block:: crystal

   loop.chain do
     loop.write(c1, fd, request) { nil }
     loop.read(c2, fd, response) { |_, _, r| puts r.value; nil }
     loop.close(c3, fd) { nil }
   end

io_uring links consecutive chained operations in the kernel
(``IOSQE_IO_LINK``), so they run without returning to the loop between
them; elsewhere the loop starts each one when the previous callback runs.
Hooks and multishot operations cannot be chained. ``cancel`` and ``delete``
stop a chained operation that has not started, along with the rest of its
chain. One the kernel already holds behind its predecessor cannot be reached
that way: its cancel fails with ``Errno::ENOENT``, and canceling the
operation that runs stops the rest instead. When the block raises, none of
its operations start.

A ``close`` in a chain leaves the operations chained before it alone.

Hooks
-----

``prepare`` runs its block before each tick waits for I/O and ``check`` after
it, while they return ``Action::Rearm``; neither keeps the loop alive.
``idle`` runs before each tick too, but keeps the loop running and stops it
from waiting, so return ``nil`` once the idle work is done. Remove a hook with
``Loop#delete``; ``cancel`` refuses hooks.

Backends
--------

- **io_uring**: every operation is a submission queue entry; timers use
  absolute monotonic timeouts. ``BackendKind::Auto`` uses io_uring only when
  the kernel supports every operation and fast poll.
- **epoll**: sockets, pipes and eventfds wait for readiness and then perform
  the syscall. A rearmed completion stays registered, so read loops cost one
  syscall per read. Timers use a pairing heap. Regular files run on the
  ``ThreadPool`` (see `Files <files.rst>`_).

``BackendKind#available?`` reports whether a backend works on this kernel;
``Loop.new(:io_uring)`` raises when it does not.

File descriptors created by watchers are non-blocking and close-on-exec.
