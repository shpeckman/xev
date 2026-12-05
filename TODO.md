# TODO

Gaps between xev and a general-purpose event loop shard.

## Crystal runtime integration

- [ ] Implement the `Crystal::EventLoop` interface (selected with
      `-Devloop=`) so stdlib I/O (`TCPSocket`, `File`, `sleep`, `select`
      timeouts, `HTTP::Server`) runs on xev without API changes
- [ ] `IO` subclass on top of `Xev::Runner` so `IO#gets`,
      `OpenSSL::SSL::Socket` and HTTP code work on xev in the meantime

## Watchers and operations

- [ ] Signal watcher (`signalfd`)
- [ ] Unix domain sockets: accept `Socket::UNIXAddress` in the socket
      watchers, and return it from `Completion#address` and `Runner#recvmsg`
- [ ] Socket options: `TCP_NODELAY`, keepalive, `SO_REUSEPORT`, IPv6-only,
      UDP multicast
- [ ] Per-operation timeouts (`IORING_OP_LINK_TIMEOUT` on io_uring, a
      timer plus cancel on epoll)
- [ ] File system operations: open, stat, fsync, rename, unlink, mkdir
- [ ] File system events (inotify)
- [ ] Async DNS resolution
- [ ] Idle, prepare and check hooks
- [ ] `splice` and `sendfile`
- [ ] `Xev::Runner`: `Async` and `Process` waits, and `cancel` for a single
      operation

## io_uring features

- [ ] Multishot accept and recv
- [ ] Provided buffer rings
- [ ] Registered files and buffers
- [ ] `IORING_SETUP_SQPOLL`, `IORING_SETUP_SINGLE_ISSUER` and
      `IORING_SETUP_DEFER_TASKRUN`
- [ ] Zero-copy send

## Ecosystem and polish

- [ ] TLS on top of xev
- [ ] Stream abstraction
- [ ] HTTP layer
- [ ] Publish the API docs
- [ ] More examples beyond the timer and the echo server
- [ ] Benchmark baseline: check in results, or track them in CI to catch
      regressions
