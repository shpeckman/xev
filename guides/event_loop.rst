The Crystal event loop
======================

Built with ``-Devloop=xev``, a program runs Crystal's own event loop on xev:
``IO::FileDescriptor``, ``File``, ``Socket``, ``sleep``, ``select``
timeouts and everything built on them (``HTTP::Server``,
``HTTP::Client``, ``OpenSSL::SSL::Socket``, ``Process``) use io_uring or
epoll through an ``Xev::Loop`` without code changes.

.. code-block:: crystal

   # app.cr
   require "xev"
   require "http/server"

   server = HTTP::Server.new { |context| context.response.print "hello" }
   server.bind_tcp("127.0.0.1", 8080)
   server.listen

.. code-block:: sh

   crystal build -Devloop=xev app.cr
   ./app                      # io_uring, or epoll where it is unavailable
   XEV_BACKEND=epoll ./app    # force a backend: io_uring or epoll

It needs Crystal 1.22 or later and works with ``-Dpreview_mt`` and
execution contexts. Without the flag, requiring ``xev`` leaves the standard
library's event loop in place.

How it works
------------

Each execution context gets its own ``Xev::EventLoop`` and ``Loop``. Fibers
on any of the context's threads push their operations onto a lock-free
queue; the thread that holds the event loop lock submits them, waits in the
kernel and resumes the fibers whose operations finished.

- Sockets and pipes try the system call first and wait in the loop only
  when it would block. After a read that came back short, which means the
  pipe or stream socket was drained, the next read waits in the loop
  without trying first.
- On epoll, a socket or pipe stays registered from its first wait until it
  is closed, as with the standard library. A TCP read or write that
  transfers less than asked marks the socket not ready until the next edge,
  as Tokio does, so the following operation waits without a failed try.
- On io_uring, file reads first try a read that returns at once when the
  data is in the page cache (``RWF_NOWAIT``), and writes one that returns at
  once when a pipe has room or the pages are cached; otherwise reads, writes and
  ``open`` run in the kernel without blocking a thread, and blocking file
  descriptors are waited on directly. On epoll they are plain system calls,
  as with the standard library.
- Closing an ``IO`` cancels the operations other fibers wait on; they raise
  ``IO::Error`` ("Closed stream").
- Timeouts (``read_timeout``, ``write_timeout``, connect and ``select``)
  are loop timers.
- Name lookups (``getaddrinfo``, behind ``Socket::Addrinfo``,
  ``TCPSocket.new`` and ``HTTP::Client``) run on the loop's thread pool, so
  the other fibers of the context keep running while one waits for DNS.

``Xev::Runner`` and ``Xev::Loop`` keep working alongside it.

Performance
-----------

One thread, loopback, Linux 7.3, against the standard library's event
loops (``-Devloop=epoll`` and ``-Devloop=io_uring``). File tests open, read
and close a 1 KB file:

======================  ============  ===============  ============  ==========
Test                    stdlib epoll  stdlib io_uring  xev io_uring  xev epoll
======================  ============  ===============  ============  ==========
TCP ping-pong           129k rt/s     125k rt/s        121k rt/s     119k rt/s
HTTP keep-alive         103k req/s    99k req/s        96k req/s     95k req/s
File on btrfs           237k/s        191k/s           206k/s        238k/s
File on tmpfs           231k/s        118k/s           99k/s         238k/s
======================  ============  ===============  ============  ==========

tmpfs does not support ``RWF_NOWAIT``, so on io_uring every read there goes
through the ring.

Limitations
-----------

- Linux only, like the rest of xev.
- On Crystal releases with kernel TLS enabled by default, the standard
  library's ``OpenSSL::BIO`` assumes its ``IO`` is a ``Socket`` when it
  starts kernel TLS. xev declines kernel TLS for other ``IO`` types (such as
  ``Xev::Stream``) so they keep user-space TLS.
