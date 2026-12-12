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

``ftruncate(c, fd, length)`` sets a file's size;
``fallocate(c, fd, offset, length, mode)`` reserves or, with a *mode* such as
``FALLOC_FL_PUNCH_HOLE``, releases its blocks. io_uring runs them natively
from Linux 6.9 and 5.6.

``splice(c, fd_in, fd_out, length)`` moves data between fds where one end is
a pipe; ``sendfile(c, socket, file, length)`` sends part of a file. Both take
optional offsets and return the bytes moved.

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

Threads start on first use and stay parked for the life of the process.
``Loop#close`` waits for file operations still running on the pool.

Blocking work and DNS
---------------------

``Loop#work(c, -> { … })`` runs any blocking code on the pool; the proc
returns an ``Int32`` that the callback reads from ``Result#value``.
``Xev::DNS.resolve(loop, c, host, service)`` resolves a name that way and
yields ``Array(Socket::Addrinfo)``, or the exception the lookup raised.
