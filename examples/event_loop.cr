require "../src/xev"
require "http/server"

# The standard library on xev: build with
# `crystal build -Devloop=xev examples/event_loop.cr`, run `./event_loop`
# (`XEV_BACKEND=epoll ./event_loop` to force epoll), then
# `curl 127.0.0.1:8081`. The code is plain standard library.

server = HTTP::Server.new do |context|
  sleep 10.milliseconds
  context.response.print "Hello from #{Crystal::EventLoop.current.class}\n"
end
address = server.bind_tcp("127.0.0.1", 8081)
puts "Listening on http://#{address}"
server.listen
