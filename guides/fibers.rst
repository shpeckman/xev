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

Cancellation and shutdown
-------------------------

``#cancel(fiber)`` cancels the operation *fiber* waits on; the fiber receives
a canceled result, or ``Xev::Error`` from ``#wait``. ``#close`` cancels
pending operations the same way and stops the thread; later operations raise
``RuntimeError``. Buffers stay borrowed until the call returns.
