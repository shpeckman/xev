require "./spec_helper"

describe Xev::Loop do
  each_backend do |kind|
    it "runs a noop" do
      loop = Xev::Loop.new(kind)
      called = false
      loop.noop(Xev::Completion.new) { called = true; nil }
      loop.run
      called.should be_true
      loop.close
    end

    it "fires timers in deadline order" do
      loop = Xev::Loop.new(kind)
      order = [] of Int32
      cs = Array.new(3) { Xev::Completion.new }
      loop.timer(cs[0], 30.milliseconds) { order << 3; nil }
      loop.timer(cs[1], 10.milliseconds) { order << 1; nil }
      loop.timer(cs[2], 20.milliseconds) { order << 2; nil }
      loop.run
      order.should eq [1, 2, 3]
      loop.close
    end

    it "rearms a timer completion" do
      loop = Xev::Loop.new(kind)
      count = 0
      c = Xev::Completion.new
      loop.timer(c, 1.millisecond) do |_, _, r|
        r.trigger.should eq Xev::TimerTrigger::Expiration
        count += 1
        count < 3 ? Xev::Action::Rearm : nil
      end
      loop.run
      count.should eq 3
      loop.close
    end

    it "frees the fds of an unclosed loop whose callbacks capture it" do
      open_fds = -> { Dir.children("/proc/self/fd").size }
      GC.collect
      before = open_fds.call
      50.times do
        loop = Xev::Loop.new(kind)
        loop.timer(Xev::Completion.new, 1.hour) { loop.stop; nil }
        loop.run(:no_wait)
      end
      GC.collect
      GC.collect
      (open_fds.call - before).should be < 10
    end

    it "fires an expired timer at once as an expiration" do
      loop = Xev::Loop.new(kind)
      triggers = [] of Xev::TimerTrigger
      c = Xev::Completion.new
      started = Time.instant
      loop.timer(c, Time::Span.zero) do |_, _, r|
        triggers << r.trigger
        triggers.size < 100 ? Xev::Action::Rearm : nil
      end
      loop.run
      (Time.instant - started).should be < 50.milliseconds
      triggers.should eq Array.new(100, Xev::TimerTrigger::Expiration)
      loop.close
    end

    it "cancels a timer" do
      loop = Xev::Loop.new(kind)
      trigger = nil
      cancel_ok = nil
      t = Xev::Completion.new
      loop.timer(t, 10.seconds) { |_, _, r| trigger = r.trigger; nil }
      loop.cancel(t, Xev::Completion.new) { |_, _, r| cancel_ok = r.ok?; nil }
      loop.run
      trigger.should eq Xev::TimerTrigger::Cancel
      cancel_ok.should be_true
      loop.close
    end

    it "resets an active timer" do
      loop = Xev::Loop.new(kind)
      fired = 0
      t = Xev::Completion.new
      cancel = Xev::Completion.new
      loop.timer(t, 10.seconds) { fired += 1; nil }
      loop.run(:no_wait)
      start = loop.now
      loop.timer_reset(t, cancel, 5.milliseconds) do |_, _, r|
        r.trigger.should eq Xev::TimerTrigger::Expiration
        fired += 1
        nil
      end
      loop.run
      fired.should eq 1
      (loop.now - start).should be < 5.seconds
      loop.close
    end

    it "runs once" do
      loop = Xev::Loop.new(kind)
      count = 0
      loop.timer(Xev::Completion.new, 1.millisecond) { count += 1; nil }
      loop.timer(Xev::Completion.new, 200.milliseconds) { count += 1; nil }
      loop.run(:once)
      count.should eq 1
      loop.run
      count.should eq 2
      loop.close
    end

    it "stops from a callback" do
      loop = Xev::Loop.new(kind)
      t = Xev::Completion.new
      loop.timer(Xev::Completion.new, 1.millisecond) { |l| l.stop; nil }
      loop.timer(t, 10.seconds) { nil }
      loop.run
      loop.stopped?.should be_true
      loop.close
    end

    it "rejects adding an active completion" do
      loop = Xev::Loop.new(kind)
      c = Xev::Completion.new
      loop.timer(c, 10.seconds) { nil }
      expect_raises(ArgumentError) { loop.timer(c, 1.second) { nil } }
      loop.close
    end

    it "reads and writes a pipe" do
      loop = Xev::Loop.new(kind)
      reader, writer = IO.pipe
      buffer = Bytes.new(16)
      got = ""
      loop.read(Xev::Completion.new, reader.fd, buffer) { |_, _, r| got = String.new(buffer[0, r.value]); nil }
      loop.write(Xev::Completion.new, writer.fd, "hello".to_slice) { |_, _, r| r.value.should eq 5; nil }
      loop.run
      got.should eq "hello"
      reader.close
      writer.close
      loop.close
    end

    it "cancels a pending read" do
      loop = Xev::Loop.new(kind)
      reader, writer = IO.pipe
      read = Xev::Completion.new
      canceled = false
      loop.read(read, reader.fd, Bytes.new(8)) { |_, _, r| canceled = r.canceled?; nil }
      loop.run(:no_wait)
      loop.cancel(read, Xev::Completion.new) { nil }
      loop.run
      canceled.should be_true
      reader.close
      writer.close
      loop.close
    end

    it "writes a regular file at an offset" do
      path = File.tempname("xev")
      File.write(path, "..........")
      file = File.open(path, "r+")
      loop = Xev::Loop.new(kind)
      Xev::File.new(file).pwrite(loop, Xev::Completion.new, "abc".to_slice, 4) { |_, _, r| r.value.should eq 3; nil }
      loop.run
      file.close
      File.read(path).should eq "....abc..."
      File.delete(path)
      loop.close
    end

    it "reports EOF" do
      loop = Xev::Loop.new(kind)
      reader, writer = IO.pipe
      writer.close
      eof = false
      loop.read(Xev::Completion.new, reader.fd, Bytes.new(8)) { |_, _, r| eof = r.eof?; nil }
      loop.run
      eof.should be_true
      reader.close
      loop.close
    end

    it "reads a regular file" do
      path = File.tempname("xev")
      File.write(path, "0123456789")
      file = File.open(path)
      loop = Xev::Loop.new(kind)
      buffer = Bytes.new(4)
      xf = Xev::File.new(file)
      xf.pread(loop, Xev::Completion.new, buffer, 3) { |_, _, r| r.value.should eq 4; nil }
      loop.run
      String.new(buffer).should eq "3456"
      file.close
      File.delete(path)
      loop.close
    end

    it "spills submissions beyond the ring into the overflow queue" do
      loop = Xev::Loop.new(kind, entries: 2)
      count = 0
      cs = Array.new(10) { Xev::Completion.new }
      cs.each { |c| loop.noop(c) { count += 1; nil } }
      loop.run
      count.should eq 10
      loop.close
    end

    it "resets a timer before the first tick" do
      loop = Xev::Loop.new(kind)
      t = Xev::Completion.new
      which = nil
      loop.timer(t, 10.seconds) { which = :old; nil }
      loop.timer_reset(t, Xev::Completion.new, 1.millisecond) { which = :new; nil }
      loop.run
      which.should eq :new
      loop.close
    end

    it "restarts a timer that already fired" do
      loop = Xev::Loop.new(kind)
      t = Xev::Completion.new
      fired = 0
      loop.timer(t, 1.millisecond) { fired += 1; nil }
      loop.run
      loop.timer_reset(t, Xev::Completion.new, 1.millisecond) { fired += 1; nil }
      loop.run
      fired.should eq 2
      loop.close
    end

    it "fails to cancel a finished completion" do
      loop = Xev::Loop.new(kind)
      done = Xev::Completion.new
      loop.noop(done) { nil }
      loop.run
      errno = nil
      loop.cancel(done, Xev::Completion.new) { |_, _, r| errno = r.errno; nil }
      loop.run
      errno.should eq Errno::ENOENT
      loop.close
    end

    it "cancels a pending socket read" do
      loop = Xev::Loop.new(kind)
      left, right = UNIXSocket.pair
      read = Xev::Completion.new
      canceled = false
      loop.recv(read, left.fd, Bytes.new(8)) { |_, _, r| canceled = r.canceled?; nil }
      loop.run(:no_wait)
      loop.cancel(read, Xev::Completion.new) { nil }
      loop.run
      canceled.should be_true
      left.close
      right.close
      loop.close
    end

    it "rearms a read for each chunk" do
      loop = Xev::Loop.new(kind)
      reader, writer = IO.pipe
      writer.write("abc".to_slice)
      buffer = Bytes.new(1)
      got = IO::Memory.new
      loop.read(Xev::Completion.new, reader.fd, buffer) do |_, _, r|
        got.write(buffer[0, r.value])
        got.size < 3 ? Xev::Action::Rearm : nil
      end
      loop.run
      got.to_s.should eq "abc"
      reader.close
      writer.close
      loop.close
    end

    it "sends and receives a caller-owned msghdr with several buffers" do
      loop = Xev::Loop.new(kind)
      left, right = UNIXSocket.pair(:dgram)
      out_iov = StaticArray[
        LibC::Iovec.new(iov_base: "ab".to_unsafe.as(Void*), iov_len: 2),
        LibC::Iovec.new(iov_base: "cde".to_unsafe.as(Void*), iov_len: 3),
      ]
      out_msg = LibC::Msghdr.new(msg_iov: out_iov.to_unsafe, msg_iovlen: 2)
      first = Bytes.new(1)
      second = Bytes.new(2)
      in_iov = StaticArray[
        LibC::Iovec.new(iov_base: first.to_unsafe.as(Void*), iov_len: 1),
        LibC::Iovec.new(iov_base: second.to_unsafe.as(Void*), iov_len: 2),
      ]
      in_msg = LibC::Msghdr.new(msg_iov: in_iov.to_unsafe, msg_iovlen: 2)
      received = 0
      loop.recvmsg(Xev::Completion.new, left.fd, pointerof(in_msg)) { |_, _, r| received = r.value; nil }
      loop.sendmsg(Xev::Completion.new, right.fd, pointerof(out_msg)) { |_, _, r| r.value.should eq 5; nil }
      loop.run
      received.should eq 3
      String.new(first).should eq "a"
      String.new(second).should eq "bc"
      (in_msg.msg_flags & 0x20).should_not eq 0 # MSG_TRUNC
      left.close
      right.close
      loop.close
    end

    it "writes a queue of buffers to a file in order" do
      path = File.tempname("xev")
      file = File.open(path, "w")
      loop = Xev::Loop.new(kind)
      xf = Xev::File.new(file)
      queue = Xev::WriteQueue.new
      done = [] of Int32
      {"one ", "two ", "three"}.each_with_index do |s, i|
        xf.queue_pwrite(loop, queue, Xev::Completion.new, s.to_slice, i * 4_i64) { |_, _, r| done << r.value; nil }
      end
      queue.size.should eq 3
      loop.run
      queue.empty?.should be_true
      done.should eq [4, 4, 5]
      file.close
      File.read(path).should eq "one two three"
      File.delete(path)
      loop.close
    end

    it "writes queued buffers in order, split where positions are not contiguous" do
      path = File.tempname("xev")
      file = File.open(path, "w")
      loop = Xev::Loop.new(kind)
      xf = Xev::File.new(file)
      queue = Xev::WriteQueue.new
      done = [] of Int32
      { {"aa", 0}, {"bb", 2}, {"dd", 6}, {"ee", 8}, {"cc", 4} }.each do |s, at|
        xf.queue_pwrite(loop, queue, Xev::Completion.new, s.to_slice, at.to_i64) { |_, _, r| done << r.value; nil }
      end
      loop.run
      done.should eq [2] * 5
      file.close
      File.read(path).should eq "aabbccddee"
      File.delete(path)
      loop.close
    end

    it "closes with a pool task in flight" do
      path = File.tempname("xev")
      File.write(path, "x" * 4096)
      file = File.open(path)
      loop = Xev::Loop.new(kind)
      Xev::File.new(file).pread(loop, Xev::Completion.new, Bytes.new(4096), 0) { nil }
      loop.run(:no_wait)
      loop.close
      file.close
      File.delete(path)
    end

    it "polls a pipe and reports the fired events" do
      loop = Xev::Loop.new(kind)
      reader, writer = IO.pipe
      events = nil
      loop.poll(Xev::Completion.new, reader.fd, :in) do |_, _, r|
        events = Xev::PollEvents.new(r.value)
        nil
      end
      loop.run(:no_wait)
      events.should be_nil
      writer.write("x".to_slice)
      loop.run
      events.not_nil!.in?.should be_true
      reader.close
      writer.close
      loop.close
    end

    it "polls a timerfd" do
      loop = Xev::Loop.new(kind)
      fd = LibC.timerfd_create(LibC::CLOCK_MONOTONIC, LibC::TFD_NONBLOCK | LibC::TFD_CLOEXEC)
      fd.should be >= 0
      spec = LibC::Itimerspec.new
      spec.it_value.tv_nsec = 1_000_000
      LibC.timerfd_settime(fd, 0, pointerof(spec), nil).should eq 0
      events = nil
      loop.poll(Xev::Completion.new, fd, :in) { |_, _, r| events = Xev::PollEvents.new(r.value); nil }
      loop.run
      events.not_nil!.in?.should be_true
      LibC.close(fd)
      loop.close
    end

    it "polls a regular file as ready" do
      path = File.tempname("xev")
      File.write(path, "data")
      file = File.open(path)
      loop = Xev::Loop.new(kind)
      events = nil
      loop.poll(Xev::Completion.new, file.fd, :in) { |_, _, r| events = Xev::PollEvents.new(r.value); nil }
      loop.run
      events.not_nil!.in?.should be_true
      file.close
      File.delete(path)
      loop.close
    end

    it "keeps an operation on a closed fd pending until canceled" do
      loop = Xev::Loop.new(kind)
      reader, writer = IO.pipe
      read = Xev::Completion.new
      result = nil
      loop.read(read, reader.fd, Bytes.new(8)) { |_, _, r| result = r; nil }
      loop.run(:no_wait)
      reader.close
      3.times { loop.run(:no_wait) }
      result.should be_nil
      read.state.should eq Xev::State::Active
      loop.cancel(read, Xev::Completion.new) { nil }
      loop.run
      result.not_nil!.canceled?.should be_true
      writer.close
      loop.close
    end

    it "passes a file descriptor with SCM_RIGHTS" do
      loop = Xev::Loop.new(kind)
      left, right = UNIXSocket.pair
      reader, writer = IO.pipe
      space = 24 # CMSG_SPACE(sizeof(Int32))

      out_control = Bytes.new(space)
      header = out_control.to_unsafe.as(LibC::Cmsghdr*)
      header.value.cmsg_len = 20 # CMSG_LEN(sizeof(Int32))
      header.value.cmsg_level = LibC::SOL_SOCKET
      header.value.cmsg_type = 1 # SCM_RIGHTS
      (out_control.to_unsafe + sizeof(LibC::Cmsghdr)).as(Int32*).value = writer.fd
      payload = "f".to_slice
      out_iov = LibC::Iovec.new(iov_base: payload.to_unsafe.as(Void*), iov_len: 1)
      out_msg = LibC::Msghdr.new(msg_iov: pointerof(out_iov), msg_iovlen: 1,
        msg_control: out_control.to_unsafe.as(Void*), msg_controllen: space)

      in_control = Bytes.new(space)
      in_byte = Bytes.new(1)
      in_iov = LibC::Iovec.new(iov_base: in_byte.to_unsafe.as(Void*), iov_len: 1)
      in_msg = LibC::Msghdr.new(msg_iov: pointerof(in_iov), msg_iovlen: 1,
        msg_control: in_control.to_unsafe.as(Void*), msg_controllen: space)

      loop.recvmsg(Xev::Completion.new, left.fd, pointerof(in_msg)) { |_, _, r| r.value.should eq 1; nil }
      loop.sendmsg(Xev::Completion.new, right.fd, pointerof(out_msg)) { |_, _, r| r.value.should eq 1; nil }
      loop.run

      received = in_control.to_unsafe.as(LibC::Cmsghdr*).value
      received.cmsg_type.should eq 1
      fd = (in_control.to_unsafe + sizeof(LibC::Cmsghdr)).as(Int32*).value
      fd.should_not eq writer.fd
      LibC.write(fd, "via".to_unsafe, 3).should eq 3
      LibC.close(fd)
      writer.close
      reader.gets_to_end.should eq "via"
      reader.close
      left.close
      right.close
      loop.close
    end

    it "deletes a queued completion without running its callback" do
      loop = Xev::Loop.new(kind)
      c = Xev::Completion.new
      fired = false
      loop.timer(c, 1.millisecond) { fired = true; nil }
      loop.delete(c)
      loop.run
      fired.should be_false
      c.state.dead?.should be_true
      loop.close
    end

    it "deletes an active timer without running its callback" do
      loop = Xev::Loop.new(kind)
      c = Xev::Completion.new
      fired = false
      loop.timer(c, 50.milliseconds) { fired = true; nil }
      loop.run(:no_wait)
      c.state.active?.should be_true
      loop.delete(c)
      loop.run
      fired.should be_false
      c.state.dead?.should be_true
      loop.close
    end

    it "deletes a pending read and reuses its completion" do
      loop = Xev::Loop.new(kind)
      reader, writer = IO.pipe
      c = Xev::Completion.new
      buffer = Bytes.new(8)
      fired = false
      loop.read(c, reader.fd, buffer) { fired = true; nil }
      loop.run(:no_wait)
      loop.delete(c)
      loop.run
      fired.should be_false
      c.state.dead?.should be_true

      read = 0
      loop.read(c, reader.fd, buffer) { |_, _, r| read = r.value; nil }
      writer.write("abc".to_slice)
      loop.run
      read.should eq 3
      reader.close
      writer.close
      loop.close
    end

    it "deletes many pending reads in turn" do
      loop = Xev::Loop.new(kind)
      reader, writer = IO.pipe
      buffer = Bytes.new(8)
      fired = 0
      10.times do
        c = Xev::Completion.new
        loop.read(c, reader.fd, buffer) { fired += 1; nil }
        loop.run(:no_wait)
        loop.delete(c)
        loop.run
        c.state.dead?.should be_true
      end
      fired.should eq 0
      reader.close
      writer.close
      loop.close
    end

    it "deletes a completion from another callback in the same tick" do
      loop = Xev::Loop.new(kind)
      r1, w1 = IO.pipe
      r2, w2 = IO.pipe
      w1.write("a".to_slice)
      w2.write("b".to_slice)
      c1 = Xev::Completion.new
      c2 = Xev::Completion.new
      calls = 0
      loop.read(c1, r1.fd, Bytes.new(1)) { |l| calls += 1; l.delete(c2); nil }
      loop.read(c2, r2.fd, Bytes.new(1)) { |l| calls += 1; l.delete(c1); nil }
      loop.run
      calls.should eq 1
      {r1, w1, r2, w2}.each(&.close)
      loop.close
    end

    it "raises when used after close" do
      loop = Xev::Loop.new(kind)
      loop.close
      loop.closed?.should be_true
      expect_raises(RuntimeError, "Loop is closed") { loop.noop(Xev::Completion.new) { nil } }
      expect_raises(RuntimeError, "Loop is closed") { loop.run }
      loop.close
    end

    it "closes from a callback once run returns" do
      loop = Xev::Loop.new(kind)
      timer = Xev::Completion.new
      fired = false
      loop.timer(timer, 10.seconds) { fired = true; nil }
      loop.noop(Xev::Completion.new) { |l| l.close; nil }
      loop.run
      fired.should be_false
      timer.state.dead?.should be_true
      loop.closed?.should be_true
    end

    it "stops pending operations on close without running their callbacks" do
      loop = Xev::Loop.new(kind)
      reader, writer = IO.pipe
      read = Xev::Completion.new
      timer = Xev::Completion.new
      calls = 0
      loop.read(read, reader.fd, Bytes.new(8)) { calls += 1; nil }
      loop.timer(timer, 10.seconds) { calls += 1; nil }
      loop.run(:no_wait)
      loop.close
      calls.should eq 0
      read.state.dead?.should be_true
      timer.state.dead?.should be_true
      reader.close
      writer.close
    end

    it "waits for a pool task on close" do
      loop = Xev::Loop.new(kind)
      path = File.tempname("xev")
      File.write(path, "data")
      file = File.open(path)
      c = Xev::Completion.new
      called = false
      Xev::File.new(file).pread(loop, c, Bytes.new(4), 0) { called = true; nil }
      loop.close
      called.should be_false
      c.state.dead?.should be_true
      file.close
      File.delete(path)
    end

    it "connects to a UNIX address larger than the inline address" do
      loop = Xev::Loop.new(kind)
      path = File.tempname("xev", ".sock")
      server = UNIXServer.new(path)
      fd = LibC.socket(LibC::AF_UNIX, LibC::SOCK_STREAM | LibC::SOCK_NONBLOCK | LibC::SOCK_CLOEXEC, 0)
      ok = false
      loop.connect(Xev::Completion.new, fd, Socket::UNIXAddress.new(path)) do |_, _, r|
        ok = r.ok?
        nil
      end
      loop.run
      ok.should be_true
      LibC.close(fd)
      server.close
      loop.close
    end

    it "sends a datagram to a UNIX address" do
      loop = Xev::Loop.new(kind)
      path = File.tempname("xev", ".sock")
      receiver = Socket.new(Socket::Family::UNIX, Socket::Type::DGRAM)
      receiver.bind(Socket::UNIXAddress.new(path))
      fd = LibC.socket(LibC::AF_UNIX, LibC::SOCK_DGRAM | LibC::SOCK_NONBLOCK | LibC::SOCK_CLOEXEC, 0)
      sent = nil
      loop.sendmsg(Xev::Completion.new, fd, "datagram".to_slice, Socket::UNIXAddress.new(path)) do |_, _, r|
        sent = r.value
        nil
      end
      buffer = Bytes.new(16)
      received = ""
      loop.recv(Xev::Completion.new, receiver.fd, buffer) do |_, _, r|
        received = String.new(buffer[0, r.value])
        nil
      end
      loop.run
      sent.should eq 8
      received.should eq "datagram"
      LibC.close(fd)
      receiver.close
      File.delete(path)
      loop.close
    end

    it "does not fire a timer armed from a callback after a blocking wait early" do
      loop = Xev::Loop.new(kind)
      reader, writer = IO.pipe
      armed = fired = Time.instant
      loop.read(Xev::Completion.new, reader.fd, Bytes.new(1)) do |l|
        armed = Time.instant
        l.timer(Xev::Completion.new, 20.milliseconds) { fired = Time.instant; nil }
        nil
      end
      waker = Thread.new { Thread.sleep(50.milliseconds); LibC.write(writer.fd, "x".to_unsafe, 1) }
      loop.run
      waker.join
      # The deadline counts from the loop time refreshed after the wait, a
      # moment before the callback runs; a stale time fired within microseconds.
      (fired - armed).should be >= 19.milliseconds
      reader.close
      writer.close
      loop.close
    end

    it "refuses to reset a completion that is not a timer" do
      loop = Xev::Loop.new(kind)
      reader, writer = IO.pipe
      c = Xev::Completion.new
      loop.read(c, reader.fd, Bytes.new(1)) { nil }
      expect_raises(ArgumentError, "completion is not a timer") do
        loop.timer_reset(c, Xev::Completion.new, 1.millisecond) { nil }
      end
      writer.write("x".to_slice)
      loop.run
      c.state.dead?.should be_true
      reader.close
      writer.close
      loop.close
    end
  end

  it "reports io_uring and epoll availability" do
    Xev::BackendKind::Epoll.available?.should be_true
    Xev::BackendKind::Auto.available?.should be_true
    uring = Xev::Loop.new(:io_uring) rescue nil
    Xev::BackendKind::IoUring.available?.should eq !uring.nil?
    uring.try &.close
  end

  it "shares a thread pool between epoll loops" do
    pool = Xev::ThreadPool.new(2)
    path = File.tempname("xev")
    File.write(path, "shared")
    file = File.open(path)
    loops = Array.new(2) { Xev::Loop.new(:epoll, thread_pool: pool) }
    results = loops.map do |l|
      buffer = Bytes.new(6)
      Xev::File.new(file).pread(l, Xev::Completion.new, buffer, 0) { nil }
      buffer
    end
    loops.each(&.run)
    results.map { |b| String.new(b) }.should eq ["shared", "shared"]
    loops.each(&.close)
    file.close
    File.delete(path)
  end

  # 208 bytes before per-operation timeouts added an 8-byte deadline, 216
  # before `Loop#chain` added the two chain links.
  it "keeps a completion within 232 bytes" do
    instance_sizeof(Xev::Completion).should be <= 232
  end

  # Larger results are passed to callbacks in memory instead of registers.
  it "keeps a result within 16 bytes" do
    sizeof(Xev::Result).should be <= 16
  end

  it "rejects a non-positive thread pool size" do
    expect_raises(ArgumentError) { Xev::ThreadPool.new(0) }
  end
end
