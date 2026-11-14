# Bounces "PING\n" between a TCP client and an echo server on one loop and
# reports round trips per second.
#
#     crystal run --release bench/ping_pongs.cr -- [auto|io_uring|epoll] [roundtrips]
require "../src/xev"

kind = Xev::BackendKind.parse(ARGV[0]? || "auto")
roundtrips = (ARGV[1]? || "100000").to_i

PING = "PING\n".to_slice

loop = Xev::Loop.new(kind)
any = Socket::IPAddress.new("127.0.0.1", 0)
server = Xev::TCP.new(any)
server.bind(any)
server.listen
address = server.local_address

server_buffer = Bytes.new(4096)
server.accept(loop, Xev::Completion.new) do |l, _, peer|
  peer = peer.as(Xev::TCP)
  write = Xev::Completion.new
  peer.read(l, Xev::Completion.new, server_buffer) do |l2, _, r|
    next if r.eof? || !r.ok?
    peer.write(l2, write, server_buffer[0, r.value]) { nil }
    Xev::Action::Rearm
  end
  nil
end

client = Xev::TCP.new(address)
client_buffer = Bytes.new(4096)
client_write = Xev::Completion.new
pongs = 0
pending = 0
client.connect(loop, Xev::Completion.new, address) do |l, _, r|
  r.value
  client.write(l, client_write, PING) { nil }
  client.read(l, Xev::Completion.new, client_buffer) do |l2, _, rr|
    pending += rr.value
    while pending >= PING.size
      pending -= PING.size
      pongs += 1
    end
    if pongs >= roundtrips
      l2.stop
      next
    end
    client.write(l2, client_write, PING) { nil } if pending == 0 && client_write.state.dead?
    Xev::Action::Rearm
  end
  nil
end

start = Time.instant
loop.run
elapsed = (Time.instant - start).total_seconds
loop.close

puts "#{loop.backend}: %.2f roundtrips/s" % (pongs / elapsed)
puts "%.2f seconds total" % elapsed
