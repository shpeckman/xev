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

``send(…, zerocopy: true)`` uses ``IORING_OP_SEND_ZC``; the callback runs once
the kernel no longer reads the buffer. It pays off for large buffers.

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
