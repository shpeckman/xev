require "./spec_helper"
require "file_utils"

private def pipe_pair : {IO::FileDescriptor, IO::FileDescriptor}
  IO.pipe(read_blocking: false, write_blocking: false)
end

# Hands *io*'s descriptor over to the loop, which closes it: the finalizer
# must not close the number again once the kernel reuses it.
private def handed_over(io : IO::FileDescriptor) : Int32
  io.close_on_finalize = false
  io.fd
end

describe "vectored I/O" do
  each_backend do |kind|
    it "writes and reads several buffers in order" do
      loop = Xev::Loop.new(kind)
      reader, writer = pipe_pair
      written = nil
      loop.writev(Xev::Completion.new, writer.fd, [Bytes[1, 2], Bytes.empty, Bytes[3, 4, 5]]) { |_, _, r| written = r.value; nil }
      loop.run
      written.should eq 5
      a, b = Bytes.new(2), Bytes.new(8)
      read = nil
      loop.readv(Xev::Completion.new, reader.fd, [a, b]) { |_, _, r| read = r.value; nil }
      loop.run
      read.should eq 5
      a.to_a.should eq [1, 2]
      b[0, 3].to_a.should eq [3, 4, 5]
      loop.close
      reader.close
      writer.close
    end

    it "reads and writes a file at an offset and reuses the completion" do
      loop = Xev::Loop.new(kind)
      dir = File.tempname("xev-spec")
      Dir.mkdir(dir)
      file = File.open(File.join(dir, "v"), "w+")
      file.print "0123456789"
      file.flush
      c = Xev::Completion.new
      loop.writev(c, file.fd, ["ab".to_slice, "cd".to_slice], offset: 2_i64) { nil }
      loop.run
      head, tail = Bytes.new(3), Bytes.new(3)
      loop.readv(c, file.fd, [head, tail], offset: 1_i64) { nil }
      loop.run
      String.new(head).should eq "1ab"
      String.new(tail).should eq "cd6"
      loop.close
      file.close
      FileUtils.rm_rf(dir)
    end

    it "reports end of file" do
      loop = Xev::Loop.new(kind)
      reader, writer = pipe_pair
      writer.close
      eof = nil
      loop.readv(Xev::Completion.new, reader.fd, [Bytes.new(4)]) { |_, _, r| eof = r.eof?; nil }
      loop.run
      eof.should be_true
      loop.close
      reader.close
    end
  end
end

describe "Loop#chain" do
  each_backend do |kind|
    it "runs operations one after another" do
      loop = Xev::Loop.new(kind)
      reader, writer = pipe_pair
      buffer = Bytes.new(3)
      order = [] of String
      loop.chain do
        loop.write(Xev::Completion.new, writer.fd, "abc".to_slice) { order << "write"; nil }
        loop.read(Xev::Completion.new, reader.fd, buffer) { order << "read"; nil }
        loop.timer(Xev::Completion.new, 1.millisecond) { order << "timer"; nil }
        loop.noop(Xev::Completion.new) { order << "noop"; nil }
      end
      loop.run
      order.should eq %w(write read timer noop)
      String.new(buffer).should eq "abc"
      loop.close
      reader.close
      writer.close
    end

    it "cancels the rest of the chain once an operation fails" do
      loop = Xev::Loop.new(kind)
      errors = [] of Errno?
      loop.chain do
        loop.write(Xev::Completion.new, -1, "x".to_slice) { |_, _, r| errors << r.errno; nil }
        loop.noop(Xev::Completion.new) { |_, _, r| errors << r.errno; nil }
        loop.timer(Xev::Completion.new, 1.millisecond) { |_, _, r| errors << r.errno; nil }
      end
      loop.run
      errors.should eq [Errno::EBADF, Errno::ECANCELED, Errno::ECANCELED]
      loop.close
    end

    it "treats a short read as a failure" do
      loop = Xev::Loop.new(kind)
      reader, writer = pipe_pair
      writer.write("ab".to_slice)
      results = [] of Int32
      loop.chain do
        loop.read(Xev::Completion.new, reader.fd, Bytes.new(8)) { |_, _, r| results << r.value; nil }
        loop.noop(Xev::Completion.new) { |_, _, r| results << -r.errno.not_nil!.value; nil }
      end
      loop.run
      results.should eq [2, -Errno::ECANCELED.value]
      loop.close
      reader.close
      writer.close
    end

    it "cancels a chained operation that has not started" do
      loop = Xev::Loop.new(kind)
      reader, writer = pipe_pair
      second = Xev::Completion.new
      third = nil
      second_result = nil
      loop.chain do
        loop.read(Xev::Completion.new, reader.fd, Bytes.new(1)) { nil }
        loop.timer(second, 1.millisecond) { |_, _, r| second_result = r.errno; nil }
        loop.noop(Xev::Completion.new) { |_, _, r| third = r.errno; nil }
      end
      cancel_result = nil
      loop.cancel(second, Xev::Completion.new) { |_, _, r| cancel_result = r.ok?; nil }
      loop.run(:no_wait)
      writer.write("x".to_slice)
      loop.run
      second_result.should eq Errno::ECANCELED
      third.should eq Errno::ECANCELED
      cancel_result.should be_true
      loop.close
      reader.close
      writer.close
    end

    it "deletes a chained operation without running its callback" do
      loop = Xev::Loop.new(kind)
      reader, writer = pipe_pair
      second = Xev::Completion.new
      ran = false
      after = nil
      loop.chain do
        loop.read(Xev::Completion.new, reader.fd, Bytes.new(1)) { nil }
        loop.timer(second, 1.millisecond) { ran = true; nil }
        loop.noop(Xev::Completion.new) { |_, _, r| after = r.errno; nil }
      end
      loop.delete(second)
      writer.write("x".to_slice)
      loop.run
      ran.should be_false
      second.state.dead?.should be_true
      after.should eq Errno::ECANCELED
      loop.close
      reader.close
      writer.close
    end

    it "cannot cancel an operation the kernel holds behind its predecessor" do
      next unless kind.io_uring?
      loop = Xev::Loop.new(kind)
      reader, writer = pipe_pair
      second = Xev::Completion.new
      results = [] of Int32
      loop.chain do
        loop.read(Xev::Completion.new, reader.fd, Bytes.new(1)) { nil }
        loop.noop(second) { |_, _, r| results << r.raw; nil }
      end
      cancel = nil
      loop.cancel(second, Xev::Completion.new) { |_, _, r| cancel = r.errno; nil }
      loop.run(:no_wait)
      writer.write("x".to_slice)
      loop.run
      cancel.should eq Errno::ENOENT
      results.should eq [0]
      loop.close
      reader.close
      writer.close
    end

    it "submits nothing when the block raises" do
      loop = Xev::Loop.new(kind)
      ran = false
      expect_raises(Exception, "boom") do
        loop.chain do
          loop.noop(Xev::Completion.new) { ran = true; nil }
          raise "boom"
        end
      end
      loop.run
      ran.should be_false
      loop.active.should eq 0
      loop.close
    end

    it "rejects nesting, hooks and multishot operations" do
      loop = Xev::Loop.new(kind)
      expect_raises(ArgumentError, "nested") { loop.chain { loop.chain { } } }
      expect_raises(ArgumentError, "hooks") { loop.chain { loop.idle(Xev::Completion.new) { nil } } }
      expect_raises(ArgumentError, "multishot") do
        loop.chain { loop.accept(Xev::Completion.new, 0, multishot: true) { nil } }
      end
      loop.active.should eq 0
      loop.close
    end

    it "closes a descriptor after the operations chained before it" do
      loop = Xev::Loop.new(kind)
      reader, writer = pipe_pair
      written = nil
      closed = nil
      loop.chain do
        loop.write(Xev::Completion.new, writer.fd, "z".to_slice) { |_, _, r| written = r.value; nil }
        loop.close(Xev::Completion.new, handed_over(writer)) { |_, _, r| closed = r.ok?; nil }
      end
      loop.run
      written.should eq 1
      closed.should be_true
      reader.gets(1).should eq "z"
      loop.close
      reader.close
    end
  end
end

describe "Loop#close on a descriptor" do
  each_backend do |kind|
    it "cancels the operations waiting on it" do
      loop = Xev::Loop.new(kind)
      reader, writer = pipe_pair
      results = [] of Errno?
      loop.read(Xev::Completion.new, reader.fd, Bytes.new(1)) { |_, _, r| results << r.errno; nil }
      loop.poll(Xev::Completion.new, reader.fd) { |_, _, r| results << r.errno; nil }
      loop.run(:no_wait)
      closed = nil
      loop.close(Xev::Completion.new, handed_over(reader)) { |_, _, r| closed = r.ok?; nil }
      loop.run
      results.should eq [Errno::ECANCELED, Errno::ECANCELED]
      closed.should be_true
      loop.close
      writer.close
    end

    it "cancels operations not started yet" do
      loop = Xev::Loop.new(kind)
      reader, writer = pipe_pair
      result = nil
      loop.read(Xev::Completion.new, reader.fd, Bytes.new(1)) { |_, _, r| result = r.errno; nil }
      loop.close(Xev::Completion.new, handed_over(reader)) { nil }
      loop.run
      result.should eq Errno::ECANCELED
      loop.close
      writer.close
    end

    it "leaves operations on other descriptors alone" do
      loop = Xev::Loop.new(kind)
      r1, w1 = pipe_pair
      r2, w2 = pipe_pair
      data = nil
      buffer = Bytes.new(1)
      loop.read(Xev::Completion.new, r1.fd, buffer) { |_, _, r| data = r.value; nil }
      loop.close(Xev::Completion.new, handed_over(r2)) { nil }
      loop.run(:no_wait)
      w1.write("q".to_slice)
      loop.run
      data.should eq 1
      loop.close
      r1.close
      w1.close
      w2.close
    end

    it "stops pending operations when a watcher closes" do
      loop = Xev::Loop.new(kind)
      a, b = Xev::UNIX.pair
      result = nil
      b.read(loop, Xev::Completion.new, Bytes.new(4)) { |_, _, r| result = r.errno; nil }
      loop.run(:no_wait)
      b.close(loop, Xev::Completion.new) { nil }
      loop.run
      result.should eq Errno::ECANCELED
      LibC.close(a.fd)
      loop.close
    end
  end
end

describe "file, socket and futex operations" do
  each_backend do |kind|
    it "truncates and allocates files" do
      loop = Xev::Loop.new(kind)
      dir = File.tempname("xev-spec")
      Dir.mkdir(dir)
      path = File.join(dir, "t")
      io = File.open(path, "w+")
      file = Xev::File.new(io)
      ok = [] of Bool
      file.fallocate(loop, Xev::Completion.new, 0_i64, 8192_i64) { |_, _, r| ok << r.ok?; nil }
      loop.run
      File.size(path).should eq 8192
      file.ftruncate(loop, Xev::Completion.new, 10_i64) { |_, _, r| ok << r.ok?; nil }
      loop.run
      File.size(path).should eq 10
      ok.should eq [true, true]
      io.close
      loop.close
      FileUtils.rm_rf(dir)
    end

    it "creates, binds and listens on a socket" do
      loop = Xev::Loop.new(kind)
      c = Xev::Completion.new
      fd = -1
      loop.socket(c, :inet, :stream, :tcp) { |_, _, r| fd = r.value; nil }
      loop.run
      fd.should be > 0
      (LibC.fcntl(fd, LibC::F_GETFL, 0) & LibC::O_NONBLOCK).should_not eq 0
      results = [] of Bool
      loop.bind(c, fd, LOCALHOST) { |_, _, r| results << r.ok?; nil }
      loop.run
      loop.listen(c, fd) { |_, _, r| results << r.ok?; nil }
      loop.run
      results.should eq [true, true]
      port = Xev::TCP.new(fd).local_address.port
      TCPSocket.new("127.0.0.1", port).close
      LibC.close(fd)
      loop.close
    end

    it "waits on a futex until another thread wakes it" do
      loop = Xev::Loop.new(kind)
      word = Pointer(UInt32).malloc(1)
      result = nil
      loop.futex_wait(Xev::Completion.new, word, 0_u32, timeout: 5.seconds) { |_, _, r| result = r; nil }
      waker = Thread.new do
        Thread.sleep(20.milliseconds)
        Atomic::Ops.store(word, 1_u32, :sequentially_consistent, volatile: true)
        LibC.syscall(LibXev::SYS_FUTEX, word, LibXev::FUTEX_WAKE_PRIVATE, 1)
      end
      loop.run
      waker.join
      r = result.not_nil!
      (r.ok? || r.errno == Errno::EAGAIN).should be_true
      loop.close
    end

    it "fails a futex wait whose word changed and wakes nobody" do
      loop = Xev::Loop.new(kind)
      word = Pointer(UInt32).malloc(1)
      word.value = 3
      results = [] of Int32
      loop.futex_wait(Xev::Completion.new, word, 0_u32) { |_, _, r| results << -r.errno.not_nil!.value; nil }
      loop.run
      loop.futex_wake(Xev::Completion.new, word, 4) { |_, _, r| results << r.value; nil }
      loop.run
      results.should eq [-Errno::EAGAIN.value, 0]
      loop.close
    end

    it "runs the new operations on a runner" do
      runner = Xev::Runner.new(kind)
      reader, writer = pipe_pair
      runner.writev(writer.fd, ["he".to_slice, "llo".to_slice]).value.should eq 5
      buffer = Bytes.new(5)
      runner.readv(reader.fd, [buffer]).value.should eq 5
      String.new(buffer).should eq "hello"
      fd = runner.socket(:inet, :stream).value
      runner.bind(fd, LOCALHOST).ok?.should be_true
      runner.listen(fd).ok?.should be_true
      LibC.close(fd)
      runner.close
      reader.close
      writer.close
    end
  end
end

describe "multishot read" do
  each_backend do |kind|
    it "reads several chunks from a pipe" do
      loop = Xev::Loop.new(kind)
      reader, writer = pipe_pair
      ring = Xev::BufferRing.new(loop, 4, 16)
      chunks = [] of String
      loop.read(Xev::Completion.new, reader.fd, ring, multishot: true) do |_, _, r|
        chunks << String.new(r.buffer.not_nil!) if r.value > 0
        chunks.size < 3 && !r.eof? ? Xev::Action::Rearm : nil
      end
      feeder = Thread.new do
        3.times do |i|
          LibC.write(writer.fd, "c#{i}".to_unsafe, 2)
          Thread.sleep(5.milliseconds)
        end
      end
      loop.run
      feeder.join
      chunks.should eq %w(c0 c1 c2)
      ring.close
      loop.close
      reader.close
      writer.close
    end
  end
end
