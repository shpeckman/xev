require "spec"
require "../src/xev"

LOCALHOST = Socket::IPAddress.new("127.0.0.1", 0)

# Kernels or sandboxes without io_uring (some CI runners) run the epoll specs only.
BACKENDS = {Xev::BackendKind::IoUring, Xev::BackendKind::Epoll}.select(&.available?)

def each_backend(&block : Xev::BackendKind ->)
  BACKENDS.each do |kind|
    describe kind.to_s do
      block.call(kind)
    end
  end
end
