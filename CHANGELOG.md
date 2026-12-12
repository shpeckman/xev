# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and the project uses
[Semantic Versioning](https://semver.org/).

## [Unreleased]

## [1.9.0] - 2026-12-12

### Added

- `Stream#splice_to` moves a stream's bytes into another with splice(2),
  without copying them to user space, until end of file, then half-closes
  the target socket. `Stream.proxy(a, b)` runs both directions at once and
  cancels one when the other fails.
- `Listener#serve(drain:) { |stream| }` runs a handler fiber per
  connection until the listener is closed, then gives open connections
  *drain* to finish before canceling their operations.

## [1.8.0] - 2026-12-12

### Added

- `Runner#scope` runs a block with a `Runner::Scope` whose `#async` starts
  child fibers. It returns once every child finished; the first exception
  cancels the runner operations of the block and of the other children,
  later ones included, and `#scope` raises it. `timeout:` bounds them all
  like `Runner#deadline`, and `Scope#cancel` stops them without raising.
- `Stream.connect(runner, host, port)` connects with Happy Eyeballs
  (RFC 8305): it alternates IPv6 and IPv4 addresses, starts the next
  attempt 250 ms after the previous one or as soon as it fails, keeps the
  first connection and cancels the others. It used to try the addresses
  one at a time, each up to `connect_timeout`.
- `Stream#send_fd` and `Stream#receive_fd` pass file descriptors over Unix
  stream sockets (`SCM_RIGHTS`); received ones are close-on-exec.
- `Listener.activated(runner)` returns listeners for the sockets systemd
  socket activation passes (`LISTEN_FDS`).

## [1.7.2] - 2026-12-12

### Fixed

- A loop dropped without `Loop#close` now gives back its epoll or io_uring
  fds and mappings once the GC collects it. A pending callback that
  captured the loop used to form a finalization cycle, which the GC never
  finalizes ("GC Warning: Finalization cycle involving …"), so each such
  loop leaked its fds. Unclosed `BufferRing`s leaked their mappings the
  same way.
- Under `-Devloop=xev`, a pipe or stream socket that the reading fiber
  refills itself is read directly again. Since 1.4.0 every read after a
  short one went through the event loop, which made a write followed by a
  read 1.7 to 2.3 times slower than the standard event loop; reads now
  learn per fd whether that guess pays off. 16-byte write + read: pipe
  1140 → 690 ns (epoll) and 1550 → 790 ns (io_uring), standard loop
  660 ns; Unix socket pair 1660 → 1080 ns and 1950 → 1030 ns, standard
  1090 ns. Round trips between two fibers keep their speed.

## [1.7.1] - 2026-12-12

### Fixed

- Under `-Devloop=xev`, `select` with a `timeout` no longer leaks memory
  while fibers stay busy: each fiber reuses its timeout instead of queuing
  a new one per `select` until the scheduler next runs the event loop.
  Two million selects held about 1 GB before and hold under 300 KB now,
  and a `select` that waits allocates 140 bytes instead of 532.
- On io_uring, a timer whose deadline already passed fires in about 0.4 µs
  instead of 12 µs. Under `-Devloop=xev` this speeds up `Fiber.yield`,
  `sleep` with a tiny span and `select` timeouts that are already due.

## [1.7.0] - 2026-12-12

### Added

- `Runner#deadline(span) { … }` times out every operation the calling fiber
  waits on once *span* passed, until the block returns; `Stream` raises
  `IO::TimeoutError`. Nested deadlines never outlast the outer one.
- `Stream#send_file(file, offset, size)` sends a file with sendfile(2),
  without copying it through user space.

### Changed

- `WriteQueue` sends the writes queued behind the one in flight as one
  `writev` (contiguous positions for `queue_pwrite`), and writes through a
  completion of its own instead of the one passed to each write.

## [1.6.0] - 2026-12-12

### Added

- `Loop#interval(c, period)` fires every *period* while its callback returns
  `Action::Rearm`, skipping ticks a busy loop missed.
- `Loop#batch_wait(count, wait)` makes each io_uring wait gather *count*
  completions or last *wait* (`min_wait_usec`, Linux 6.12).
- `BufferRing.new(…, incremental: true)` fills buffers part by part
  (`IOU_PBUF_RING_INC`, Linux 6.12), and `bundle: true` lets one `recv` fill
  several buffers into one contiguous slice (`IORING_RECVSEND_BUNDLE`, Linux
  6.10). Both modes serve one read at a time.

## [1.5.0] - 2026-12-12

### Added

- `Xev::RunnerPool` holds one `Runner` per core (or a given number);
  `#pick` hands them out in turn, and `Listener.tcp(pool, host, port)` opens
  one `SO_REUSEPORT` listener per runner on one port.
- `Loop#link`, `#symlink`, `#getxattr`, `#setxattr`, `#fadvise`,
  `#sync_file_range` and `#tee`, with their `Runner` forms; `Xev::File`
  gains `fadvise`, `sync_file_range`, `getxattr` and `setxattr`.
- `Loop#open` takes `resolve:` (`Xev::Resolve`) for openat2 path limits such
  as `Beneath`.
- `sendmsg` takes `zerocopy: true` (`IORING_OP_SENDMSG_ZC`, Linux 6.1).
- `Loop#busy_poll` turns on NAPI busy polling on io_uring (Linux 6.9).

### Changed

- io_uring loops use `IORING_SETUP_COOP_TASKRUN` unless `SqPoll` or
  `DeferTaskrun` is set, and register their ring fd with the thread that
  runs them, skipping a file lookup on each `io_uring_enter`.

- With `-Devloop=xev`, `getaddrinfo` (`Socket::Addrinfo.resolve`,
  `TCPSocket.new`, `HTTP::Client`) runs on the loop's thread pool: the
  other fibers of the calling context keep running during the lookup
  instead of waiting for the scheduler to detach from the blocked thread.

### Fixed

- `ThreadPool` threads are long-lived workers fed by a queue instead of a
  fiber per task. Under `-Devloop=xev`, a task started while the loop ran
  on a finishing fiber's stack could reuse that stack and crash.

## [1.4.0] - 2026-12-12

### Added

- `Future.all` waits for several futures and returns their values as an
  array, or as a tuple with each value's own type; `Future.any` returns the
  first value; `Future#then` maps a value. They need no fiber per future,
  and canceling the combined future cancels the futures it waits on.

### Changed

- `Loop#now` reads the clock at its first use in a tick instead of at
  every tick, so ticks without timers skip `clock_gettime`.
- With `-Devloop=xev`, closing an `IO` stops the operations other fibers
  wait on through the loop's per-fd operation table, so reads and writes no
  longer register in a hash. Pipe round trips through standard library `IO`
  got another 5% (epoll) to 6% (io_uring) faster: xev now beats Crystal's
  own event loop on pipes with io_uring and comes within 3% with epoll.

## [1.3.5] - 2026-12-12

### Changed

- With `-Devloop=xev`, a read that comes back short from a pipe or stream
  socket makes the next one wait in the loop instead of first trying a read
  that would fail, and on epoll a short TCP read or write marks the socket
  not ready, as Tokio does. Pipe round trips through standard library `IO`
  got 18% (epoll) to 25% (io_uring) faster and TCP 8–16%; xev now matches
  or beats Crystal's own event loop on TCP and comes within 2% on pipes
  with io_uring.

## [1.3.4] - 2026-12-12

### Added

- `Loop#chain` runs the operations started in its block one after another,
  canceling the rest when one fails or transfers less than its buffers hold;
  io_uring links them in the kernel.
- `Loop#readv` and `Loop#writev` (also on `Runner`, `File`, `TCP` and
  `UNIX`) read into and write from several buffers at once.
- `Loop#ftruncate`, `#fallocate`, `#socket`, `#bind`, `#listen`,
  `#futex_wait` and `#futex_wake`, with `Runner` counterparts; io_uring runs
  them natively where the kernel has the opcode.
- `Loop#read` takes `multishot: true` with a `BufferRing` (Linux 6.7).
- `bench/evloop.cr` measures pipe and TCP round trips through standard
  library `IO`, on xev with `-Devloop=xev` or on Crystal's event loop
  without it; `bench/compare.sh` includes it.

### Changed

- `Loop#close` and the watchers' `close` cancel the operations still waiting
  on the descriptor before closing it, instead of leaving them active
  forever.
- With `-Devloop=xev` on io_uring, writes first try one that completes at
  once (`RWF_NOWAIT`) and go through the ring only when it would block.
- A `Completion` takes 232 bytes, up from 216.

## [1.3.3] - 2026-12-12

### Added

- The README compares xev with the standard library event loop.

## [1.3.2] - 2026-12-12

### Changed

- No library changes: a spec helper became a module.

## [1.3.1] - 2026-12-12

### Changed

- `Runner` operations, `Stream` reads and writes and `Listener` accepts no
  longer allocate; they took 32 bytes per call. `Runner#resolve` and the
  watcher waits still allocate one closure.

### Fixed

- With `-Devloop=xev`, reads, writes and `sleep` no longer allocate 16 bytes
  per wait, matching Crystal's own event loop.

## [1.3.0] - 2026-12-12

### Added

- `Runner.new(spin:)` makes the runner's thread busy-wait briefly for the
  next operation instead of sleeping, cutting a lone fiber's overhead per
  operation from about 4 µs to about 1 µs on io_uring.
- `bench/runner.cr` takes the spin in microseconds as a fourth argument.
- `bench/compare.sh` compares the benchmarks of two checkouts and fails on a
  slowdown; CI runs it against `main`.

### Changed

- `Runner` operations reuse their completion, channel and callback, cutting
  allocation from about 400 bytes to 16 bytes per call and latency with
  many fibers by about a fifth.
- With `-Devloop=xev`, `select` timeouts reuse their timers, and a timeout
  the channel beats before the loop started its timer never reaches the
  kernel.

## [1.2.6] - 2026-12-12

### Changed

- Prepare, check and idle hooks no longer scan their whole list before each
  callback to see whether an earlier callback removed them.

## [1.2.5] - 2026-12-12

### Added

- The API reference is published at <https://shpeckman.github.io/xev/>.

### Changed

- `Runner` no longer allocates a batch of operations each time its loop
  wakes up to submit posted work.

## [1.2.4] - 2026-12-12

### Removed

- Editor session state under `.pi/` is no longer part of the repository.

## [1.2.3] - 2026-12-12

### Changed

- `Xev::VERSION` reads `shard.yml` inside the compiler; building no longer
  runs the `shards` program.

### Fixed

- `Runner#close` could write its wake-up to an eventfd the runner's thread
  had already closed, raising `eventfd write: Bad file descriptor` or
  writing into whatever file reused the descriptor. Operations posted while
  closing had the same race.

## [1.2.2] - 2026-12-12

### Fixed

- `Xev::VERSION` reported 1.2.0 in 1.2.1; it now comes from `shard.yml`.

## [1.2.1] - 2026-12-12

### Changed

- `Loop#run` no longer allocates an array on every iteration while idle,
  prepare or check hooks are registered.
- The TCP and UDP socket options are defined on `TCP` and `UDP` directly;
  the internal `TCPOptions` and `UDPOptions` modules are gone.
- `Loop#delete` reuses the completions it cancels with, and `Loop#stat` and
  `Loop#fstat` reuse the metadata buffer of a completion that ran a stat
  before, instead of allocating each time.

### Fixed

- A timer armed from a callback that ran after the loop waited in the
  kernel fired early, by as long as the wait took: the loop now refreshes
  `Loop#now` after each wait.

## [1.2.0] - 2026-12-06

### Added

- `Xev::EventLoop`, Crystal's event loop on xev, selected with
  `-Devloop=xev` (Crystal 1.22+): standard library sockets, files, pipes,
  `sleep` and `select` timeouts run on io_uring or epoll, with
  `XEV_BACKEND` to pick one. Works with `-Dpreview_mt` and execution
  contexts. Sockets stay registered with epoll between waits, and on
  io_uring file reads try `RWF_NOWAIT` before going through the ring.
- `Xev::Future`, with `Xev.async` and `Runner#async`: `await`,
  `await(timeout)`, `cancel` (cancels the runner operation the fiber waits
  on), `resolve` and `reject`.
- `Xev::Stream`, a buffered `IO` over a runner, for TCP, Unix sockets,
  pipes and files, with read and write timeouts; `Xev::Listener`, a
  `Socket::Server` accepting streams, for `HTTP::Server` and
  `OpenSSL::SSL::Server`. Socket and nonblocking pipe operations try the
  system call on the calling thread before going through the runner.

### Changed

- `ThreadPool` starts its execution context on first use.

### Fixed

- TLS over an `IO` other than `Socket` no longer raises `TypeCastError` on
  Crystal releases that enable kernel TLS by default.

## [1.1.1] - 2026-12-05

### Changed

- Restored the 1.0.2 hot-path speed lost in 1.1.0 (async4 back from ~220k
  to ~238k round trips/s on io_uring): `Result` is 16 bytes again so it is
  passed to callbacks in registers, the SQE helpers and the callback path
  are inlined, and rarely used features (timeouts, buffer rings, registered
  files, file system operations, hooks) moved off the common path.

## [1.1.0] - 2026-12-05

### Added

- Per-operation timeouts: I/O operations take `timeout:`, and
  `Result#timed_out?` reports one that passed (linked timeouts on io_uring, a
  deadline heap on epoll).
- `Xev::UNIX` watcher for stream, datagram and seqpacket Unix sockets;
  `Completion#socket_address` returns Unix peers too.
- Socket options on `TCP`, `UDP` and `UNIX`: `TCP_NODELAY`, keepalive,
  `SO_REUSEPORT`, buffer sizes, IPv6-only, broadcast and multicast groups,
  plus `#set_option` and `#get_option`.
- File system operations `open`, `stat`, `fstat`, `fsync`, `rename`,
  `unlink` and `mkdir`, with `Xev::Stat`.
- `splice` and `sendfile`.
- `Xev::Signal` and `Xev::Inotify` watchers.
- `Loop#work` runs blocking code on the thread pool; `Xev::DNS.resolve`
  resolves names with it.
- `prepare`, `check` and `idle` hooks.
- io_uring: multishot `accept` and `recv`, provided buffer rings
  (`Xev::BufferRing`), zero-copy `send`, registered files and buffers, and the
  `SQPOLL`, `SINGLE_ISSUER` and `DEFER_TASKRUN` setup flags (`UringSetup`).
  Each falls back to equivalent work on epoll and older kernels.
- `Xev::Runner`: the new operations, `recv_from`, `resolve`, `wait` on
  `Async`, `Process`, `Signal` and `Inotify` watchers, and `cancel(fiber)`.

### Changed

- `Completion` grew from 208 to 216 bytes to hold an operation's deadline.

## [1.0.2] - 2026-12-05

### Fixed

- `Xev::VERSION` reported `"1.0.0"` in the 1.0.1 release; it now matches
  `shard.yml`.

## [1.0.1] - 2026-12-05

### Added

- `bench/run.sh` runs the whole benchmark suite.

## [1.0.0] - 2026-11-14

First release: a Crystal port of [libxev](https://github.com/mitchellh/libxev)
for Linux.

### Added

- `Xev::Loop` with io_uring and epoll backends, selected at runtime;
  `BackendKind::Auto` falls back to epoll when io_uring is unavailable.
- Operations: timers with reset, cancel, delete, read/write, pread/pwrite,
  send/recv, sendmsg/recvmsg, accept, connect, shutdown, close, poll.
- Watchers: `TCP`, `UDP`, `File`, `Async`, `Process`, plus `WriteQueue` for
  ordered writes.
- Completion-free overloads that allocate and return the `Completion`.
- `Xev::Runner`: awaits loop operations from fibers.
- `Xev::ThreadPool` for regular files on epoll.
- `Xev::VERSION`.
- Benchmarks ported from libxev and a Runner benchmark.

[Unreleased]: https://github.com/shpeckman/xev/compare/v1.9.0...HEAD
[1.9.0]: https://github.com/shpeckman/xev/compare/v1.8.0...v1.9.0
[1.8.0]: https://github.com/shpeckman/xev/compare/v1.7.2...v1.8.0
[1.7.2]: https://github.com/shpeckman/xev/compare/v1.7.1...v1.7.2
[1.7.1]: https://github.com/shpeckman/xev/compare/v1.7.0...v1.7.1
[1.7.0]: https://github.com/shpeckman/xev/compare/v1.6.0...v1.7.0
[1.6.0]: https://github.com/shpeckman/xev/compare/v1.5.0...v1.6.0
[1.5.0]: https://github.com/shpeckman/xev/compare/v1.4.1...v1.5.0
[1.4.0]: https://github.com/shpeckman/xev/compare/v1.3.5...v1.4.0
[1.3.5]: https://github.com/shpeckman/xev/compare/v1.3.4...v1.3.5
[1.3.4]: https://github.com/shpeckman/xev/compare/v1.3.3...v1.3.4
[1.3.3]: https://github.com/shpeckman/xev/compare/v1.3.2...v1.3.3
[1.3.2]: https://github.com/shpeckman/xev/compare/v1.3.1...v1.3.2
[1.3.1]: https://github.com/shpeckman/xev/compare/v1.3.0...v1.3.1
[1.3.0]: https://github.com/shpeckman/xev/compare/v1.2.6...v1.3.0
[1.2.6]: https://github.com/shpeckman/xev/compare/v1.2.5...v1.2.6
[1.2.5]: https://github.com/shpeckman/xev/compare/v1.2.4...v1.2.5
[1.2.4]: https://github.com/shpeckman/xev/compare/v1.2.3...v1.2.4
[1.2.3]: https://github.com/shpeckman/xev/compare/v1.2.2...v1.2.3
[1.2.2]: https://github.com/shpeckman/xev/compare/v1.2.1...v1.2.2
[1.2.1]: https://github.com/shpeckman/xev/compare/v1.2.0...v1.2.1
[1.2.0]: https://github.com/shpeckman/xev/compare/v1.1.1...v1.2.0
[1.1.1]: https://github.com/shpeckman/xev/compare/v1.1.0...v1.1.1
[1.1.0]: https://github.com/shpeckman/xev/compare/v1.0.2...v1.1.0
[1.0.2]: https://github.com/shpeckman/xev/compare/v1.0.1...v1.0.2
[1.0.1]: https://github.com/shpeckman/xev/compare/v1.0.0...v1.0.1
[1.0.0]: https://github.com/shpeckman/xev/releases/tag/v1.0.0
