require "spec"
require "../src/xev"

BACKENDS = {Xev::BackendKind::IoUring, Xev::BackendKind::Epoll}

def each_backend(&block : Xev::BackendKind ->)
  BACKENDS.each do |kind|
    describe kind.to_s do
      block.call(kind)
    end
  end
end
