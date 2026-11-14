# Sends datagrams from one UDP socket to another as fast as possible and
# reports frames per second sent and received; the kernel drops what the
# receiver does not keep up with.
#
#     crystal run --release bench/udp_pummel.cr -- [auto|io_uring|epoll] [packets]
require "../src/xev"

kind = Xev::BackendKind.parse(ARGV[0]? || "auto")
packets = (ARGV[1]? || "1000000").to_i

EXPECTED = "RANG TANG DING DONG I AM THE JAPANESE SANDMAN".to_slice

loop = Xev::Loop.new(kind, entries: 4096)
any = Socket::IPAddress.new("127.0.0.1", 0)
receiver = Xev::UDP.new(any)
receiver.bind(any)
address = receiver.local_address
sender = Xev::UDP.new(address)

received = 0
buffer = Bytes.new(65536)
receiver.read(loop, Xev::Completion.new, buffer) do |_, _, r|
  next if r.eof? || !r.ok?
  raise "unexpected data" unless buffer[0, r.value] == EXPECTED
  received += 1
  Xev::Action::Rearm
end

sent = 0
remaining = packets
sender.write(loop, Xev::Completion.new, EXPECTED, address) do |l, _, r|
  r.value
  if remaining == 0
    l.stop
    next
  end
  remaining -= 1
  sent += 1
  Xev::Action::Rearm
end

start = Time.instant
loop.run
elapsed = (Time.instant - start).total_seconds
loop.close

puts "#{loop.backend}: udp_pummel_1v1: %.0f f/s received, %.0f f/s sent, %d received, %d sent in %.1f sec" %
     {received / elapsed, sent / elapsed, received, sent, elapsed}
