require "../src/xev"

loop = Xev::Loop.new
ticks = 0
loop.timer(Xev::Completion.new, 100.milliseconds) do |_, _, result|
  ticks += 1
  puts "tick #{ticks} (#{result.trigger})"
  ticks < 5 ? Xev::Action::Rearm : nil
end
loop.run
puts "backend: #{loop.backend}"
loop.close
