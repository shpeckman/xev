# Arms many timers with staggered deadlines and measures dispatch.
#
#     crystal run --release bench/million_timers.cr -- [auto|io_uring|epoll] [count]
#
# As in libxev, every 1000 timers fire 1 ms later than the previous 1000, so
# dispatch cannot finish before the last deadline. "behind schedule" is how
# long after that deadline the last callback ran.
require "../src/xev"

kind = Xev::BackendKind.parse(ARGV[0]? || "auto")
count = (ARGV[1]? || "1000000").to_i

loop = Xev::Loop.new(kind, entries: 4096)
completions = Array.new(count) { Xev::Completion.new }
fired = 0
callback = Xev::Callback.new { fired += 1; nil }

# Deadlines count from the loop's cached time; refresh it so the time spent
# allocating the completions does not move them into the past.
loop.update_now
before_all = Time.instant
timeout = 1
completions.each_with_index do |c, i|
  timeout += 1 if i % 1000 == 0
  loop.timer(c, timeout.milliseconds, &callback)
end
before_run = Time.instant
loop.run
after_run = Time.instant
loop.close

raise "fired #{fired} of #{count}" unless fired == count
puts "#{loop.backend}: #{count} timers"
puts "%.2f seconds total" % (after_run - before_all).total_seconds
puts "%.2f seconds init" % (before_run - before_all).total_seconds
puts "%.2f seconds dispatch" % (after_run - before_run).total_seconds
puts "%.3f seconds behind schedule" % ((after_run - before_all) - timeout.milliseconds).total_seconds
