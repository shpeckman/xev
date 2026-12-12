Watchers
========

Watchers wrap an fd or a kernel object and offer the loop operations that
make sense for it.

.. contents::
   :local:

Overview
--------

.. list-table::
   :header-rows: 1
   :widths: 18 82

   * - Type
     - Operations
   * - ``Xev::TCP``
     - ``.new(address)``, ``#bind``, ``#listen``, ``#local_address``,
       ``#accept`` (yields ``TCP | Error``; optional *multishot*),
       ``#connect``, ``#read`` and ``#write`` (optional recv/send *flags*),
       ``#queue_write``, ``#poll``, ``#shutdown``, ``#close``
   * - ``Xev::UDP``
     - ``.new(address)``, ``#bind``, ``#local_address``, ``#read`` (sender in
       ``Completion#address``), ``#write(…, address)``, ``#close``
   * - ``Xev::UNIX``
     - ``.new(type = :stream)``, ``.pair``, ``#bind(path)``, ``#listen``,
       ``#local_address``, ``#accept``, ``#connect(path)``, ``#read``,
       ``#write``, ``#recv_from`` and ``#send_to(…, path)`` for datagrams,
       ``#queue_write``, ``#close``
   * - ``Xev::File``
     - ``.new(io)``, ``.new(fd)``, ``#read``, ``#pread``, ``#write``,
       ``#pwrite``, ``#queue_write``, ``#queue_pwrite``, ``#poll``,
       ``#close``
   * - ``Xev::Async``
     - ``#notify`` from any thread, ``#wait`` on the loop thread, ``#close``
   * - ``Xev::Process``
     - ``.new(process)``, ``.new(pid)``, ``#wait`` (yields
       ``::Process::Status | Error``), ``#close``
   * - ``Xev::Signal``
     - ``.new(signal)``, ``#wait`` (yields the number of deliveries since the
       last wait, or ``Error``), ``#close``
   * - ``Xev::Inotify``
     - ``.new``, ``#add(path, events)`` (returns the watch descriptor),
       ``#remove(wd)``, ``#wait`` (yields ``Array(Inotify::Event) | Error``),
       ``#close``

.. code-block:: crystal

   server = Xev::TCP.new(Socket::IPAddress.new("127.0.0.1", 3131))
   server.bind(Socket::IPAddress.new("127.0.0.1", 3131))
   server.listen
   server.accept(loop) do |loop, c, client|
     puts "client #{c.address}" if client.is_a?(Xev::TCP)
     Xev::Action::Rearm
   end

``Xev::File`` also serves any other pollable fd, such as a pty: it covers
libxev's generic ``Stream``.

See ``examples/`` for a timer and a TCP echo server.

Socket options
--------------

``TCP``, ``UDP`` and ``UNIX`` have ``#set_option`` and ``#get_option`` for any
integer option, and setters for the common ones:

.. list-table::
   :header-rows: 1
   :widths: 15 85

   * - Watchers
     - Options
   * - all
     - ``reuse_port=``, ``send_buffer_size=``, ``recv_buffer_size=``,
       ``ipv6_only=`` (IPv6 sockets)
   * - ``TCP``
     - ``tcp_nodelay=``, ``keepalive=``, ``keepalive(idle, interval, count)``
   * - ``UDP``
     - ``broadcast=``, ``join_group(group, interface)``, ``leave_group``,
       ``multicast_interface=``, ``multicast_loopback=``,
       ``multicast_hops=``

Interfaces are an index or a name such as ``"eth0"``. The flags and buffer
sizes have getters too (``tcp_nodelay?``, ``send_buffer_size``, and so on).

Ordered writes
--------------

``#write`` performs one write, which may be short, and several writes in
flight on one fd have no order. ``queue_write`` (and ``File#queue_pwrite``)
appends to a ``WriteQueue`` instead: one write runs at a time, the writes
queued behind it go out together as one ``writev``, short writes resubmit the
rest, and each callback runs once its whole buffer was written, in submission
order, with ``Result#value`` returning the buffer size. The queue writes
through a completion of its own; the one passed to ``queue_write`` comes back
to the callback.

.. code-block:: crystal

   queue = Xev::WriteQueue.new
   tcp.queue_write(loop, queue, header) { }
   tcp.queue_write(loop, queue, body) { |_, _, r| puts r.value }

Use one ``WriteQueue`` per fd. ``#size`` and ``#empty?`` report writes not yet
finished.

Processes
---------

``Xev::Process.new(process)`` takes the status from ``::Process#wait``, so it
is reliable even though Crystal's runtime reaps every child itself; do not
call ``#wait`` on that ``::Process`` yourself. ``.new(pid)`` reads the status
of a zombie without reaping it, and its wait ends with ``Errno::ECHILD`` when
the runtime reaped the child first.

Signals
-------

``Xev::Signal`` installs its own handler, which writes to an eventfd per
watcher, so signals reach the loop even while ``Loop#run`` blocks the thread.
Several watchers may watch one signal; the previous handler comes back when
the last one closes. ``SIGCHLD``, ``SIGSEGV``, ``SIGBUS``, ``SIGKILL`` and
``SIGSTOP`` belong to Crystal's runtime or the kernel and raise
``ArgumentError``.

Crystal's own handlers (``Signal#trap``, ``Process.on_terminate``, and the
ones ``require "spec"`` installs) run on Crystal's event loop, which a
thread blocked in ``Loop#run`` does not drive. Once such a handler is
installed, ``SIGTERM`` or ``SIGINT`` no longer stops that program; watch the
signal with ``Xev::Signal`` instead. Without one, the default action still
terminates the process.
