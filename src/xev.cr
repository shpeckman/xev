require "socket"
require "./xev/lib_uring"
require "./xev/lib_xev"
require "./xev/stat"
require "./xev/completion"
require "./xev/error"
require "./xev/ops"
require "./xev/queue"
require "./xev/thread_pool"
require "./xev/resources"
require "./xev/backend"
require "./xev/loop"
require "./xev/buffer_ring"
require "./xev/write_queue"
require "./xev/socket_options"
require "./xev/async"
require "./xev/process"
require "./xev/tcp"
require "./xev/udp"
require "./xev/file"
require "./xev/unix"
require "./xev/signal"
require "./xev/inotify"
require "./xev/dns"
require "./xev/runner"
require "./xev/runner_pool"
require "./xev/future"
require "./xev/stream"
require "./xev/listener"
require "./xev/event_loop"

# Callback-based event loop on io_uring and epoll, ported from libxev.
#
# See `Loop` for the entry point.
module Xev
  # Version of this shard.
  VERSION = {{ read_file("#{__DIR__}/../shard.yml").lines.select(&.starts_with?("version:")).first.split(":")[1].strip }}
end
