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
    path: ~/.lib/crystal/xev
```

Then run `shards install`. Requires Crystal >= 1.21 and Linux 5.11+ for io_uring
(5.4+ for `Xev::Process`). Without io_uring the loop uses epoll.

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

### Loop

| Method | Purpose |
|---|---|
| `Loop.new(backend = :auto, entries = 256, thread_pool_size = 4)` | Creates a loop on `BackendKind::Auto`, `IoUring` or `Epoll`. |
| `#run(mode = :until_done)` | `NoWait` processes ready work, `Once` waits for at least one completion, `UntilDone` runs until nothing is active or `#stop` is called. |
| `#stop`, `#stopped?` | Stops `#run` after the current tick. |
| `#now`, `#update_now` | Cached monotonic time used for timer deadlines. |
| `#close` | Releases the backend. |

Operations, each taking a `Completion` and a block:
`noop`, `read`, `pread`, `write`, `pwrite`, `recv`, `send`, `recvmsg`,
`sendmsg`, `accept`, `connect`, `close`, `shutdown`, `poll`, `timer`,
`timer_reset`, `cancel`, and `add` to resubmit a completion as is.

### Callbacks

Every block receives `(Loop, Completion, Result)` and returns `Action?`:

- `nil` or `Action::Disarm` — the completion is done and may be reused.
- `Action::Rearm` — the same operation is submitted again.

A `Completion` is a single in-flight operation. Reuse it only after its
callback has run; submitting an active completion raises `ArgumentError`.
Buffers must stay untouched until the callback runs.

### Results

`Result` holds the kernel's raw outcome:

| Method | Returns |
|---|---|
| `#ok?` | Success, including an expired timer. |
| `#value` | Bytes transferred, accepted fd, or poll events; raises `Xev::Error` on failure and `IO::EOFError` at end of file. |
| `#value?` | Value or `nil`. |
| `#eof?` | A read returned 0 bytes into a non-empty buffer. |
| `#errno`, `#error` | Failure as `Errno` or `Xev::Error`. |
| `#canceled?` | The operation was canceled. |
| `#trigger` | For timers: `Expiration`, `Cancel` or `Failure`. |

`Completion#address` returns the peer address after `accept`, `connect`,
`recvmsg` and `sendmsg`.

### Timers

```crystal
timer = Xev::Completion.new
cancel = Xev::Completion.new
loop.timer(timer, 5.seconds) { puts "late"; nil }
loop.timer_reset(timer, cancel, 10.milliseconds) { puts "early"; nil }
```

`timer_reset` moves an active timer, or starts it when idle. Keep *cancel*
alive until the timer fires. `cancel(target, c)` finishes *target* with
`TimerTrigger::Cancel` (timers) or `Result#canceled?` (I/O).

### Watchers

| Type | Operations |
|---|---|
| `Xev::TCP` | `.new(address)`, `#bind`, `#listen`, `#local_address`, `#accept` (yields `TCP | Error`), `#connect`, `#read`, `#write`, `#shutdown`, `#close` |
| `Xev::UDP` | `.new(address)`, `#bind`, `#local_address`, `#read` (sender in `Completion#address`), `#write(…, address)`, `#close` |
| `Xev::File` | `.new(io)`, `.new(fd)`, `#read`, `#pread`, `#write`, `#pwrite`, `#close` |
| `Xev::Async` | `#notify` from any thread, `#wait` on the loop thread, `#close` |
| `Xev::Process` | `.new(pid)`, `#wait` (yields `::Process::Status | Error`), `#close` |

```crystal
server = Xev::TCP.new(Socket::IPAddress.new("127.0.0.1", 3131))
server.bind(Socket::IPAddress.new("127.0.0.1", 3131))
server.listen
server.accept(loop, Xev::Completion.new) do |loop, c, client|
  puts "client #{c.address}" if client.is_a?(Xev::TCP)
  Xev::Action::Rearm
end
```

See `examples/` for a timer and a TCP echo server.

## Backends

- **io_uring** — every operation is a submission queue entry; timers use
  absolute monotonic timeouts.
- **epoll** — sockets, pipes and eventfds wait for readiness and then perform
  the syscall. Timers use a pairing heap. Regular files cannot be polled, so
  their operations run on a `Fiber::ExecutionContext::Parallel` pool of
  *thread_pool_size* threads.

File descriptors created by watchers are non-blocking and close-on-exec.

## Caveats

- Crystal reaps children started with `::Process` through its SIGCHLD
  handler, which can race `Xev::Process#wait` and fail it with `ECHILD`. Watch
  processes spawned by other means, or ones whose status you do not also
  collect with `::Process#wait`.
- Inside a raw `Thread.new`, use `Thread.sleep` rather than `sleep`: `sleep`
  needs a Crystal event loop that `Loop#run` does not drive.
- Only Linux is supported. libxev's kqueue, IOCP and WASI backends and its C
  API are not ported.

## License

MIT. Portions derived from libxev, Copyright (c) 2023 Mitchell Hashimoto.
