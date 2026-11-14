require "./spec_helper"

LOCALHOST = Socket::IPAddress.new("127.0.0.1", 0)

describe "watchers" do
  each_backend do |kind|
    it "wakes on Async#notify from another thread" do
      loop = Xev::Loop.new(kind)
      async = Xev::Async.new
      woken = false
      async.wait(loop, Xev::Completion.new) { woken = true; nil }
      Thread.new { Thread.sleep(5.milliseconds); async.notify }
      loop.run
      woken.should be_true
      async.close
      loop.close
    end

    it "observes a process exit" do
      loop = Xev::Loop.new(kind)
      child = Process.new("sh", ["-c", "exit 7"])
      watcher = Xev::Process.new(child.pid)
      status = nil
      watcher.wait(loop, Xev::Completion.new) { |_, _, s| status = s; nil }
      loop.run
      status.should eq Process::Status[7]
      watcher.close
      loop.close
    end

    it "accepts, echoes and closes over TCP" do
      loop = Xev::Loop.new(kind)
      server = Xev::TCP.new(LOCALHOST)
      server.bind(LOCALHOST)
      server.listen
      address = server.local_address

      client = Xev::TCP.new(address)
      server_buffer = Bytes.new(16)
      client_buffer = Bytes.new(16)
      echoed = ""
      peer = nil

      server.accept(loop, Xev::Completion.new) do |l, c, conn|
        conn = conn.as(Xev::TCP)
        peer = c.address
        conn.read(l, Xev::Completion.new, server_buffer) do |l2, _, r|
          conn.write(l2, Xev::Completion.new, server_buffer[0, r.value]) do |l3|
            conn.close(l3, Xev::Completion.new) { nil }
            nil
          end
          nil
        end
        nil
      end

      client.connect(loop, Xev::Completion.new, address) do |l, _, r|
        r.ok?.should be_true
        client.write(l, Xev::Completion.new, "ping".to_slice) do |l2|
          client.read(l2, Xev::Completion.new, client_buffer) do |l3, _, r2|
            echoed = String.new(client_buffer[0, r2.value])
            client.close(l3, Xev::Completion.new) { nil }
            nil
          end
          nil
        end
        nil
      end

      loop.run
      echoed.should eq "ping"
      peer.should_not be_nil
      server.close(loop, Xev::Completion.new) { nil }
      loop.run
      loop.close
    end

    it "reports a refused TCP connection" do
      loop = Xev::Loop.new(kind)
      probe = Xev::TCP.new(LOCALHOST)
      probe.bind(LOCALHOST)
      address = probe.local_address
      probe.close(loop, Xev::Completion.new) { nil }
      loop.run

      client = Xev::TCP.new(address)
      errno = nil
      client.connect(loop, Xev::Completion.new, address) { |_, _, r| errno = r.errno; nil }
      loop.run
      errno.should eq Errno::ECONNREFUSED
      client.close(loop, Xev::Completion.new) { nil }
      loop.run
      loop.close
    end

    it "sends and receives UDP datagrams" do
      loop = Xev::Loop.new(kind)
      a = Xev::UDP.new(LOCALHOST)
      a.bind(LOCALHOST)
      b = Xev::UDP.new(LOCALHOST)
      b.bind(LOCALHOST)
      buffer = Bytes.new(32)
      got = ""
      from = nil
      a.read(loop, Xev::Completion.new, buffer) do |_, c, r|
        got = String.new(buffer[0, r.value])
        from = c.address
        nil
      end
      b.write(loop, Xev::Completion.new, "datagram".to_slice, a.local_address) { |_, _, r| r.value.should eq 8; nil }
      loop.run
      got.should eq "datagram"
      from.should eq b.local_address
      a.close(loop, Xev::Completion.new) { nil }
      b.close(loop, Xev::Completion.new) { nil }
      loop.run
      loop.close
    end

    it "delivers an Async#notify sent before the wait" do
      loop = Xev::Loop.new(kind)
      async = Xev::Async.new
      async.notify
      woken = false
      async.wait(loop, Xev::Completion.new) { woken = true; nil }
      loop.run
      woken.should be_true
      async.close
      loop.close
    end

    it "coalesces several notifications into one wakeup" do
      loop = Xev::Loop.new(kind)
      async = Xev::Async.new
      3.times { async.notify }
      wakeups = 0
      async.wait(loop, Xev::Completion.new) { wakeups += 1; nil }
      loop.run
      loop.noop(Xev::Completion.new) { nil }
      loop.run
      wakeups.should eq 1
      async.close
      loop.close
    end

    it "queues large TCP writes in order across short writes" do
      loop = Xev::Loop.new(kind)
      server = Xev::TCP.new(LOCALHOST)
      server.bind(LOCALHOST)
      server.listen
      address = server.local_address
      chunks = {Bytes.new(2 * 1024 * 1024, 1_u8), Bytes.new(2 * 1024 * 1024, 2_u8), Bytes.new(10, 3_u8)}
      total = chunks.sum(&.size)
      received = IO::Memory.new
      order = [] of Int32
      queue = Xev::WriteQueue.new

      server.accept(loop, Xev::Completion.new) do |_, _, peer|
        peer = peer.as(Xev::TCP)
        buffer = Bytes.new(65536)
        peer.read(loop, Xev::Completion.new, buffer) do |_, _, r|
          received.write(buffer[0, r.value])
          received.size < total ? Xev::Action::Rearm : nil
        end
        nil
      end

      client = Xev::TCP.new(address)
      client.connect(loop, Xev::Completion.new, address) do |_, _, r|
        r.ok?.should be_true
        chunks.each_with_index do |chunk, i|
          client.queue_write(loop, queue, Xev::Completion.new, chunk) do |_, _, w|
            w.value.should eq chunk.size
            order << i
            nil
          end
        end
        nil
      end

      loop.run
      order.should eq [0, 1, 2]
      received.size.should eq total
      bytes = received.to_slice
      bytes[0].should eq 1
      bytes[chunks[0].size].should eq 2
      bytes[total - 1].should eq 3
      server.close(loop, Xev::Completion.new) { nil }
      client.close(loop, Xev::Completion.new) { nil }
      loop.run
      loop.close
    end

    it "observes a process that already exited" do
      loop = Xev::Loop.new(kind)
      child = Process.new("sh", ["-c", "exit 4"])
      watcher = Xev::Process.new(child.pid)
      info = LibXev::SiginfoChild.new
      # P_PID with WEXITED | WNOWAIT: block until exit without reaping.
      LibXev.waitid(1, child.pid.to_u32, pointerof(info), LibXev::WEXITED | 0x01000000).should eq 0
      status = nil
      watcher.wait(loop, Xev::Completion.new) { |_, _, s| status = s; nil }
      loop.run
      status.should eq Process::Status[4]
      watcher.close
      loop.close
    end
  end
end
