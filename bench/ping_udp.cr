# Sends "PING\n" over UDP to its own socket, one datagram in flight, and
# reports round trips per second.
#
#     crystal run --release bench/ping_udp.cr -- [auto|io_uring|epoll] [roundtrips]
require "../src/xev"

kind = Xev::BackendKind.parse(ARGV[0]? || "auto")
roundtrips = (ARGV[1]? || "500000").to_i

class Pinger
  PING = "PING\n".to_slice

  getter pongs = 0
  @state = 0
  @op_count = 0
  @read = Xev::Completion.new
  @write = Xev::Completion.new
  @buffer = Bytes.new(1024)

  def initialize(@udp : Xev::UDP, @address : Socket::IPAddress, @roundtrips : Int32)
  end

  def start(loop : Xev::Loop) : Nil
    @udp.read(loop, @read, @buffer) { |l, _, r| received(l, r) }
    write(loop)
  end

  private def write(loop : Xev::Loop) : Nil
    @udp.write(loop, @write, PING, @address) do |l, _, r|
      r.value
      step(l)
      nil
    end
  end

  # Sends the next ping once both the last write and its pong finished.
  private def step(loop : Xev::Loop) : Nil
    @op_count += 1
    return unless @op_count == 2
    @op_count = 0
    write(loop)
  end

  private def received(loop : Xev::Loop, result : Xev::Result) : Xev::Action?
    @buffer[0, result.value].each do |byte|
      raise "unexpected data" unless byte == PING[@state]
      @state = (@state + 1) % PING.size
      next unless @state == 0
      @pongs += 1
      if @pongs > @roundtrips
        @udp.close(loop, @read) { nil }
        return
      end
      step(loop)
    end
    Xev::Action::Rearm
  end
end

loop = Xev::Loop.new(kind)
any = Socket::IPAddress.new("127.0.0.1", 0)
udp = Xev::UDP.new(any)
udp.bind(any)
pinger = Pinger.new(udp, udp.local_address, roundtrips)
pinger.start(loop)

start = Time.instant
loop.run
elapsed = (Time.instant - start).total_seconds
loop.close

puts "#{loop.backend}: ping_udp1: %.0f roundtrips/s, %.2f seconds" % {pinger.pongs / elapsed, elapsed}
