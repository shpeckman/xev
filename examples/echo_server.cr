require "../src/xev"

# TCP echo server: `crystal run examples/echo_server.cr`, then
# `nc 127.0.0.1 3131`.

class Connection
  @buffer = Bytes.new(4096)
  @read = Xev::Completion.new
  @write = Xev::Completion.new
  @close = Xev::Completion.new

  def initialize(@socket : Xev::TCP)
  end

  def start(loop : Xev::Loop) : Nil
    @socket.read(loop, @read, @buffer) do |l, _, result|
      if result.ok? && !result.eof?
        @socket.write(l, @write, @buffer[0, result.value]) do |l2|
          start(l2)
          nil
        end
      else
        @socket.close(l, @close) { nil }
      end
      nil
    end
  end
end

address = Socket::IPAddress.new("127.0.0.1", 3131)
loop = Xev::Loop.new
server = Xev::TCP.new(address)
server.bind(address)
server.listen
puts "listening on #{server.local_address} (#{loop.backend})"

server.accept(loop, Xev::Completion.new) do |l, c, client|
  if client.is_a?(Xev::TCP)
    puts "client #{c.address}"
    Connection.new(client).start(l)
  end
  Xev::Action::Rearm
end
loop.run
