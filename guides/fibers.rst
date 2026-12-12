Fibers
======

``Xev::Runner`` runs a loop on its own thread (an ``Isolated`` execution
context). Its operations take an fd instead of a completion, suspend the
calling fiber until they finish and return the ``Result``; any number of
fibers may share one runner.

.. code-block:: crystal

   runner = Xev::Runner.new
   spawn do
     runner.timer(10.milliseconds)
     runner.write(writer.fd, "ping".to_slice)
   end
   buffer = Bytes.new(4)
   runner.read(reader.fd, buffer).value # => 4
   runner.close

Operations
----------

``read``, ``pread``, ``write``, ``pwrite``, ``recv``, ``send``, ``recvmsg``
(returns ``{Result, Socket::IPAddress?}``), ``recv_from`` (returns
``{Result, Socket::Address?}``, Unix addresses included), ``sendmsg``,
``accept``, ``connect``, ``close(fd)``, ``shutdown``, ``poll``, ``timer``,
``splice``, ``sendfile``, ``open``, ``stat`` and ``fstat`` (return
``{Result, Stat?}``), ``fsync``, ``rename``, ``unlink``, ``mkdir``,
``work { … }`` and ``resolve(host)``. I/O operations take the same *timeout*
as on a loop.

``#wait`` waits on an ``Async``, ``Process``, ``Signal`` or ``Inotify``
watcher and returns what its callback would yield, raising ``Xev::Error`` on
failure.

Latency
-------

Each operation crosses to the runner's thread and back, so a fiber awaiting
operations one after another pays two thread wakeups per call. With
``Runner.new(spin: 5.microseconds)`` the runner's thread busy-waits that long
for the next operation after one finishes, instead of sleeping in the
kernel: on io_uring a lone fiber's overhead drops from about 4 µs to about
1 µs per operation. Spinning burns CPU on the runner's thread and lowers
throughput when many fibers share the runner, so it is off by default.

Cancellation and shutdown
-------------------------

``#cancel(fiber)`` cancels the operation *fiber* waits on; the fiber receives
a canceled result, or ``Xev::Error`` from ``#wait``. ``#close`` cancels
pending operations the same way and stops the thread; later operations raise
``RuntimeError``. Buffers stay borrowed until the call returns.

``#deadline(span) { … }`` bounds a whole block: once *span* passed, the
operation the calling fiber waits on, and every later one inside the block,
ends with a timed-out result, so ``Stream`` raises ``IO::TimeoutError``. It
returns the block's value. Other fibers and thread-pool work are not
affected; a nested deadline never outlasts the outer one.

.. code-block:: crystal

   runner.deadline(5.seconds) do
     request = stream.gets
     stream.puts handle(request)
   end

Scopes
------

``#scope { |s| … }`` waits for every fiber the block starts with
``s.async``, which returns a future as ``runner.async`` does. The first
exception from the block or a child cancels the runner operations of all of
them, later ones included, and ``#scope`` raises it once the children
finished; ``timeout:`` times them out like ``#deadline``. ``s.cancel`` stops
them without raising.

.. code-block:: crystal

   page = runner.scope(timeout: 2.seconds) do |s|
     user = s.async { fetch_user(stream_a) }
     posts = s.async { fetch_posts(stream_b) }
     render(user.await, posts.await)
   end

Only operations on the runner are canceled: a child blocked in a ``Channel``
or ``sleep`` keeps the scope waiting until it returns.

Futures
-------

``runner.async { … }`` runs a block in a new fiber and returns an
``Xev::Future``; ``#await`` waits for its value or raises its exception, and
any number of fibers may await one future. ``#cancel`` cancels the runner
operation the fiber waits on at the time, which then returns a canceled
result.

.. code-block:: crystal

   runner = Xev::Runner.new
   page = runner.async { runner.read(fd, buffer).value }
   pause = runner.async { runner.timer(1.second) }
   page.await          # => bytes read
   pause.cancel        # => true
   pause.await.trigger # => Xev::TimerTrigger::Cancel

``Xev.async`` does the same without a runner. ``#await(timeout)`` raises
``Xev::Future::TimeoutError`` when the future is not complete in time, and
``Future.new`` with ``#resolve`` and ``#reject`` makes one to complete by
hand.

Combinators wait on several futures without a fiber each:

.. code-block:: crystal

   a = runner.async { runner.read(fd_a, buffer_a).value }
   b = runner.async { runner.read(fd_b, buffer_b).value }
   tick = runner.async { runner.timer(10.milliseconds).trigger }
   Xev::Future.all([a, b]).await       # => [bytes_a, bytes_b]
   Xev::Future.all(a, tick).await      # => {bytes_a, Xev::TimerTrigger::Expiration}
   Xev::Future.any(a, b).await         # => bytes of the first read
   a.then { |n| buffer_a[0, n] }.await # => the bytes themselves

``Future.all`` fails with the first exception one of its futures raises;
``Future.any`` resolves with the first value and fails only once all of its
futures failed, leaving the others running. The block of ``#then`` runs in
the fiber that completes the future, so keep it short. ``#cancel`` on a
combined future cancels the futures it waits on.

Streams
-------

``Xev::Stream`` is a buffered ``IO`` over an fd whose reads and writes run on
a runner, so ``gets``, ``puts``, ``HTTP::Client``, ``OpenSSL::SSL::Socket``
and anything else that takes an ``IO`` work on xev. ``Xev::Listener`` is a
``Socket::Server`` that accepts streams, so ``HTTP::Server#bind`` and
``OpenSSL::SSL::Server`` take it.

.. code-block:: crystal

   runner = Xev::Runner.new

   server = HTTP::Server.new { |context| context.response.print "hello" }
   listener = Xev::Listener.tcp(runner, "127.0.0.1", 8080)
   server.bind(listener)
   spawn { server.listen }

   stream = Xev::Stream.connect(runner, "127.0.0.1", 8080)
   client = HTTP::Client.new(stream)
   client.get("/").body # => "hello"

To use several cores, ``Xev::RunnerPool.new(n)`` starts *n* runners (one per
CPU by default) and ``#pick`` hands them out in turn.
``Listener.tcp(pool, host, port)`` opens one ``SO_REUSEPORT`` listener per
runner on the same port, so the kernel spreads connections over them:

.. code-block:: crystal

   pool = Xev::RunnerPool.new(4)
   Xev::Listener.tcp(pool, "0.0.0.0", 8080).each { |l| server.bind(l) }
   server.listen

``Stream.connect`` takes a host and port or a ``Socket::Address``; with a
host it races the addresses with Happy Eyeballs (RFC 8305), starting the next
250 ms after the previous one or once it fails, and keeps the first that
connects;
``Stream.unix`` a socket path and ``Stream.open`` a file path and
``File.open`` mode; ``Stream.new`` wraps any fd. ``read_timeout`` and
``write_timeout`` raise ``IO::TimeoutError``. ``Stream#send_file(file, offset,
size)`` sends part of a file with sendfile(2), without copying it through user
space; it flushes buffered writes first and returns the bytes sent. Closing a
stream or listener
cancels the operations other fibers wait on: reads raise ``IO::Error`` and
``Listener#accept?`` returns ``nil``.

Reads, writes and accepts on sockets and nonblocking pipes first try the
system call on the calling fiber's thread; only when it would block does
the operation go to the runner's thread and back. Regular files always go
through the runner. A TCP ping-pong reaches about 95k round trips/s,
against 129k with the standard library's sockets; for throughput, use the
xev event loop (see `the event loop guide <event_loop.rst>`_).

Serving and proxying
--------------------

``Listener#serve`` accepts connections and runs a handler with each in a
fiber of its own, closing the stream when the handler returns. It returns
once the listener is closed and the handlers finished; with ``drain:``, the
handlers still running after that time have their operations canceled. An
exception in a handler is printed and ends only that connection.

``Stream#splice_to(other)`` moves the bytes of a stream into another with
splice(2) until end of file and half-closes the target when it is a socket;
both must be sockets or nonblocking pipes. ``Stream.proxy(a, b)`` runs both
directions in a scope and returns the bytes moved each way:

.. code-block:: crystal

   Process.on_terminate { listener.close }
   listener.serve(drain: 10.seconds) do |client|
     upstream = Xev::Stream.connect(runner, "backend.local", 8080)
     Xev::Stream.proxy(client, upstream)
     upstream.close
   end

Passing descriptors
-------------------

``Stream#send_fd`` sends an fd, an ``IO::FileDescriptor``, a socket, a stream
or a listener to the peer of a Unix stream socket, which takes it with
``#receive_fd``, for example to hand a listening socket to a new process
during a restart. Each descriptor travels with one data byte, so turn off
``read_buffering`` on the receiving stream when it also reads data.

``Listener.activated(runner)`` returns listeners for the sockets systemd socket
activation passes to the process, in the order of the unit's ``Listen…=``
lines, and an empty array otherwise:

.. code-block:: crystal

   listeners = Xev::Listener.activated(runner)
   listeners = [Xev::Listener.tcp(runner, "0.0.0.0", 8080)] if listeners.empty?
   listeners.each { |l| server.bind(l) }
