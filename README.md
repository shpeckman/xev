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
    version: ~> 1.0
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

### Loop

| Method                                                           | Purpose                                                                                                                                 |
|------------------------------------------------------------------|-----------------------------------------------------------------------------------------------------------------------------------------|
| `Loop.new(backend = :auto, entries = 256, thread_pool = ThreadPool.default)` | Creates a loop on `BackendKind::Auto`, `IoUring` or `Epoll`. |
| `#run(mode = :until_done)`                                       | `NoWait` processes ready work, `Once` waits for at least one completion, `UntilDone` runs until nothing is active or `#stop` is called. |
| `#stop`, `#stopped?`                                             | Stops `#run` after the current tick.                                                                                                    |
| `#now`, `#update_now`                                            | Cached monotonic time used for timer deadlines.                                                                                         |
| `#close`, `#closed?`                                             | Stops pending operations without running their callbacks, waits until the kernel and the pool release their buffers, then releases the backend. Inside a callback it takes effect when `#run` returns. Afterwards `#run` and every operation raise `RuntimeError`. |

Operations, each taking a `Completion` and a block:
`noop`, `read`, `pread`, `write`, `pwrite`, `recv`, `send`, `recvmsg`,
`sendmsg`, `accept`, `connect`, `close`, `shutdown`, `poll`, `timer`,
`timer_reset`, `cancel`, and `add` to resubmit a completion as is.
`delete(c)` stops *c* without running its callback; *c* may stay active
until the kernel or the thread pool lets go of it, so reuse it once
`Completion#state` is `State::Dead`.

Every loop and watcher operation that takes a completion *c* also has an
overload without it: that one allocates the completion and returns it, so
you can still cancel or reuse it. Pass your own completions on hot paths to
avoid the allocation; `timer_reset` and `cancel` always take them.

```crystal
c = loop.timer(1.second) { puts "tick"; Xev::Action::Rearm }
loop.cancel(c, Xev::Completion.new) { }
```

`recvmsg` and `sendmsg` take either one buffer (plus the destination address
for `sendmsg`) or a pointer to your own `LibC::Msghdr` with several buffers,
an address and control messages. The `msghdr` must stay valid until the
callback runs; after `recvmsg` the kernel has updated its lengths and
`msg_flags` (for example `MSG_TRUNC`).

### Callbacks

Every block receives `(Loop, Completion, Result)` and returns `Action?`:

- `nil` or `Action::Disarm` — the completion is done and may be reused.
- `Action::Rearm` — the same operation is submitted again.

A `Completion` is a single in-flight operation. Reuse it only after its
callback has run; submitting an active completion raises `ArgumentError`.
Buffers must stay untouched until the callback runs.

### Results

`Result` holds the kernel's raw outcome:

| Method             | Returns                                                                                                           |
|--------------------|-------------------------------------------------------------------------------------------------------------------|
| `#ok?`             | Success, including an expired timer.                                                                              |
| `#value`           | Bytes transferred, accepted fd, or poll events; raises `Xev::Error` on failure and `IO::EOFError` at end of file. |
| `#value?`          | Value or `nil`.                                                                                                   |
| `#eof?`            | A read returned 0 bytes into a non-empty buffer.                                                                  |
| `#errno`, `#error` | Failure as `Errno` or `Xev::Error`.                                                                               |
| `#canceled?`       | The operation was canceled.                                                                                       |
| `#timed_out?`      | The operation's *timeout* passed first (`Errno::ETIMEDOUT`).                                                      |
| `#buffer`          | For operations on a `BufferRing`: the filled part of the buffer the kernel picked.                                |
| `#trigger`         | For timers: `Expiration`, `Cancel` or `Failure`.                                                                  |

`Completion#socket_address` returns the peer address after `accept`,
`connect`, `recvmsg` and `sendmsg` (a `Socket::IPAddress` or a
`Socket::UNIXAddress`); `Completion#address` returns it only when it is an IP
address. `Completion#stat` returns the `Xev::Stat` of a finished `stat` or
`fstat`.

### Timeouts

The I/O operations (`read`, `write`, `recv`, `send`, `accept`, `connect`,
`poll`, and the rest) take an optional *timeout*. When it passes first, the
operation is canceled and the callback sees `Result#timed_out?`. The timeout
starts again on every rearm.

```crystal
loop.read(c, fd, buffer, timeout: 5.seconds) do |_, _, r|
  puts "idle client" if r.timed_out?
  nil
end
```

io_uring links an `IORING_OP_LINK_TIMEOUT` to the operation; epoll keeps a
deadline heap next to its timers.

### Timers

```crystal
timer = Xev::Completion.new
cancel = Xev::Completion.new
loop.timer(timer, 5.seconds) { puts "late"; nil }
loop.timer_reset(timer, cancel, 10.milliseconds) { puts "early"; nil }
```

`timer_reset` moves an active timer, or starts it when idle, and raises
`ArgumentError` for a completion running another operation. Keep *cancel*
alive until the timer fires. `cancel(target, c)` finishes *target* with
`TimerTrigger::Cancel` (timers) or `Result#canceled?` (I/O).

### Watchers

| Type           | Operations                                                                                                                                    |
|----------------|-----------------------------------------------------------------------------------------------------------------------------------------------|
| `Xev::TCP`     | `.new(address)`, `#bind`, `#listen`, `#local_address`, `#accept` (yields `TCP | Error`; optional *multishot*), `#connect`, `#read` and `#write` (optional recv/send *flags*), `#queue_write`, `#poll`, `#shutdown`, `#close` |
| `Xev::UDP`     | `.new(address)`, `#bind`, `#local_address`, `#read` (sender in `Completion#address`), `#write(…, address)`, `#close`                          |
| `Xev::UNIX`    | `.new(type = :stream)`, `.pair`, `#bind(path)`, `#listen`, `#local_address`, `#accept`, `#connect(path)`, `#read`, `#write`, `#recv_from` and `#send_to(…, path)` for datagrams, `#queue_write`, `#close` |
| `Xev::File`    | `.new(io)`, `.new(fd)`, `#read`, `#pread`, `#write`, `#pwrite`, `#queue_write`, `#queue_pwrite`, `#poll`, `#close` |
| `Xev::Async`   | `#notify` from any thread, `#wait` on the loop thread, `#close`                                                                               |
| `Xev::Process` | `.new(process)`, `.new(pid)`, `#wait` (yields `::Process::Status | Error`), `#close`                                                          |
| `Xev::Signal`  | `.new(signal)`, `#wait` (yields the number of deliveries since the last wait, or `Error`), `#close`                                           |
| `Xev::Inotify` | `.new`, `#add(path, events)` (returns the watch descriptor), `#remove(wd)`, `#wait` (yields `Array(Inotify::Event) | Error`), `#close`        |

```crystal
server = Xev::TCP.new(Socket::IPAddress.new("127.0.0.1", 3131))
server.bind(Socket::IPAddress.new("127.0.0.1", 3131))
server.listen
server.accept(loop) do |loop, c, client|
  puts "client #{c.address}" if client.is_a?(Xev::TCP)
  Xev::Action::Rearm
end
```

See `examples/` for a timer and a TCP echo server.

`Xev::Signal` installs its own handler, which writes to an eventfd per
watcher, so signals reach the loop even while `Loop#run` blocks the thread.
Several watchers may watch one signal; the previous handler comes back when
the last one closes. `SIGCHLD`, `SIGSEGV`, `SIGBUS`, `SIGKILL` and `SIGSTOP`
belong to Crystal's runtime or the kernel and raise `ArgumentError`.

#### Socket options

`TCP`, `UDP` and `UNIX` have `#set_option` and `#get_option` for any integer
option, and setters for the common ones:

| Watchers            | Options                                                                                                                  |
|---------------------|--------------------------------------------------------------------------------------------------------------------------|
| all                 | `reuse_port=`, `send_buffer_size=`, `recv_buffer_size=`, `ipv6_only=` (IPv6 sockets)                                     |
| `TCP`               | `tcp_nodelay=`, `keepalive=`, `keepalive(idle, interval, count)`                                                         |
| `UDP`               | `broadcast=`, `join_group(group, interface)`, `leave_group`, `multicast_interface=`, `multicast_loopback=`, `multicast_hops=` |

Interfaces are an index or a name such as `"eth0"`. The flags and buffer
sizes have getters too (`tcp_nodelay?`, `send_buffer_size`, and so on).

### File system

`open`, `stat`, `fstat`, `fsync`, `rename`, `unlink` and `mkdir` take paths
relative to the working directory, or to the directory fd *dir*.
`open` yields the new fd in `Result#value`; `stat` and `fstat` leave the
result in `Completion#stat`.

```crystal
loop.stat(c, "config.yml") do |_, c, r|
  if stat = c.stat
    puts stat.size, stat.modification_time
  else
    puts r.errno
  end
  nil
end
```

`splice(c, fd_in, fd_out, length)` moves data between fds where one end is a
pipe; `sendfile(c, socket, file, length)` sends part of a file. Both take
optional offsets and return the bytes moved.

io_uring runs these natively when the kernel has the opcode; otherwise, and
on epoll, they run on the thread pool.

### Hooks

`prepare` runs its block before each tick waits for I/O and `check` after
it, while they return `Action::Rearm`; neither keeps the loop alive. `idle`
runs before each tick too, but keeps the loop running and stops it from
waiting, so return `nil` once the idle work is done. Remove a hook with
`Loop#delete`; `cancel` refuses hooks.

### io_uring features

These fall back to equivalent work on epoll or older kernels, so code that
uses them runs everywhere.

- **Multishot** — `accept(…, multishot: true)` (Linux 5.19) and
  `recv(…, ring, multishot: true)` (Linux 6.0) keep producing results from
  one submission while the callback returns `Action::Rearm`. Elsewhere the
  loop resubmits. Multishot operations take no *timeout*.
- **Provided buffer rings** — `Xev::BufferRing.new(loop, count, size)` gives
  the kernel *count* buffers (a power of two) to pick from, so idle
  connections hold no buffer. `read` and `recv` take a ring instead of a
  buffer; `Result#buffer` is the data, and the buffer goes back to the ring
  when the callback returns. An empty ring fails the operation with
  `Errno::ENOBUFS`. `BufferRing#kernel?` reports whether the kernel or xev
  manages it.
- **Zero-copy send** — `send(…, zerocopy: true)` uses `IORING_OP_SEND_ZC`;
  the callback runs once the kernel no longer reads the buffer. It pays off
  for large buffers.
- **Registered files and buffers** — `Loop#register_fd(fd)` and
  `Loop#register_buffers(buffers)` save the kernel a lookup per operation;
  later operations on the fd, or on memory inside a registered buffer, use
  them on their own. `close` unregisters the fd. Both return `false` on
  epoll.
- **Setup flags** — `Loop.new(:io_uring, setup: :single_issuer)` (or
  `:defer_taskrun`, `:sq_poll`) asks for `IORING_SETUP_SINGLE_ISSUER`,
  `IORING_SETUP_DEFER_TASKRUN` or `IORING_SETUP_SQPOLL`. Flags the kernel
  refuses are dropped; `Loop#uring_setup` returns the ones in use. A
  single-issuer loop must be run from one thread, which `Xev::Runner` does.

### Ordered writes

`#write` performs one write, which may be short, and several writes in flight
on one fd have no order. `queue_write` (and `File#queue_pwrite`) appends to a
`WriteQueue` instead: one write runs at a time, short writes resubmit the
rest of the buffer, and each callback runs once its whole buffer was written,
in submission order, with `Result#value` returning the buffer size.

```crystal
queue = Xev::WriteQueue.new
tcp.queue_write(loop, queue, header) { }
tcp.queue_write(loop, queue, body) { |_, _, r| puts r.value }
```

Use one `WriteQueue` per fd. `#size` and `#empty?` report writes not yet
finished.

`Xev::Process.new(process)` takes the status from `::Process#wait`, so it
is reliable even though Crystal's runtime reaps every child itself; do not
call `#wait` on that `::Process` yourself. `.new(pid)` reads the status of a
zombie without reaping it, and its wait ends with `Errno::ECHILD` when the
runtime reaped the child first.

### Fibers

`Xev::Runner` runs a loop on its own thread (an `Isolated` execution
context). Its operations take an fd instead of a completion, suspend the
calling fiber until they finish and return the `Result`; any number of
fibers may share one runner.

```crystal
runner = Xev::Runner.new
spawn do
  runner.timer(10.milliseconds)
  runner.write(writer.fd, "ping".to_slice)
end
buffer = Bytes.new(4)
runner.read(reader.fd, buffer).value # => 4
runner.close
```

Operations: `read`, `pread`, `write`, `pwrite`, `recv`, `send`, `recvmsg`
(returns `{Result, Socket::IPAddress?}`), `recv_from` (returns
`{Result, Socket::Address?}`, Unix addresses included), `sendmsg`, `accept`,
`connect`, `close(fd)`, `shutdown`, `poll`, `timer`, `splice`, `sendfile`,
`open`, `stat` and `fstat` (return `{Result, Stat?}`), `fsync`, `rename`,
`unlink`, `mkdir`, `work { … }` and `resolve(host)`. I/O operations take
the same *timeout* as on a loop. `#wait` waits on an `Async`, `Process`,
`Signal` or `Inotify` watcher and returns what its callback would yield,
raising `Xev::Error` on failure.

`#cancel(fiber)` cancels the operation *fiber* waits on; the fiber receives
a canceled result, or `Xev::Error` from `#wait`. `#close` cancels pending
operations the same way and stops the thread; later operations raise
`RuntimeError`. Buffers stay borrowed until the call returns.

### Thread pool

On the epoll backend, regular files cannot be polled, so their operations run
on a `ThreadPool`, as do file system operations the kernel has no io_uring
opcode for. Loops share `ThreadPool.default` (4 threads) unless given their
own:

```crystal
pool = Xev::ThreadPool.new(8)
loop = Xev::Loop.new(:epoll, thread_pool: pool)
```

Threads start on first use and stay parked for the life of the process.
`Loop#close` waits for file operations still running on the pool.

`Loop#work(c, -> { … })` runs any blocking code on the pool; the proc
returns an `Int32` that the callback reads from `Result#value`.
`Xev::DNS.resolve(loop, c, host, service)` resolves a name that way and
yields `Array(Socket::Addrinfo)`, or the exception the lookup raised.

## Backends

- **io_uring** — every operation is a submission queue entry; timers use
  absolute monotonic timeouts. `BackendKind::Auto` uses io_uring only when the
  kernel supports every operation and fast poll.
- **epoll** — sockets, pipes and eventfds wait for readiness and then perform
  the syscall. A rearmed completion stays registered, so read loops cost one
  syscall per read. Timers use a pairing heap. Regular files run on the
  `ThreadPool`.

`BackendKind#available?` reports whether a backend works on this kernel;
`Loop.new(:io_uring)` raises when it does not.

File descriptors created by watchers are non-blocking and close-on-exec.

## Benchmarks

Ports of libxev's benchmarks live in `bench/`; each takes the backend
(`auto`, `io_uring` or `epoll`) and a count:

```sh
crystal run --release bench/million_timers.cr -- epoll 1000000
crystal run --release bench/ping_pongs.cr -- io_uring 100000
crystal run --release bench/async_pummel.cr -- auto 4 1000000
crystal run --release bench/async.cr -- auto 4 1000000
crystal run --release bench/ping_udp.cr -- auto 500000
crystal run --release bench/udp_pummel.cr -- auto 1000000
crystal run --release bench/runner.cr -- auto 200000 8
```

`async_pummel` and `async` also take a thread count before the count.
`million_timers` spreads its deadlines over *count* / 1000 milliseconds, as
libxev does, so its total is at least that long; its `behind schedule` line
shows how late the last timer fired.

`runner` is not a libxev port: it times one always-ready operation on a bare
`Loop`, then through a `Xev::Runner` awaited from one fiber and from
*fibers* fibers at once, and prints the runner's overhead per operation.
Awaiting alone costs about one cross-thread round trip (several
microseconds); concurrent fibers share the wakeups, which brings the
overhead down to around a microsecond on io_uring.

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
