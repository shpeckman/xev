require "./spec_helper"

describe Xev::Runner do
  each_backend do |kind|
    it "runs operations from several fibers at once" do
      runner = Xev::Runner.new(kind)
      started = Time.instant
      done = Channel(Xev::TimerTrigger).new
      3.times { spawn { done.send(runner.timer(30.milliseconds).trigger) } }
      triggers = Array.new(3) { done.receive }
      triggers.should eq [Xev::TimerTrigger::Expiration] * 3
      (Time.instant - started).should be < 90.milliseconds
      runner.close
    end

    it "times out the operations of a block after its deadline" do
      runner = Xev::Runner.new(kind)
      reader, writer = IO.pipe
      buffer = Bytes.new(4)
      started = Time.instant
      results = runner.deadline(30.milliseconds) do
        first = runner.read(reader.fd, buffer)
        {first, runner.read(reader.fd, buffer)}
      end
      results.map(&.timed_out?).should eq({true, true})
      (Time.instant - started).should be < 1.second
      spawn { runner.write(writer.fd, "ping".to_slice) }
      runner.read(reader.fd, buffer).value.should eq 4
      runner.close
      reader.close
      writer.close
    end

    it "keeps an inner deadline within the outer one" do
      runner = Xev::Runner.new(kind)
      reader, writer = IO.pipe
      buffer = Bytes.new(4)
      started = Time.instant
      inner = runner.deadline(30.milliseconds) do
        runner.deadline(10.seconds) { runner.read(reader.fd, buffer) }
      end
      inner.timed_out?.should be_true
      (Time.instant - started).should be < 1.second
      runner.deadline(1.second) { runner.timer(1.millisecond).trigger }.should eq Xev::TimerTrigger::Expiration
      runner.close
      reader.close
      writer.close
    end

    it "waits for every fiber of a scope" do
      runner = Xev::Runner.new(kind)
      finished = Atomic(Int32).new(0)
      value = runner.scope do |s|
        3.times { s.async { runner.timer(10.milliseconds); finished.add(1) } }
        :done
      end
      value.should eq :done
      finished.get.should eq 3
      runner.close
    end

    it "cancels the other fibers of a scope when one fails and raises its error" do
      runner = Xev::Runner.new(kind)
      reader, writer = IO.pipe
      buffer = Bytes.new(4)
      results = Channel(Xev::Result).new(2)
      started = Time.instant
      expect_raises(Exception, "boom") do
        runner.scope do |s|
          s.async { results.send(runner.read(reader.fd, buffer)) }
          s.async do
            runner.timer(10.milliseconds)
            raise "boom"
          end
          results.send(runner.read(reader.fd, buffer))
        end
      end
      2.times { results.receive.canceled?.should be_true }
      (Time.instant - started).should be < 1.second
      spawn { runner.write(writer.fd, "ping".to_slice) }
      runner.read(reader.fd, buffer).value.should eq 4
      runner.close
      reader.close
      writer.close
    end

    it "cancels the fibers a scope starts after it failed" do
      runner = Xev::Runner.new(kind)
      reader, writer = IO.pipe
      buffer = Bytes.new(4)
      late = nil
      expect_raises(Exception, "first") do
        runner.scope do |s|
          s.async { raise "first" }
          runner.timer(10.milliseconds)
          late = s.async { runner.read(reader.fd, buffer) }
        end
      end
      late.not_nil!.await.canceled?.should be_true
      runner.close
      reader.close
      writer.close
    end

    it "times out the operations of a scope" do
      runner = Xev::Runner.new(kind)
      reader, writer = IO.pipe
      buffer = Bytes.new(4)
      started = Time.instant
      results = runner.scope(timeout: 30.milliseconds) do |s|
        child = s.async { runner.read(reader.fd, buffer) }
        {runner.read(reader.fd, buffer), child.await}
      end
      results.map(&.timed_out?).should eq({true, true})
      (Time.instant - started).should be < 1.second
      runner.close
      reader.close
      writer.close
    end

    it "cancels a scope without raising" do
      runner = Xev::Runner.new(kind)
      reader, writer = IO.pipe
      buffer = Bytes.new(4)
      result = runner.scope do |s|
        child = s.async do
          r = runner.read(reader.fd, buffer)
          raise "ignored" unless r.ok?
          r
        end
        runner.timer(10.milliseconds)
        s.cancel
        s.canceled?.should be_true
        expect_raises(Exception, "ignored") { child.await }
        runner.read(reader.fd, buffer)
      end
      result.canceled?.should be_true
      runner.close
      reader.close
      writer.close
    end

    it "refuses new fibers once a scope returned" do
      runner = Xev::Runner.new(kind)
      scope = runner.scope { |s| s }
      expect_raises(RuntimeError, "Scope is finished") { scope.async { nil } }
      runner.close
    end

    it "times out a stream read inside a deadline" do
      runner = Xev::Runner.new(kind)
      reader, writer = IO.pipe
      stream = Xev::Stream.new(runner, reader.fd, close_fd: false)
      expect_raises(IO::TimeoutError) { runner.deadline(20.milliseconds) { stream.gets } }
      stream.close
      runner.close
      reader.close
      writer.close
    end

    it "reads what another fiber writes" do
      runner = Xev::Runner.new(kind)
      reader, writer = IO.pipe
      buffer = Bytes.new(4)
      spawn { runner.write(writer.fd, "ping".to_slice) }
      runner.read(reader.fd, buffer).value.should eq 4
      String.new(buffer).should eq "ping"
      runner.close
      reader.close
      writer.close
    end

    it "receives a datagram with the sender's address" do
      runner = Xev::Runner.new(kind)
      receiver = Xev::UDP.new(LOCALHOST)
      receiver.bind(LOCALHOST)
      sender = Xev::UDP.new(LOCALHOST)
      sender.bind(LOCALHOST)
      runner.sendmsg(sender.fd, "hi".to_slice, receiver.local_address).value.should eq 2
      buffer = Bytes.new(8)
      result, address = runner.recvmsg(receiver.fd, buffer)
      result.value.should eq 2
      address.should eq sender.local_address
      runner.close
      LibC.close(receiver.fd)
      LibC.close(sender.fd)
    end

    it "cancels pending operations on close" do
      runner = Xev::Runner.new(kind)
      reader, writer = IO.pipe
      result = Channel(Xev::Result).new
      spawn { result.send(runner.read(reader.fd, Bytes.new(1))) }
      sleep 10.milliseconds
      runner.close
      result.receive.canceled?.should be_true
      runner.closed?.should be_true
      expect_raises(RuntimeError, "Runner is closed") { runner.timer(1.millisecond) }
      reader.close
      writer.close
    end

    it "spins for the next operation" do
      runner = Xev::Runner.new(kind, spin: 20.microseconds)
      reader, writer = IO.pipe
      buffer = Bytes.new(4)
      100.times do
        runner.write(writer.fd, "ping".to_slice).value.should eq 4
        runner.read(reader.fd, buffer).value.should eq 4
      end
      # Once the spin ran out, an operation wakes the thread in the kernel.
      sleep 5.milliseconds
      runner.timer(1.millisecond).trigger.should eq Xev::TimerTrigger::Expiration
      done = Channel(Nil).new
      8.times do
        spawn do
          50.times { runner.write(writer.fd, "pong".to_slice) }
          done.send(nil)
        end
      end
      8.times { done.receive }
      total = 0
      while total < 8 * 50 * 4
        total += runner.read(reader.fd, Bytes.new(64)).value
      end
      total.should eq 8 * 50 * 4
      pending = Channel(Xev::Result).new
      spawn { pending.send(runner.read(reader.fd, buffer)) }
      sleep 5.milliseconds
      runner.close
      pending.receive.canceled?.should be_true
      reader.close
      writer.close
    end
  end
end
