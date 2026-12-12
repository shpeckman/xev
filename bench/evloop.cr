# Measures standard library I/O between fibers: round trips over a pipe pair
# and over a loopback TCP connection. Build it with `-Devloop=xev` to run on
# xev, choosing the backend with XEV_BACKEND, or without the flag for the
# standard event loop.
#
#     crystal build --release -Devloop=xev bench/evloop.cr -o evloop
#     XEV_BACKEND=epoll ./evloop [round_trips]
#
# The first argument may name the backend (auto, io_uring, epoll) for
# `bench/compare.sh`; set XEV_BACKEND to choose it.
require "socket"
{% if flag?("evloop=xev") %}
  require "../src/xev"
{% end %}

args = ARGV.dup
args.shift if args.first?.in?("auto", "io_uring", "epoll")
round_trips = (args[0]? || "100000").to_i

name = {% if flag?("evloop=xev") %}
         "xev #{Crystal::EventLoop.current.as(Xev::EventLoop).backend.to_s.underscore}"
       {% else %}
         "stdlib"
       {% end %}

# Bounces one byte between two fibers *round_trips* times: a writes to b,
# b echoes it back.
def bounce(a_in : IO, a_out : IO, b_in : IO, b_out : IO, round_trips : Int32) : Time::Span
  done = Channel(Nil).new
  spawn do
    byte = Bytes.new(1)
    round_trips.times do
      b_in.read_fully(byte)
      b_out.write(byte)
      b_out.flush
    end
    done.send(nil)
  end
  byte = Bytes[1]
  start = Time.instant
  round_trips.times do
    a_out.write(byte)
    a_out.flush
    a_in.read_fully(byte)
  end
  elapsed = Time.instant - start
  done.receive
  elapsed
end

def report(name : String, kind : String, round_trips : Int32, elapsed : Time::Span) : Nil
  puts "#{name} #{kind}: #{(round_trips / elapsed.total_seconds).round(2)} roundtrips/s, #{(elapsed.total_nanoseconds / round_trips).round} ns each"
end

there_r, there_w = IO.pipe
back_r, back_w = IO.pipe
report(name, "pipe", round_trips, bounce(back_r, there_w, there_r, back_w, round_trips))
{there_r, there_w, back_r, back_w}.each(&.close)

server = TCPServer.new("127.0.0.1", 0)
client = TCPSocket.new("127.0.0.1", server.local_address.port)
peer = server.accept
client.tcp_nodelay = true
peer.tcp_nodelay = true
client.sync = true
peer.sync = true
report(name, "tcp", round_trips, bounce(client, client, peer, peer, round_trips))
{client, peer, server}.each(&.close)
