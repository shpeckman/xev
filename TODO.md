# TODO

Gaps between xev and a general-purpose event loop shard.

## Crystal runtime integration

- [x] Implement the `Crystal::EventLoop` interface (selected with
      `-Devloop=`) so stdlib I/O (`TCPSocket`, `File`, `sleep`, `select`
      timeouts, `HTTP::Server`) runs on xev without API changes
- [x] `IO` subclass on top of `Xev::Runner` so `IO#gets`,
      `OpenSSL::SSL::Socket` and HTTP code work on xev
- [x] Futures: `Xev.async`, `Runner#async`

## Watchers and operations

- [x] Signal watcher (a signal handler and an eventfd per watcher rather
      than `signalfd`, which would need the signal blocked in every thread)
- [x] Unix domain sockets: `Xev::UNIX`, with Unix peers from
      `Completion#socket_address` and `Runner#recv_from`
- [x] Socket options: `TCP_NODELAY`, keepalive, `SO_REUSEPORT`, IPv6-only,
      UDP multicast
- [x] Per-operation timeouts (`IORING_OP_LINK_TIMEOUT` on io_uring, a
      deadline heap on epoll)
- [x] File system operations: open, stat, fsync, rename, unlink, mkdir
- [x] File system events (inotify)
- [x] Async DNS resolution
- [x] Idle, prepare and check hooks
- [x] `splice` and `sendfile`
- [x] `Xev::Runner`: `Async` and `Process` waits, and `cancel` for a single
      operation

## io_uring features

- [x] Multishot accept and recv
- [x] Provided buffer rings
- [x] Registered files and buffers
- [x] `IORING_SETUP_SQPOLL`, `IORING_SETUP_SINGLE_ISSUER` and
      `IORING_SETUP_DEFER_TASKRUN`
- [x] Zero-copy send

## Ecosystem and polish

- [x] TLS on top of xev (`OpenSSL::SSL` over `Xev::Stream`, or the
      standard library on `-Devloop=xev`)
- [x] Stream abstraction (`Xev::Stream`, `Xev::Listener`)
- [x] HTTP layer (the standard library's, over `Xev::Listener` or
      `-Devloop=xev`)
- [ ] Publish the API docs
- [x] More examples beyond the timer and the echo server
- [ ] Benchmark baseline: check in results, or track them in CI to catch
      regressions
