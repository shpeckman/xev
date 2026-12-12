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
   crystal run --release bench/runner.cr -- auto 200000 8 0
   crystal build --release -Devloop=xev bench/evloop.cr -o evloop
   XEV_BACKEND=epoll ./evloop 100000

``async_pummel`` and ``async`` also take a thread count before the count.
``million_timers`` spreads its deadlines over *count* / 1000 milliseconds, as
libxev does, so its total is at least that long; its ``behind schedule`` line
shows how late the last timer fired.

``runner`` is not a libxev port: it times one always-ready operation on a bare
``Loop``, then through a ``Xev::Runner`` awaited from one fiber and from
*fibers* fibers at once, and prints the runner's overhead per operation.
Awaiting alone costs about one cross-thread round trip (several
microseconds); concurrent fibers share the wakeups, which brings the overhead
down to well under a microsecond on io_uring. The last argument is the
runner's *spin* in microseconds: spinning saves the runner thread's wakeup,
which helps a fiber awaiting alone and costs some throughput with many.

``evloop`` is not a libxev port either: it bounces a byte between two fibers
over a pipe pair and over a loopback TCP connection through standard library
``IO``. Built with ``-Devloop=xev`` it runs on xev, with the backend taken
from ``XEV_BACKEND``; built without the flag it measures Crystal's own event
loop for comparison.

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
``runner`` bare loop               461 ns/op        355 ns/op
``runner`` awaited alone           4,120 ns/op      4,837 ns/op
``runner`` from 8 fibers           606 ns/op        2,127 ns/op
``runner`` alone, 5 µs spin        1,167 ns/op      2,014 ns/op
``runner`` 8 fibers, 5 µs spin     813 ns/op        2,096 ns/op
``evloop`` pipe round trips        350,000/s        330,000/s
``evloop`` TCP round trips         133,000/s        138,000/s
=================================  ===============  ===============

Built without ``-Devloop=xev``, ``evloop`` gives Crystal's own epoll event
loop 357,000 pipe and 130,000 TCP round trips per second on the same
machine.

``million_timers`` is bound by its schedule (one second for a million
timers), so a regression there shows as a larger ``init`` time or a
``behind schedule`` above a few milliseconds rather than as a longer
dispatch.

Regression check
----------------

``bench/compare.sh BASE HEAD [RUNS]`` builds the benchmarks of two checkouts,
runs them alternately on both backends and compares the medians, so both
checkouts see the same machine load and absolute numbers do not matter. It
prints a Markdown table and exits with 1 when a metric got slower by more than
``XEV_BENCH_THRESHOLD`` percent (20 by default); ``XEV_BENCH_BACKENDS`` picks
the backends. ``million_timers`` and ``udp_pummel`` are left out, being
bound by their schedule and by kernel drops; ``evloop`` is built with
``-Devloop=xev``.

.. code-block:: sh

   git worktree add /tmp/xev-main main
   bench/compare.sh /tmp/xev-main . 5

The ``Benchmarks`` workflow runs it for pull requests and pushes to ``dev``
against ``main`` (or the pull request's base), and on demand against any
ref; the table lands in the run's summary.
