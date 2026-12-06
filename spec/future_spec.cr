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
  end
end
