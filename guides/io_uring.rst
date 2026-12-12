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

Busy polling
------------

``Loop#busy_poll(50.microseconds)`` makes the loop poll the network devices
of its sockets for up to that long when it waits, instead of sleeping until
an interrupt (NAPI busy polling, Linux 6.9). It lowers receive latency at the
cost of CPU; ``prefer: true`` also keeps device interrupts off while polling,
and ``busy_poll(nil)`` turns it off. It returns ``false`` on epoll or older
kernels.
