require "./spec_helper"
require "file_utils"

def temp_dir : String
  path = File.tempname("xev-spec")
  Dir.mkdir(path)
  path
end

def tcp_pair : {Xev::TCP, TCPSocket, Xev::TCP}
  server = Xev::TCP.new(LOCALHOST)
  server.bind(LOCALHOST)
  server.listen
  client = TCPSocket.new("127.0.0.1", server.local_address.port)
  fd = LibC.accept4(server.fd, nil, nil, LibC::SOCK_NONBLOCK | LibC::SOCK_CLOEXEC)
  fd.should be >= 0
  {server, client, Xev::TCP.new(fd)}
end

describe "operation timeouts" do
  each_backend do |kind|
    it "fails a read that waits too long with ETIMEDOUT" do
      loop = Xev::Loop.new(kind)
      reader, writer = IO.pipe
      result = nil
      started = Time.instant
      loop.read(Xev::Completion.new, reader.fd, Bytes.new(4), timeout: 20.milliseconds) { |_, _, r| result = r; nil }
      loop.run
      elapsed = Time.instant - started
      r = result.not_nil!
      r.timed_out?.should be_true
      r.errno.should eq Errno::ETIMEDOUT
      elapsed.should be >= 15.milliseconds
      elapsed.should be < 1.second
      loop.close
      reader.close
      writer.close
    end

    it "lets an operation that finishes in time succeed" do
      loop = Xev::Loop.new(kind)
      reader, writer = IO.pipe
      writer.write("ok".to_slice)
      result = nil
      started = Time.instant
      loop.read(Xev::Completion.new, reader.fd, Bytes.new(4), timeout: 1.second) { |_, _, r| result = r; nil }
      loop.run
      (Time.instant - started).should be < 500.milliseconds
      result.not_nil!.value.should eq 2
      result.not_nil!.timed_out?.should be_false
      loop.close
      reader.close
      writer.close
    end

    it "keeps the timeout across a rearm" do
      loop = Xev::Loop.new(kind)
      reader, writer = IO.pipe
      writer.write("a".to_slice)
      results = [] of Xev::Result
      loop.read(Xev::Completion.new, reader.fd, Bytes.new(4), timeout: 20.milliseconds) do |_, _, r|
        results << r
        r.ok? ? Xev::Action::Rearm : nil
      end
      loop.run
      results.size.should eq 2
      results[0].value.should eq 1
      results[1].timed_out?.should be_true
      loop.close
      reader.close
      writer.close
    end

    it "times out a poll" do
      loop = Xev::Loop.new(kind)
      reader, writer = IO.pipe
      result = nil
      loop.poll(Xev::Completion.new, reader.fd, timeout: 10.milliseconds) { |_, _, r| result = r; nil }
      loop.run
      result.not_nil!.timed_out?.should be_true
      loop.close
      reader.close
      writer.close
    end

    it "reports a canceled timed operation as canceled" do
      loop = Xev::Loop.new(kind)
      reader, writer = IO.pipe
      c = Xev::Completion.new
      result = nil
      loop.read(c, reader.fd, Bytes.new(4), timeout: 1.second) { |_, _, r| result = r; nil }
      loop.timer(Xev::Completion.new, 5.milliseconds) do |l, _, _|
        l.cancel(c, Xev::Completion.new) { nil }
        nil
      end
      loop.run
      result.not_nil!.canceled?.should be_true
      loop.close
      reader.close
      writer.close
    end

    it "rejects non-positive timeouts and timeouts on multishot operations" do
      loop = Xev::Loop.new(kind)
      server = Xev::TCP.new(LOCALHOST)
      expect_raises(ArgumentError) { loop.poll(Xev::Completion.new, server.fd, timeout: 0.seconds) { nil } }
      expect_raises(ArgumentError) do
        loop.accept(Xev::Completion.new, server.fd, multishot: true, timeout: 1.second) { nil }
      end
      server.close(loop, Xev::Completion.new) { nil }
      loop.run
      loop.close
    end
  end
end

describe "multishot and buffer rings" do
  each_backend do |kind|
    it "accepts several connections from one submission" do
      loop = Xev::Loop.new(kind)
      server = Xev::TCP.new(LOCALHOST)
      server.bind(LOCALHOST)
      server.listen
      clients = Array.new(3) do
        TCPSocket.new("127.0.0.1", server.local_address.port)
      end
      accepted = [] of Xev::TCP
      peers = [] of Socket::IPAddress?
      server.accept(loop, Xev::Completion.new, multishot: true) do |_, c, client|
        accepted << client.as(Xev::TCP)
        peers << c.address
        accepted.size < 3 ? Xev::Action::Rearm : nil
      end
      loop.run
      accepted.size.should eq 3
      peers.compact.map(&.port).sort!.should eq clients.map(&.local_address.port).sort!
      accepted.each { |a| LibC.close(a.fd) }
      clients.each &.close
      LibC.close(server.fd)
      loop.close
    end

    it "receives into buffers of a ring" do
      loop = Xev::Loop.new(kind)
      a, b = Xev::UNIX.pair
      ring = Xev::BufferRing.new(loop, 4, 64)
      ring.kernel?.should eq(kind.io_uring? && Xev::Backend::Uring.kernel_at_least?(5, 19))
      LibC.write(a.fd, "hello".to_unsafe, 5)
      data = nil
      loop.recv(Xev::Completion.new, b.fd, ring) do |_, _, r|
        data = String.new(r.buffer.not_nil!)
        nil
      end
      loop.run
      data.should eq "hello"
      ring.close
      LibC.close(a.fd)
      LibC.close(b.fd)
      loop.close
    end

    it "receives several messages with multishot recv and recycles buffers" do
      loop = Xev::Loop.new(kind)
      a, b = Xev::UNIX.pair(:seqpacket)
      ring = Xev::BufferRing.new(loop, 2, 16)
      received = [] of String
      loop.recv(Xev::Completion.new, b.fd, ring, multishot: true) do |_, _, r|
        received << String.new(r.buffer.not_nil!)
        received.size < 6 ? Xev::Action::Rearm : nil
      end
      writer = Thread.new do
        6.times do |i|
          msg = "m#{i}"
          LibC.write(a.fd, msg.to_unsafe, msg.bytesize)
          Thread.sleep(2.milliseconds)
        end
      end
      loop.run
      writer.join
      received.should eq (0...6).map { |i| "m#{i}" }
      ring.close
      LibC.close(a.fd)
      LibC.close(b.fd)
      loop.close
    end

    it "reads a file through a ring" do
      loop = Xev::Loop.new(kind)
      dir = temp_dir
      path = File.join(dir, "data")
      File.write(path, "ring read")
      file = File.open(path)
      ring = Xev::BufferRing.new(loop, 1, 32)
      data = nil
      loop.read(Xev::Completion.new, file.fd, ring) { |_, _, r| data = String.new(r.buffer.not_nil!); nil }
      loop.run
      data.should eq "ring read"
      ring.close
      file.close
      FileUtils.rm_rf(dir)
      loop.close
    end

    it "fills a buffer part by part in incremental mode" do
      loop = Xev::Loop.new(kind)
      a, b = Xev::UNIX.pair(:seqpacket)
      ring = Xev::BufferRing.new(loop, 2, 4096, incremental: true)
      ring.incremental?.should eq(kind.io_uring? && Xev::Backend::Uring.kernel_at_least?(6, 12))
      received = [] of String
      addresses = [] of UInt64
      c = Xev::Completion.new
      3.times do |i|
        msg = "msg#{i}"
        LibC.write(a.fd, msg.to_unsafe, msg.bytesize)
        loop.recv(c, b.fd, ring) do |_, _, r|
          buffer = r.buffer.not_nil!
          received << String.new(buffer)
          addresses << buffer.to_unsafe.address
          nil
        end
        loop.run
      end
      received.should eq ["msg0", "msg1", "msg2"]
      if ring.incremental?
        addresses[1].should eq addresses[0] + 4
        addresses[2].should eq addresses[0] + 8
      end
      ring.close
      LibC.close(a.fd)
      LibC.close(b.fd)
      loop.close
    end

    it "receives a burst across buffers in bundle mode" do
      loop = Xev::Loop.new(kind)
      a, b = Xev::UNIX.pair
      ring = Xev::BufferRing.new(loop, 4, 1024, bundle: true)
      ring.bundle?.should be_true
      sent = IO::Memory.new
      received = IO::Memory.new
      c = Xev::Completion.new
      calls = 0
      2.times do |round|
        chunk = Bytes.new(3000) { |i| ((i + round * 7) % 251).to_u8 }
        LibC.write(a.fd, chunk, chunk.size).should eq 3000
        sent.write(chunk)
        while received.size < sent.size
          loop.recv(c, b.fd, ring) do |_, _, r|
            received.write(r.buffer.not_nil!)
            calls += 1
            nil
          end
          loop.run
        end
      end
      received.to_slice.should eq sent.to_slice
      calls.should be < 6 if kind.io_uring? && Xev::Backend::Uring.kernel_at_least?(6, 10)
      ring.close
      LibC.close(a.fd)
      LibC.close(b.fd)
      loop.close
    end

    it "lets one read at a time use an incremental or bundled ring" do
      loop = Xev::Loop.new(kind)
      a, b = Xev::UNIX.pair
      ring = Xev::BufferRing.new(loop, 4, 1024, bundle: true)
      loop.recv(Xev::Completion.new, b.fd, ring) { nil }
      expect_raises(ArgumentError) { loop.recv(Xev::Completion.new, b.fd, ring) { nil } }
      LibC.write(a.fd, "x".to_unsafe, 1)
      loop.run
      ring.close
      LibC.close(a.fd)
      LibC.close(b.fd)
      loop.close
    end

    it "rejects a ring that is both incremental and bundled, or a bundle off page size" do
      loop = Xev::Loop.new(kind)
      expect_raises(ArgumentError) { Xev::BufferRing.new(loop, 4, 1024, incremental: true, bundle: true) }
      expect_raises(ArgumentError) { Xev::BufferRing.new(loop, 4, 100, bundle: true) }
      loop.close
    end

    it "rejects ring sizes that are not powers of two" do
      loop = Xev::Loop.new(kind)
      expect_raises(ArgumentError) { Xev::BufferRing.new(loop, 3, 16) }
      loop.close
    end
  end
end

describe "zero-copy sends" do
  each_backend do |kind|
    it "delivers the data" do
      loop = Xev::Loop.new(kind)
      server, client, peer = tcp_pair
      payload = Bytes.new(64 * 1024) { |i| (i % 251).to_u8 }
      sent = nil
      loop.send(Xev::Completion.new, client.fd, payload, zerocopy: true) { |_, _, r| sent = r; nil }
      received = IO::Memory.new
      buffer = Bytes.new(16 * 1024)
      loop.recv(Xev::Completion.new, peer.fd, buffer) do |_, _, r|
        received.write(buffer[0, r.value]) if r.value > 0
        (s = sent).nil? || received.size < s.value ? Xev::Action::Rearm : nil
      end
      loop.run
      sent.not_nil!.value.should be > 0
      received.to_slice.should eq payload[0, sent.not_nil!.value]
      LibC.close(server.fd)
      LibC.close(peer.fd)
      client.close
      loop.close
    end
  end
end

describe "file system operations" do
  each_backend do |kind|
    it "creates, writes, syncs, stats, renames and removes" do
      loop = Xev::Loop.new(kind)
      dir = temp_dir
      sub = File.join(dir, "sub")
      first = File.join(sub, "a.txt")
      second = File.join(sub, "b.txt")
      log = [] of String
      fd = -1
      stat = nil
      fstat = nil

      loop.mkdir(Xev::Completion.new, sub, 0o750) do |l, _, r|
        r.ok?.should be_true
        log << "mkdir"
        l.open(Xev::Completion.new, first, LibC::O_WRONLY | LibC::O_CREAT | LibC::O_TRUNC, 0o640) do |l, _, r|
          fd = r.value
          log << "open"
          l.write(Xev::Completion.new, fd, "twelve bytes".to_slice) do |l, _, r|
            r.value.should eq 12
            l.fsync(Xev::Completion.new, fd, datasync: true) do |l, _, r|
              r.ok?.should be_true
              log << "fsync"
              l.fstat(Xev::Completion.new, fd) do |l, c, r|
                fstat = c.stat
                l.close(Xev::Completion.new, fd) do |l, _, _|
                  l.rename(Xev::Completion.new, first, second) do |l, _, r|
                    r.ok?.should be_true
                    log << "rename"
                    l.stat(Xev::Completion.new, second) do |l, c, r|
                      stat = c.stat
                      l.unlink(Xev::Completion.new, second) do |l, _, r|
                        r.ok?.should be_true
                        l.unlink(Xev::Completion.new, sub, directory: true) do |_, _, r|
                          r.ok?.should be_true
                          log << "rmdir"
                          nil
                        end
                        nil
                      end
                      nil
                    end
                    nil
                  end
                  nil
                end
                nil
              end
              nil
            end
            nil
          end
          nil
        end
        nil
      end
      loop.run

      log.should eq %w(mkdir open fsync rename rmdir)
      s = stat.not_nil!
      s.size.should eq 12
      s.file?.should be_true
      s.permissions.value.should eq 0o640
      s.modification_time.should be_close(Time.utc, 1.minute)
      fstat.not_nil!.size.should eq 12
      Dir.exists?(sub).should be_false
      FileUtils.rm_rf(dir)
      loop.close
    end

    it "reports errors of file system operations" do
      loop = Xev::Loop.new(kind)
      results = [] of Xev::Result
      stat = :unset
      loop.open(Xev::Completion.new, "/nonexistent/xev") { |_, _, r| results << r; nil }
      loop.stat(Xev::Completion.new, "/nonexistent/xev") { |_, c, r| results << r; stat = c.stat; nil }
      loop.mkdir(Xev::Completion.new, "/") { |_, _, r| results << r; nil }
      loop.run
      results.map(&.errno.not_nil!).sort_by(&.value).should eq [Errno::ENOENT, Errno::ENOENT, Errno::EEXIST].sort_by(&.value)
      stat.should be_nil
      loop.close
    end

    it "rejects paths with null bytes" do
      loop = Xev::Loop.new(kind)
      expect_raises(ArgumentError) { loop.open(Xev::Completion.new, "a\0b") { nil } }
      loop.close
    end

    it "stats a symlink without following it" do
      loop = Xev::Loop.new(kind)
      dir = temp_dir
      link = File.join(dir, "link")
      File.symlink("/", link)
      stats = [] of Xev::Stat?
      loop.stat(Xev::Completion.new, link, follow_symlinks: false) { |_, c, _| stats << c.stat; nil }
      loop.run
      stats.first.not_nil!.symlink?.should be_true
      FileUtils.rm_rf(dir)
      loop.close
    end

    it "stats twice with one completion" do
      loop = Xev::Loop.new(kind)
      dir = temp_dir
      small = File.join(dir, "small")
      large = File.join(dir, "large")
      File.write(small, "x")
      File.write(large, "x" * 100)
      c = Xev::Completion.new
      sizes = [] of UInt64
      loop.stat(c, small) do |l, c, _|
        sizes << c.stat.not_nil!.size
        l.stat(c, large) { |_, c, _| sizes << c.stat.not_nil!.size; nil }
        nil
      end
      loop.run
      sizes.should eq [1_u64, 100_u64]
      FileUtils.rm_rf(dir)
      loop.close
    end
  end
end

describe "splice and sendfile" do
  each_backend do |kind|
    it "splices a file into a pipe" do
      loop = Xev::Loop.new(kind)
      dir = temp_dir
      path = File.join(dir, "data")
      File.write(path, "0123456789")
      file = File.open(path)
      reader, writer = IO.pipe
      result = nil
      loop.splice(Xev::Completion.new, file.fd, writer.fd, 6, offset_in: 2) { |_, _, r| result = r; nil }
      loop.run
      result.not_nil!.value.should eq 6
      buffer = Bytes.new(6)
      reader.read_fully(buffer)
      String.new(buffer).should eq "234567"
      file.close
      reader.close
      writer.close
      FileUtils.rm_rf(dir)
      loop.close
    end

    it "sends a file to a socket" do
      loop = Xev::Loop.new(kind)
      dir = temp_dir
      path = File.join(dir, "data")
      File.write(path, "sendfile payload")
      file = File.open(path)
      a, b = Xev::UNIX.pair
      result = nil
      loop.sendfile(Xev::Completion.new, a.fd, file.fd, 7, offset: 9) { |_, _, r| result = r; nil }
      loop.run
      result.not_nil!.value.should eq 7
      buffer = Bytes.new(7)
      LibC.read(b.fd, buffer, 7).should eq 7
      String.new(buffer).should eq "payload"
      file.close
      LibC.close(a.fd)
      LibC.close(b.fd)
      FileUtils.rm_rf(dir)
      loop.close
    end
  end
end

describe "thread pool work and hooks" do
  each_backend do |kind|
    it "runs work on the pool and delivers its value" do
      loop = Xev::Loop.new(kind)
      threads = [] of Thread
      lock = Thread::Mutex.new
      results = [] of Int32
      3.times do |i|
        loop.work(Xev::Completion.new, -> { lock.synchronize { threads << Thread.current }; i * 10 }) { |_, _, r| results << r.value; nil }
      end
      loop.run
      results.sort.should eq [0, 10, 20]
      threads.none?(Thread.current).should be_true
      loop.close
    end

    it "runs prepare and check hooks around each iteration" do
      loop = Xev::Loop.new(kind)
      events = [] of Symbol
      prepare = Xev::Completion.new
      check = Xev::Completion.new
      loop.prepare(prepare) { events << :prepare; Xev::Action::Rearm }
      loop.check(check) { events << :check; Xev::Action::Rearm }
      fire = uninitialized Proc(Int32, Nil)
      fire = ->(n : Int32) do
        loop.timer(Xev::Completion.new, 2.milliseconds) do |l, _, _|
          events << :timer
          if n < 3
            fire.call(n + 1)
          else
            l.delete(prepare)
            l.delete(check)
          end
          nil
        end
        nil
      end
      fire.call(1)
      loop.run
      events.first.should eq :prepare
      events.should contain :timer
      (events.index(:check).not_nil! > events.index(:prepare).not_nil!).should be_true
      prepare.state.dead?.should be_true
      check.state.dead?.should be_true
      loop.close
    end

    it "keeps the loop spinning while an idle hook is active" do
      loop = Xev::Loop.new(kind)
      count = 0
      loop.idle(Xev::Completion.new) do
        count += 1
        count < 100 ? Xev::Action::Rearm : nil
      end
      loop.run
      count.should eq 100
      loop.close
    end

    it "refuses to cancel a hook" do
      loop = Xev::Loop.new(kind)
      hook = Xev::Completion.new
      loop.prepare(hook) { Xev::Action::Rearm }
      expect_raises(ArgumentError) { loop.cancel(hook, Xev::Completion.new) { nil } }
      loop.delete(hook)
      loop.close
    end

    it "skips a hook an earlier hook reused for a timer" do
      loop = Xev::Loop.new(kind)
      events = [] of Symbol
      second = Xev::Completion.new
      loop.idle(Xev::Completion.new) do |l, _, _|
        events << :first
        l.delete(second)
        l.timer(second, 1.millisecond) { events << :timer; nil }
        nil
      end
      loop.idle(second) { events << :second; nil }
      loop.run
      events.should eq [:first, :timer]
      loop.close
    end

    it "skips a hook an earlier hook moved to another list" do
      loop = Xev::Loop.new(kind)
      events = [] of Symbol
      second = Xev::Completion.new
      loop.prepare(Xev::Completion.new) do |l, _, _|
        events << :first
        l.delete(second)
        l.check(second) { events << :check; nil }
        nil
      end
      loop.prepare(second) { events << :second; nil }
      loop.check(Xev::Completion.new) { events << :checks; nil }
      loop.timer(Xev::Completion.new, 1.millisecond) { nil }
      loop.run
      events.should eq [:first, :checks, :check]
      loop.close
    end
  end
end

describe "registered files and buffers" do
  each_backend do |kind|
    it "reads and writes through registered fds and buffers" do
      loop = Xev::Loop.new(kind)
      # Raw fds: the loop closes the read end, which an IO would close again.
      fds = uninitialized StaticArray(Int32, 2)
      LibC.pipe2(fds, LibC::O_NONBLOCK | LibC::O_CLOEXEC).should eq 0
      reader, writer = fds.map { |fd| Xev::File.new(fd) }
      outbuf = Bytes.new(32)
      inp = Bytes.new(32)
      registered = loop.register_fd(reader.fd) && loop.register_fd(writer.fd)
      registered.should eq(kind.io_uring?)
      loop.register_buffers([outbuf, inp]).should eq(kind.io_uring?)
      "registered".to_slice.copy_to(outbuf)
      got = nil
      loop.write(Xev::Completion.new, writer.fd, outbuf[0, 10]) do |l, _, r|
        r.value.should eq 10
        l.read(Xev::Completion.new, reader.fd, inp) { |_, _, r| got = String.new(inp[0, r.value]); nil }
        nil
      end
      loop.run
      got.should eq "registered"
      loop.unregister_fd(writer.fd).should eq(kind.io_uring?)
      loop.unregister_buffers
      closed = nil
      loop.close(Xev::Completion.new, reader.fd) { |_, _, r| closed = r; nil }
      loop.run
      closed.not_nil!.ok?.should be_true
      loop.unregister_fd(reader.fd).should be_false
      LibC.close(writer.fd)
      loop.close
    end

    it "turns busy polling on and off" do
      loop = Xev::Loop.new(kind)
      supported = loop.busy_poll(50.microseconds, prefer: true)
      supported.should be_false unless kind.io_uring?
      loop.busy_poll(nil).should eq supported
      loop.timer(Xev::Completion.new, 1.millisecond) { nil }
      loop.run
      loop.close
    end

    it "batches waits without stalling a lone completion" do
      loop = Xev::Loop.new(kind)
      supported = loop.batch_wait(8, 2.milliseconds)
      supported.should be_false unless kind.io_uring?
      fired = 0
      3.times { |i| loop.timer(Xev::Completion.new, (i + 1).milliseconds) { fired += 1; nil } }
      start = Time.instant
      loop.run
      fired.should eq 3
      (Time.instant - start).should be < 500.milliseconds
      loop.batch_wait(1, Time::Span.zero).should eq supported
      loop.close
    end

    it "keeps running when another thread drives the loop" do
      loop = Xev::Loop.new(kind)
      fired = 0
      loop.timer(Xev::Completion.new, 1.millisecond) { fired += 1; nil }
      loop.run
      Thread.new do
        loop.timer(Xev::Completion.new, 1.millisecond) { fired += 1; nil }
        loop.run
      end.join
      loop.timer(Xev::Completion.new, 1.millisecond) { fired += 1; nil }
      loop.run
      fired.should eq 3
      loop.close
    end
  end
end

describe Xev::UringSetup do
  if Xev::BackendKind::IoUring.available?
    it "runs a loop with the requested setup flags the kernel accepts" do
      {Xev::UringSetup::SingleIssuer, Xev::UringSetup::DeferTaskrun, Xev::UringSetup::SqPoll}.each do |setup|
        loop = Xev::Loop.new(:io_uring, setup: setup)
        (loop.uring_setup & ~(setup | Xev::UringSetup::SingleIssuer)).none?.should be_true
        reader, writer = IO.pipe
        writer.write("x".to_slice)
        fired = false
        loop.timer(Xev::Completion.new, 1.millisecond) do |l, _, _|
          l.read(Xev::Completion.new, reader.fd, Bytes.new(1)) { |_, _, r| fired = r.value == 1; nil }
          nil
        end
        loop.run
        fired.should be_true
        reader.close
        writer.close
        loop.close
      end
    end

    it "runs a single-issuer loop on a runner thread" do
      runner = Xev::Runner.new(:io_uring, setup: :defer_taskrun)
      runner.timer(1.millisecond).trigger.should eq Xev::TimerTrigger::Expiration
      runner.close
    end
  end
end

describe "interval timers" do
  each_backend do |kind|
    it "fires every period until the callback stops it" do
      loop = Xev::Loop.new(kind)
      ticks = [] of Time::Span
      start = loop.now
      loop.interval(Xev::Completion.new, 5.milliseconds) do |l, _, r|
        r.ok?.should be_true
        ticks << l.now - start
        ticks.size < 4 ? Xev::Action::Rearm : nil
      end
      loop.run
      ticks.size.should eq 4
      ticks.last.should be >= 20.milliseconds
      ticks.last.should be < 200.milliseconds
      loop.close
    end

    it "skips ticks a busy callback missed" do
      loop = Xev::Loop.new(kind)
      ticks = 0
      start = loop.now
      loop.interval(Xev::Completion.new, 2.milliseconds) do |l, _, _|
        ticks += 1
        if ticks == 1
          Thread.sleep(11.milliseconds)
          l.update_now
        end
        ticks < 2 ? Xev::Action::Rearm : nil
      end
      loop.run
      (loop.now - start).should be >= 12.milliseconds
      ticks.should eq 2
      loop.close
    end

    it "stops on cancel" do
      loop = Xev::Loop.new(kind)
      c = Xev::Completion.new
      result = nil
      loop.interval(c, 1.second) { |_, _, r| result = r; r.canceled? ? nil : Xev::Action::Rearm }
      loop.cancel(c, Xev::Completion.new) { nil }
      loop.run
      result.not_nil!.canceled?.should be_true
      loop.close
    end

    it "rejects a period that is not positive" do
      loop = Xev::Loop.new(kind)
      expect_raises(ArgumentError) { loop.interval(Xev::Completion.new, Time::Span.zero) { nil } }
      loop.close
    end
  end
end
