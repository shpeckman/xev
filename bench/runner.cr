# Compares the cost of one operation on a bare `Loop` with the same
# operation through a `Runner`, awaited from one fiber and from several.
# The operation polls a pipe's write end, which is always ready, so the
# numbers show dispatch overhead rather than kernel work.
#
#     crystal run --release bench/runner.cr -- [auto|io_uring|epoll] [ops] [fibers]
require "../src/xev"

kind = Xev::BackendKind.parse(ARGV[0]? || "auto")
ops = (ARGV[1]? || "200000").to_i
fibers = (ARGV[2]? || "8").to_i
spin = (ARGV[3]? || "0").to_i.microseconds

reader, writer = IO.pipe
fd = writer.fd

def report(label : String, ops : Int32, elapsed : Time::Span) : Float64
  ns = elapsed.total_nanoseconds / ops
  puts "%-16s %8.0f ns/op  %10.0f ops/sec" % {label, ns, ops / elapsed.total_seconds}
  ns
end

loop = Xev::Loop.new(kind)
done = 0
start = Time.instant
loop.poll(Xev::Completion.new, fd, :out) do
  done += 1
  done < ops ? Xev::Action::Rearm : nil
end
loop.run
base = report("loop", ops, Time.instant - start)
backend = loop.backend
loop.close

runner = Xev::Runner.new(kind, spin: spin)
start = Time.instant
ops.times { runner.poll(fd, :out) }
single = report("runner x1", ops, Time.instant - start)

per_fiber = ops // fibers
finished = Channel(Nil).new(fibers)
start = Time.instant
fibers.times do
  spawn do
    per_fiber.times { runner.poll(fd, :out) }
    finished.send(nil)
  end
end
fibers.times { finished.receive }
many = report("runner x#{fibers}", per_fiber * fibers, Time.instant - start)
runner.close

puts "#{backend}: runner overhead %.0f ns/op awaited alone, %.0f ns/op with #{fibers} fibers" % {single - base, many - base}
reader.close
writer.close
