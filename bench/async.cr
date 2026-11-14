# Bounces a wakeup between the main loop and the loop of each worker thread
# through two `Async`s and reports round trips per second.
#
#     crystal run --release bench/async.cr -- [auto|io_uring|epoll] [threads] [pings]
require "../src/xev"

kind = Xev::BackendKind.parse(ARGV[0]? || "auto")
threads = (ARGV[1]? || "1").to_i
pings = (ARGV[2]? || "1000000").to_i

class Worker
  getter main_async = Xev::Async.new
  getter worker_async = Xev::Async.new
  property main_sent = 0
  property worker_sent = 0

  def initialize(kind : Xev::BackendKind, @pings : Int32)
    @loop = Xev::Loop.new(kind)
  end

  def run : Nil
    @main_async.notify
    @worker_async.wait(@loop, Xev::Completion.new) do
      @main_async.notify
      @worker_sent += 1
      @worker_sent >= @pings ? nil : Xev::Action::Rearm
    end
    @loop.run
    raise "worker sent #{@worker_sent} of #{@pings}" if @worker_sent < @pings
    @loop.close
  end
end

loop = Xev::Loop.new(kind)
workers = Array.new(threads) { Worker.new(kind, pings) }
workers.each do |w|
  w.main_async.wait(loop, Xev::Completion.new) do
    w.worker_async.notify
    w.main_sent += 1
    w.main_sent >= pings ? nil : Xev::Action::Rearm
  end
end

start = Time.instant
running = workers.map { |w| Thread.new { w.run } }
loop.run
running.each(&.join)
elapsed = (Time.instant - start).total_seconds
loop.close
workers.each do |w|
  w.main_async.close
  w.worker_async.close
end

puts "#{loop.backend}: async#{threads}: %.2f seconds (%.2f/sec)" % {elapsed, pings / elapsed}
