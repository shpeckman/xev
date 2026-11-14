require "socket"
require "./xev/lib_uring"
require "./xev/lib_xev"
require "./xev/completion"
require "./xev/queue"
require "./xev/backend"
require "./xev/loop"
require "./xev/async"
require "./xev/process"
require "./xev/tcp"
require "./xev/udp"
require "./xev/file"

# Callback-based event loop on io_uring and epoll, ported from libxev.
#
# See `Loop` for the entry point.
module Xev
end
