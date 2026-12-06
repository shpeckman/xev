require "../src/xev"
require "http/server"

# HTTP server on xev streams: `crystal run examples/http_server.cr`, then
# `curl 127.0.0.1:8080/hello`.

runner = Xev::Runner.new
server = HTTP::Server.new do |context|
  context.response.content_type = "text/plain"
  context.response.print "Hello from #{context.request.path} on #{runner.backend}\n"
end

listener = Xev::Listener.tcp(runner, "127.0.0.1", 8080)
server.bind(listener)
puts "Listening on http://#{listener.local_address}"
server.listen
