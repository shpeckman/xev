Files and blocking work
=======================

.. contents::
   :local:

File system operations
----------------------

``open``, ``stat``, ``fstat``, ``fsync``, ``rename``, ``unlink`` and
``mkdir`` take paths relative to the working directory, or to the directory
fd *dir*. ``open`` yields the new fd in ``Result#value``; ``stat`` and
``fstat`` leave the result in ``Completion#stat``.

.. code-block:: crystal

   loop.stat(c, "config.yml") do |_, c, r|
     if stat = c.stat
       puts stat.size, stat.modification_time
     else
       puts r.errno
     end
     nil
   end

``link(c, from, to)`` and ``symlink(c, target, path)`` create hard and
symbolic links. ``open(…, resolve: Xev::Resolve::Beneath)`` resolves the path
with openat2(2) limits, here refusing any path that leaves *dir*.
``getxattr`` and ``setxattr`` read and write extended attributes of a path or
an open fd; ``getxattr`` with an empty buffer returns the attribute's size.

``fadvise(c, fd, offset, length, advice)`` tells the kernel how a file range
will be read; ``sync_file_range(c, fd, offset, length, steps)`` starts or
waits for writeback of a range without ``fsync``'s metadata flush.

``ftruncate(c, fd, length)`` sets a file's size;
``fallocate(c, fd, offset, length, mode)`` reserves or, with a *mode* such as
``FALLOC_FL_PUNCH_HOLE``, releases its blocks. io_uring runs them natively
from Linux 6.9 and 5.6.

``splice(c, fd_in, fd_out, length)`` moves data between fds where one end is
a pipe; ``sendfile(c, socket, file, length)`` sends part of a file. Both take
optional offsets and return the bytes moved. ``tee(c, pipe_in, pipe_out,
length)`` copies pipe data without consuming it.

io_uring runs these natively when the kernel has the opcode; otherwise, and
on epoll, they run on the thread pool.

Thread pool
-----------

On the epoll backend, regular files cannot be polled, so their operations run
on a ``ThreadPool``, as do file system operations the kernel has no io_uring
opcode for. Loops share ``ThreadPool.default`` (4 threads) unless given their
own:

.. code-block:: crystal

   pool = Xev::ThreadPool.new(8)
   loop = Xev::Loop.new(:epoll, thread_pool: pool)

Threads start on first use, up to the pool's size, and stay parked for the
life of the process.
``Loop#close`` waits for file operations still running on the pool.

Blocking work and DNS
---------------------

``Loop#work(c, -> { … })`` runs any blocking code on the pool; the proc
returns an ``Int32`` that the callback reads from ``Result#value``.
``Xev::DNS.resolve(loop, c, host, service)`` resolves a name that way and
yields ``Array(Socket::Addrinfo)``, or the exception the lookup raised.
