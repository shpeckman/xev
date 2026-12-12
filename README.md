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
  zero-copy send, registered files and setup flags
- [Fibers](guides/fibers.rst): `Xev::Runner`, futures and streams
- [The Crystal event loop](guides/event_loop.rst): `-Devloop=xev`
- [Benchmarks](guides/benchmarks.rst)

## Caveats

- Inside a raw `Thread.new`, use `Thread.sleep` rather than `sleep`: `sleep`
  needs a Crystal event loop that `Loop#run` does not drive.
- `-Devloop=xev` needs Crystal 1.22 or later; the rest of the shard works
  from 1.21.
- Closing an fd does not finish the operations waiting on it, as in libxev:
  epoll silently drops the registration and io_uring keeps the file open, so
  the completion stays active and `run(:until_done)` never returns. Cancel
  pending operations before closing their fd.
- Only Linux is supported. libxev's kqueue, IOCP and WASI backends and its C
  API are not ported. Its generic `Stream` (ptys and other fds) is
  `Xev::File`.

## License

MIT. Portions derived from libxev, Copyright (c) 2023 Mitchell Hashimoto.
