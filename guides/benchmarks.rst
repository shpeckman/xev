Benchmarks
==========

Ports of libxev's benchmarks live in ``bench/``; each takes the backend
(``auto``, ``io_uring`` or ``epoll``) and a count. ``sh bench/run.sh`` runs
them all.

.. code-block:: sh

   crystal run --release bench/million_timers.cr -- epoll 1000000
   crystal run --release bench/ping_pongs.cr -- io_uring 100000
   crystal run --release bench/async_pummel.cr -- auto 4 1000000
   crystal run --release bench/async.cr -- auto 4 1000000
   crystal run --release bench/ping_udp.cr -- auto 500000
   crystal run --release bench/udp_pummel.cr -- auto 1000000
   crystal run --release bench/runner.cr -- auto 200000 8

``async_pummel`` and ``async`` also take a thread count before the count.
``million_timers`` spreads its deadlines over *count* / 1000 milliseconds, as
libxev does, so its total is at least that long; its ``behind schedule`` line
shows how late the last timer fired.

``runner`` is not a libxev port: it times one always-ready operation on a bare
``Loop``, then through a ``Xev::Runner`` awaited from one fiber and from
*fibers* fibers at once, and prints the runner's overhead per operation.
Awaiting alone costs about one cross-thread round trip (several
microseconds); concurrent fibers share the wakeups, which brings the overhead
down to around a microsecond on io_uring.
