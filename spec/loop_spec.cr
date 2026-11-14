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
  end
end
