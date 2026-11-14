# Wakes one loop from several threads as fast as possible and counts the
# callbacks; notifications coalesce, so callbacks are fewer than notifies.
#
#     crystal run --release bench/async_pummel.cr -- [auto|io_uring|epoll] [threads] [notifies]
require "../src/xev"

kind = Xev::BackendKind.parse(ARGV[0]? || "auto")
threads = (ARGV[1]? || "1").to_i
notifies = (ARGV[2]? || "1000000").to_i

loop = Xev::Loop.new(kind)
async = Xev::Async.new
remaining = Atomic(Int32).new(threads)
callbacks = 0

async.wait(loop, Xev::Completion.new) do
  callbacks += 1
  remaining.get == 0 ? nil : Xev::Action::Rearm
end

start = Time.instant
workers = Array.new(threads) do
  Thread.new do
    notifies.times { async.notify }
    remaining.sub(1)
    async.notify
  end
end
loop.run
workers.each(&.join)
elapsed = (Time.instant - start).total_seconds
async.close
loop.close

puts "#{loop.backend}: async_pummel_#{threads}: #{callbacks} callbacks for #{threads * notifies} notifies in %.2f seconds (%.2f callbacks/sec)" % {elapsed, callbacks / elapsed}
