# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and the project uses
[Semantic Versioning](https://semver.org/).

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

[1.1.1]: https://github.com/shpeckman/xev/compare/v1.1.0...v1.1.1
[1.1.0]: https://github.com/shpeckman/xev/compare/v1.0.2...v1.1.0
[1.0.2]: https://github.com/shpeckman/xev/compare/v1.0.1...v1.0.2
[1.0.1]: https://github.com/shpeckman/xev/compare/v1.0.0...v1.0.1
[1.0.0]: https://github.com/shpeckman/xev/releases/tag/v1.0.0
