io_uring features
=================

These fall back to equivalent work on epoll or older kernels, so code that
uses them runs everywhere.

.. contents::
   :local:

Multishot
---------

``accept(…, multishot: true)`` (Linux 5.19),
``recv(…, ring, multishot: true)`` (Linux 6.0) and
``read(…, ring, multishot: true)`` (Linux 6.7, pipes and sockets) keep
producing results from one submission while the callback returns
``Action::Rearm``. Elsewhere the loop resubmits. Multishot operations take no
*timeout*.

Provided buffer rings
---------------------

``Xev::BufferRing.new(loop, count, size)`` gives the kernel *count* buffers (a
power of two) to pick from, so idle connections hold no buffer. ``read`` and
``recv`` take a ring instead of a buffer; ``Result#buffer`` is the data, and
the buffer goes back to the ring when the callback returns. An empty ring
fails the operation with ``Errno::ENOBUFS``. ``BufferRing#kernel?`` reports
whether the kernel or xev manages it.

Two modes make large buffers go further. Both serve one read at a time;
starting a second read on the ring raises ``ArgumentError``.

- ``incremental: true`` (``IOU_PBUF_RING_INC``, Linux 6.12): a read takes only
  the bytes it needs from a buffer and the next read continues in the rest,
  so small messages share one buffer. ``BufferRing#incremental?`` reports
  whether the kernel accepted the mode.
- ``bundle: true`` (``IORING_RECVSEND_BUNDLE``, Linux 6.10): one ``recv``
  fills several consecutive buffers, so a burst arrives in one callback.
  ``Result#buffer`` stays one contiguous slice, as the storage is mapped
  twice in a row; ``count * size`` must be a multiple of the page size.

Zero-copy send
--------------

``send(…, zerocopy: true)`` uses ``IORING_OP_SEND_ZC``, and
``sendmsg(…, zerocopy: true)`` ``IORING_OP_SENDMSG_ZC`` (Linux 6.1); the
callback runs once the kernel no longer reads the buffer. It pays off for
large buffers.

Registered files and buffers
----------------------------

``Loop#register_fd(fd)`` and ``Loop#register_buffers(buffers)`` save the
kernel a lookup per operation; later operations on the fd, or on memory inside
a registered buffer, use them on their own. ``close`` unregisters the fd. Both
return ``false`` on epoll.

Setup flags
-----------

``Loop.new(:io_uring, setup: :single_issuer)`` (or ``:defer_taskrun``,
``:sq_poll``) asks for ``IORING_SETUP_SINGLE_ISSUER``,
``IORING_SETUP_DEFER_TASKRUN`` or ``IORING_SETUP_SQPOLL``. Flags the kernel
refuses are dropped; ``Loop#uring_setup`` returns the ones in use. A
single-issuer loop must be run from one thread, which ``Xev::Runner`` does.

Without ``:sq_poll`` or ``:defer_taskrun``, loops use
``IORING_SETUP_COOP_TASKRUN`` (Linux 5.19), which spares the loop's thread an
interrupt per completion. Each loop also registers its ring fd with the thread
that runs it (Linux 5.18), saving a file lookup on every ``io_uring_enter``.

Interval timers
---------------

``Loop#interval(c, 1.second) { … Xev::Action::Rearm }`` fires every period
while the callback returns ``Rearm``. Ticks a busy loop missed are skipped, so
the timer keeps its phase. It runs on epoll too.

Batched waits
-------------

``Loop#batch_wait(16, 50.microseconds)`` makes each wait last until 16
completions arrived, or until 50 µs passed since the first
(``IORING_ENTER_EXT_ARG`` with ``min_wait_usec``, Linux 6.12). A busy loop then
runs its callbacks in fewer, larger batches, each completion waiting up to
that long. ``batch_wait(1, Time::Span.zero)`` turns it off; it returns
``false`` on epoll or older kernels.

Busy polling
------------

``Loop#busy_poll(50.microseconds)`` makes the loop poll the network devices
of its sockets for up to that long when it waits, instead of sleeping until
an interrupt (NAPI busy polling, Linux 6.9). It lowers receive latency at the
cost of CPU; ``prefer: true`` also keeps device interrupts off while polling,
and ``busy_poll(nil)`` turns it off. It returns ``false`` on epoll or older
kernels.
