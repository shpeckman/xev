# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and the project uses
[Semantic Versioning](https://semver.org/).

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

[1.0.0]: https://github.com/shpeckman/xev/releases/tag/v1.0.0
