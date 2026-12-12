# xev

Callback-based event loop for Crystal on Linux, ported from
[libxev](https://github.com/mitchellh/libxev). Runs on io_uring and falls back
to epoll when io_uring is unavailable or disabled.

xev is a proactor: you submit an operation with a `Completion` and a block, and
the block runs when the operation has finished. `Loop#run` blocks the calling
thread until no work remains.

On top of the loop, xev offers three ways to use it from fibers:

- `Xev::Runner` runs a loop on its own thread; its operations suspend only
  the calling fiber. `runner.async { … }` returns an `Xev::Future`.
- `Xev::Stream` is a buffered `IO` over a runner and `Xev::Listener` a
  `Socket::Server`, so `gets`, `HTTP::Server`, `HTTP::Client` and
  `OpenSSL::SSL` work on them.
- Built with `-Devloop=xev`, Crystal's own event loop runs on xev: standard
  library sockets, files, `sleep` and `select` use io_uring or epoll without
  code changes.

## Compared with the standard library

Crystal's standard library has event loops of its own, io_uring included
(`-Devloop=io_uring`). As of Crystal 1.23, xev adds:

- **A public loop.** `Xev::Loop` is a callback API with run modes (`:once`,
  `:no_wait`), rearm, and prepare, check and idle hooks, to embed next to
  other loops or C libraries. `Crystal::EventLoop` is internal and serves
  fibers only.
- **A shared I/O thread.** `Xev::Runner` runs a loop on its own thread, which
  fibers of any execution context wait on; `Xev::RunnerPool` spreads fibers
  and listeners over one runner per core. The standard library runs one loop
  per scheduler.
- **Futures.** `runner.async` and `Xev.async` return an `Xev::Future` with
  `await(timeout)` and `cancel`, combined with `Future.all`, `Future.any`
  and `#then`. `runner.scope { |s| s.async { … } }` waits for every child
  fiber, and the first failure cancels the others' operations. The
  standard library has `Channel` and `WaitGroup`, which cancel nothing.
- **Cancel and time out one operation.** `runner.cancel(fiber)`,
  `Future#cancel`, `Loop#cancel` and `Loop#delete` stop a single operation,
  and most operations take `timeout:`, `poll`, `splice` and `sendfile`
  included; `runner.deadline(5.seconds) { … }` times out every operation a
  block waits on. The standard library cancels by closing the fd and times
  out only reads, writes and connects.
- **Files to sockets without copying.** `Stream#send_file(file, offset, size)`
  sends a file over a stream with sendfile(2).
- **Happy Eyeballs.** `Stream.connect(runner, host, port)` races IPv6 and
  IPv4 addresses (RFC 8305), so a broken address family costs 250 ms
  instead of a connect timeout. `TCPSocket.new` tries addresses one by one.
- **Zero-copy proxying.** `Stream#splice_to(other)` and
  `Stream.proxy(a, b)` move bytes between sockets with splice(2), never
  through user space.
- **Accept loops with graceful shutdown.** `Listener#serve(drain: 5.seconds)
  { |stream| … }` handles each connection in its own fiber and, once the
  listener closes, lets open connections finish before canceling them.
- **Passing sockets.** `Stream#send_fd` and `#receive_fd` hand file
  descriptors to another process over a Unix socket, and
  `Listener.activated` takes the sockets of systemd socket activation.
- **File system calls, blocking work and DNS off the thread.** `stat`,
  `fstat`, `fsync`, `rename`, `unlink`, `mkdir`, `link`, `symlink`,
  `getxattr`, `setxattr`, `fadvise` and `sync_file_range` run on io_uring or
  the loop's thread pool; `work` runs a blocking task on the pool and DNS runs
  `getaddrinfo` there. The standard library makes these calls on the
  scheduler's thread, which blocks it.
- **Watchers.** `Inotify` for file and directory changes, `Process` for child
  exits through a pidfd, `Signal` for signals as loop events, `Async` for
  cross-thread wake-ups, and `File` with ordered `WriteQueue` writes, batched
  into one `writev`, over any
  fd, ptys included.
- **io_uring features.** Multishot `accept` and `recv`, `BufferRing` with
  incremental and bundled receives, zero-copy `send` and `sendmsg`,
  `register_fd`, `register_buffers`, NAPI busy polling and batched waits.
- **Socket calls.** `recvmsg` and `sendmsg` with your own `Msghdr`, for
  several buffers and control messages such as `SCM_RIGHTS`; `splice` between
  any two fds and `tee` between pipes; `open` with openat2 `resolve:` limits; full Unix peer paths on `accept` and `recvmsg`.
- **The backend at runtime.** `:auto` falls back to epoll where io_uring is
  unavailable (seccomp, containers, old kernels), and `XEV_BACKEND` switches
  backends without a rebuild; io_uring works from Linux 5.11. The standard
  library picks its loop at compile time, needs Linux 5.19 (6.13
  recommended) for io_uring and stops when io_uring setup fails.

`-Devloop=xev` gives unchanged standard library code the runtime backend
choice and the epoll fallback. The rest needs xev's own API.

## Installation

Add the dependency to your `shard.yml`:

```yaml
dependencies:
  xev:
    github: shpeckman/xev
    version: ~> 1.2
```

Then run `shards install`. Requires Crystal >= 1.21 and Linux; io_uring needs
5.11+ (5.4+ for `Xev::Process`). On older kernels, or where io_uring is disabled,
the loop uses epoll.

## Usage

```crystal
require "xev"

loop = Xev::Loop.new
c = Xev::Completion.new

loop.timer(c, 100.milliseconds) do |loop, completion, result|
  puts "fired: #{result.trigger}"
  nil # disarm; return Xev::Action::Rearm to run the same operation again
end

loop.run
loop.close
```

With fibers:

```crystal
require "xev"
require "http/server"

runner = Xev::Runner.new
server = HTTP::Server.new { |context| context.response.print "hello" }
server.bind Xev::Listener.tcp(runner, "127.0.0.1", 8080)
server.listen
```

See `examples/` for a timer, a TCP echo server, futures, an HTTP server on
streams and the standard library on the xev event loop.

## Guides

The API reference is at <https://shpeckman.github.io/xev/>.

- [The loop](guides/loop.rst): operations, callbacks, results, timeouts,
  timers, hooks and backends
- [Watchers](guides/watchers.rst): TCP, UDP, Unix sockets, files, async,
  processes, signals, inotify, socket options and ordered writes
- [Files and blocking work](guides/files.rst): file system operations,
  `splice`, `sendfile`, the thread pool and DNS
- [io_uring features](guides/io_uring.rst): multishot, buffer rings,
  zero-copy send, registered files, setup flags and busy polling
- [Fibers](guides/fibers.rst): `Xev::Runner`, `Xev::RunnerPool`, futures and
  streams
- [The Crystal event loop](guides/event_loop.rst): `-Devloop=xev`
- [Benchmarks](guides/benchmarks.rst)

## Caveats

- Inside a raw `Thread.new`, use `Thread.sleep` rather than `sleep`: `sleep`
  needs a Crystal event loop that `Loop#run` does not drive.
- `-Devloop=xev` needs Crystal 1.22 or later; the rest of the shard works
  from 1.21.
- `Loop#close` and the watchers' `close` cancel the operations still
  waiting on the fd, but closing it any other way (`LibC.close`, an `IO`)
  does not finish them, as in libxev: the completion stays active and
  `run(:until_done)` never returns.
- Only Linux is supported. libxev's kqueue, IOCP and WASI backends and its C
  API are not ported. Its generic `Stream` (ptys and other fds) is
  `Xev::File`.

## License

MIT. Portions derived from libxev, Copyright (c) 2023 Mitchell Hashimoto.
