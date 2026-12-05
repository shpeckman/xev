# xev

Callback-based event loop for Crystal on Linux, ported from
[libxev](https://github.com/mitchellh/libxev). Runs on io_uring and falls back
to epoll when io_uring is unavailable or disabled.

xev is a proactor: you submit an operation with a `Completion` and a block, and
the block runs when the operation has finished. It does not use Crystal's fiber
scheduler or event loop; `Loop#run` blocks the calling thread until no work
remains.

## Installation

Add the dependency to your `shard.yml`:

```yaml
dependencies:
  xev:
    github: shpeckman/xev
    version: ~> 1.1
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

See `examples/` for a timer and a TCP echo server.

## Guides

- [The loop](guides/loop.rst): operations, callbacks, results, timeouts,
  timers, hooks and backends
- [Watchers](guides/watchers.rst): TCP, UDP, Unix sockets, files, async,
  processes, signals, inotify, socket options and ordered writes
- [Files and blocking work](guides/files.rst): file system operations,
  `splice`, `sendfile`, the thread pool and DNS
- [io_uring features](guides/io_uring.rst): multishot, buffer rings,
  zero-copy send, registered files and setup flags
- [Fibers](guides/fibers.rst): `Xev::Runner`
- [Benchmarks](guides/benchmarks.rst)

## Caveats

- Inside a raw `Thread.new`, use `Thread.sleep` rather than `sleep`: `sleep`
  needs a Crystal event loop that `Loop#run` does not drive.
- Closing an fd does not finish the operations waiting on it, as in libxev:
  epoll silently drops the registration and io_uring keeps the file open, so
  the completion stays active and `run(:until_done)` never returns. Cancel
  pending operations before closing their fd.
- Only Linux is supported. libxev's kqueue, IOCP and WASI backends and its C
  API are not ported.

## License

MIT. Portions derived from libxev, Copyright (c) 2023 Mitchell Hashimoto.
