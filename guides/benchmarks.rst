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

Baseline
--------

The median of three runs of each command, built with ``--release`` on an AMD
Ryzen 7 7700X (8 cores, 16 threads), Linux 7.3 and Crystal 1.23.0-dev, on an
otherwise idle machine. The commands are those above with the backend set to
``io_uring`` or ``epoll``; numbers from a different machine are not
comparable, so rerun the baseline on yours before comparing a change.

=================================  ===============  ===============
Benchmark                          io_uring         epoll
=================================  ===============  ===============
``million_timers`` dispatch        0.96 s           0.96 s
``ping_pongs`` round trips         144,806/s        92,318/s
``async_pummel`` callbacks         1,871,174/s      1,146,669/s
``async`` (4 threads)              234,566/s        222,758/s
``ping_udp`` round trips           322,663/s        166,865/s
``udp_pummel`` frames              333,414/s        282,183/s
``runner`` bare loop               461 ns/op        362 ns/op
``runner`` awaited alone           4,367 ns/op      5,162 ns/op
``runner`` from 8 fibers           703 ns/op        2,288 ns/op
=================================  ===============  ===============

``million_timers`` is bound by its schedule (one second for a million
timers), so a regression there shows as a larger ``init`` time or a
``behind schedule`` above a few milliseconds rather than as a longer
dispatch.
