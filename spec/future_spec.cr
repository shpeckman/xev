require "./spec_helper"

describe Xev::Future do
  it "returns the block's value" do
    future = Xev.async { 1 + 1 }
    future.await.should eq 2
    future.done?.should be_true
    future.failed?.should be_false
  end

  it "raises the block's exception from await" do
    future = Xev.async { raise ArgumentError.new("boom"); 1 }
    expect_raises(ArgumentError, "boom") { future.await }
    future.failed?.should be_true
  end

  it "runs futures concurrently" do
    started = Time.instant
    futures = Array.new(3) { |i| Xev.async { sleep 30.milliseconds; i } }
    futures.map(&.await).should eq [0, 1, 2]
    (Time.instant - started).should be < 90.milliseconds
  end

  it "lets several fibers await one future" do
    future = Xev::Future(String).new
    results = Channel(String).new
    3.times { spawn { results.send(future.await) } }
    Fiber.yield
    future.resolve("hi").should be_true
    Array.new(3) { results.receive }.should eq ["hi"] * 3
  end

  it "keeps the first completion" do
    future = Xev::Future(Int32).new
    future.resolve(1).should be_true
    future.resolve(2).should be_false
    future.reject(Exception.new).should be_false
    future.await.should eq 1
  end

  it "times out await" do
    future = Xev::Future(Int32).new
    expect_raises(Xev::Future::TimeoutError) { future.await(10.milliseconds) }
    future.done?.should be_false
    future.resolve(5)
    future.await(10.milliseconds).should eq 5
  end

  it "reports the value without waiting" do
    future = Xev::Future(Int32).new
    future.value?.should be_nil
    future.resolve(3)
    future.value?.should eq 3
    Xev::Future(Int32).rejected(KeyError.new).failed?.should be_true
    Xev::Future.resolved(:ok).await.should eq :ok
  end

  it "cannot cancel a plain future" do
    Xev.async { 1 }.cancel.should be_false
  end

  describe ".all" do
    it "resolves to the values in order once all resolved" do
      futures = Array.new(3) { Xev::Future(Int32).new }
      all = Xev::Future.all(futures)
      futures[2].resolve(2)
      futures[0].resolve(0)
      all.done?.should be_false
      futures[1].resolve(1)
      all.await.should eq [0, 1, 2]
      typeof(all).should eq Xev::Future(Array(Int32))
    end

    it "keeps each future's type in a tuple" do
      count = Xev.async { sleep 5.milliseconds; 1 }
      name = Xev::Future.resolved("one")
      all = Xev::Future.all(count, name)
      typeof(all).should eq Xev::Future(Tuple(Int32, String))
      all.await.should eq({1, "one"})
    end

    it "fails with the first exception" do
      a = Xev::Future(Int32).new
      b = Xev::Future(Int32).new
      all = Xev::Future.all(a, b)
      b.reject(KeyError.new("b"))
      a.reject(ArgumentError.new("a"))
      expect_raises(KeyError, "b") { all.await }
    end

    it "resolves at once without futures" do
      Xev::Future.all([] of Xev::Future(Int32)).await.should eq [] of Int32
    end

    it "awaits futures of several fibers together" do
      started = Time.instant
      futures = Array.new(3) { |i| Xev.async { sleep 30.milliseconds; i } }
      Xev::Future.all(futures).await(1.second).sum.should eq 3
      (Time.instant - started).should be < 90.milliseconds
    end
  end

  describe ".any" do
    it "resolves to the first value" do
      slow = Xev::Future(Int32).new
      fast = Xev::Future(Int32).new
      any = Xev::Future.any([slow, fast])
      fast.resolve(2)
      slow.resolve(1)
      any.await.should eq 2
    end

    it "skips failures while another may still resolve" do
      a = Xev::Future(Int32).new
      b = Xev::Future(String).new
      any = Xev::Future.any(a, b)
      typeof(any).should eq Xev::Future(Int32 | String)
      a.reject(KeyError.new)
      any.done?.should be_false
      b.resolve("b")
      any.await.should eq "b"
    end

    it "fails with the last exception once all failed" do
      a = Xev::Future(Int32).new
      b = Xev::Future(Int32).new
      any = Xev::Future.any(a, b)
      a.reject(KeyError.new)
      b.reject(ArgumentError.new("last"))
      expect_raises(ArgumentError, "last") { any.await }
    end

    it "needs a future" do
      expect_raises(ArgumentError) { Xev::Future.any([] of Xev::Future(Int32)) }
    end
  end

  describe "#then" do
    it "transforms the value once it resolves" do
      source = Xev::Future(String).new
      size = source.then(&.bytesize)
      size.done?.should be_false
      source.resolve("four")
      size.await.should eq 4
      typeof(size).should eq Xev::Future(Int32)
    end

    it "runs at once on a complete future" do
      Xev::Future.resolved(2).then { |n| n * 3 }.value?.should eq 6
    end

    it "passes on failures of the source and the block" do
      failed = Xev::Future(Int32).rejected(KeyError.new("k")).then(&.to_s)
      expect_raises(KeyError, "k") { failed.await }
      raised = Xev::Future.resolved(1).then { |n| raise ArgumentError.new("x") if n == 1; n }
      expect_raises(ArgumentError, "x") { raised.await }
    end

    it "runs blocks in the order they were added" do
      source = Xev::Future(Int32).new
      order = [] of Int32
      3.times { |i| source.then { order << i } }
      source.resolve(0)
      order.should eq [0, 1, 2]
    end

    it "resolves from futures completed on other threads" do
      sources = Array.new(100) { Xev::Future(Int32).new }
      sum = Xev::Future.all(sources.map(&.then { |n| n * 2 }))
      thread = Thread.new { sources.each_with_index { |f, i| f.resolve(i) } }
      sum.await(5.seconds).sum.should eq 9900
      thread.join
    end
  end

  each_backend do |kind|
    it "runs runner operations and cancels them" do
      runner = Xev::Runner.new(kind)
      reader, writer = IO.pipe
      waiting = runner.async { runner.read(reader.fd, Bytes.new(4)) }
      sleep 10.milliseconds
      waiting.cancel.should be_true
      waiting.await.canceled?.should be_true
      waiting.cancel.should be_false

      done = runner.async { runner.timer(1.millisecond).trigger }
      done.await.should eq Xev::TimerTrigger::Expiration
      runner.close
      reader.close
      writer.close
    end

    it "cancels the futures a combined future waits on" do
      runner = Xev::Runner.new(kind)
      timers = Array.new(2) { runner.async { runner.timer(10.seconds).trigger } }
      any = Xev::Future.any(timers).then(&.to_s)
      sleep 10.milliseconds
      any.cancel.should be_true
      any.await.should eq "Cancel"
      Xev::Future.all(timers).await.should eq [Xev::TimerTrigger::Cancel] * 2
      any.cancel.should be_false
      runner.close
    end

    it "awaits runner operations together" do
      runner = Xev::Runner.new(kind)
      reader, writer = IO.pipe
      read = runner.async { runner.read(reader.fd, Bytes.new(4)).value }
      timer = runner.async { runner.timer(5.milliseconds).trigger }
      writer.write("ping".to_slice)
      Xev::Future.all(read, timer).await(1.second).should eq({4, Xev::TimerTrigger::Expiration})
      runner.close
      reader.close
      writer.close
    end
  end
end
