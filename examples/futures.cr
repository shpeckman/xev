require "../src/xev"

# Futures: `crystal run examples/futures.cr`. Three timers run at once, so
# this takes about 300ms rather than 600ms; the fourth is canceled.

runner = Xev::Runner.new
started = Time.instant

futures = [100, 200, 300].map do |ms|
  runner.async { runner.timer(ms.milliseconds); ms }
end
slow = runner.async { runner.timer(10.seconds).trigger }

puts "waited for #{Xev::Future.all(futures).then(&.sum).await}ms of timers"
slow.cancel
puts "slow timer: #{slow.await}"
puts "elapsed: #{(Time.instant - started).total_milliseconds.round}ms"
runner.close
