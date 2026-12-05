require "./spec_helper"
require "file_utils"

private def scratch_dir : String
  path = File.tempname("xev-watch")
  Dir.mkdir(path)
  path
end

describe Xev::UNIX do
  each_backend do |kind|
    it "accepts, reads and writes on a stream socket with the peer's path" do
      loop = Xev::Loop.new(kind)
      dir = scratch_dir
      server_path = File.join(dir, "server.sock")
      client_path = File.join(dir, "client.sock")
      server = Xev::UNIX.new
      server.bind(server_path)
      server.listen
      server.local_address.path.should eq server_path
      client = Xev::UNIX.new
      client.bind(client_path)
      peer = nil
      got = nil
      server.accept(loop, Xev::Completion.new) do |l, c, conn|
        conn = conn.as(Xev::UNIX)
        peer = c.socket_address
        c.address.should be_nil
        buffer = Bytes.new(16)
        conn.read(l, Xev::Completion.new, buffer) do |l, _, r|
          got = String.new(buffer[0, r.value])
          conn.close(l, Xev::Completion.new) { nil }
          nil
        end
        nil
      end
      client.connect(loop, Xev::Completion.new, server_path) do |l, _, r|
        r.ok?.should be_true
        client.write(l, Xev::Completion.new, "over unix".to_slice) { nil }
        nil
      end
      loop.run
      got.should eq "over unix"
      peer.should eq Socket::UNIXAddress.new(client_path)
      client.close(loop, Xev::Completion.new) { nil }
      server.close(loop, Xev::Completion.new) { nil }
      loop.run
      FileUtils.rm_rf(dir)
      loop.close
    end

    it "sends datagrams to a path and reports the sender" do
      loop = Xev::Loop.new(kind)
      dir = scratch_dir
      a_path = File.join(dir, "a.sock")
      b_path = File.join(dir, "b.sock")
      a = Xev::UNIX.new(:dgram)
      a.bind(a_path)
      b = Xev::UNIX.new(:dgram)
      b.bind(b_path)
      buffer = Bytes.new(32)
      sender = nil
      got = nil
      b.recv_from(loop, Xev::Completion.new, buffer) do |_, c, r|
        got = String.new(buffer[0, r.value])
        sender = c.socket_address
        nil
      end
      a.send_to(loop, Xev::Completion.new, "datagram".to_slice, b_path) { |_, _, r| r.value.should eq 8; nil }
      loop.run
      got.should eq "datagram"
      sender.should eq Socket::UNIXAddress.new(a_path)
      {a, b}.each { |s| s.close(loop, Xev::Completion.new) { nil } }
      loop.run
      FileUtils.rm_rf(dir)
      loop.close
    end

    it "keeps long peer paths whole" do
      loop = Xev::Loop.new(kind)
      dir = scratch_dir
      long = File.join(dir, "p" * (100 - dir.bytesize - 1))
      server_path = File.join(dir, "s")
      server = Xev::UNIX.new
      server.bind(server_path)
      server.listen
      client = Xev::UNIX.new
      client.bind(long)
      peer = nil
      server.accept(loop, Xev::Completion.new) do |l, c, conn|
        peer = c.socket_address
        conn.as(Xev::UNIX).close(l, Xev::Completion.new) { nil }
        nil
      end
      client.connect(loop, Xev::Completion.new, server_path) { nil }
      loop.run
      peer.as(Socket::UNIXAddress).path.should eq long
      {client, server}.each { |s| s.close(loop, Xev::Completion.new) { nil } }
      loop.run
      FileUtils.rm_rf(dir)
      loop.close
    end
  end

  it "creates connected pairs" do
    a, b = Xev::UNIX.pair
    LibC.write(a.fd, "x".to_unsafe, 1).should eq 1
    buffer = Bytes.new(1)
    LibC.read(b.fd, buffer, 1).should eq 1
    LibC.close(a.fd)
    LibC.close(b.fd)
  end
end

describe "socket options" do
  it "sets and reads TCP options" do
    tcp = Xev::TCP.new(LOCALHOST)
    tcp.tcp_nodelay = true
    tcp.tcp_nodelay?.should be_true
    tcp.tcp_nodelay = false
    tcp.tcp_nodelay?.should be_false
    tcp.keepalive = true
    tcp.keepalive?.should be_true
    tcp.keepalive(30.seconds, 5.seconds, 4)
    tcp.get_option(LibC::IPPROTO_TCP, LibXev::TCP_KEEPIDLE).should eq 30
    tcp.get_option(LibC::IPPROTO_TCP, LibXev::TCP_KEEPINTVL).should eq 5
    tcp.get_option(LibC::IPPROTO_TCP, LibXev::TCP_KEEPCNT).should eq 4
    tcp.reuse_port = true
    tcp.reuse_port?.should be_true
    tcp.send_buffer_size = 64 * 1024
    tcp.send_buffer_size.should be >= 64 * 1024
    LibC.close(tcp.fd)
  end

  it "sets IPv6-only on an IPv6 socket" do
    tcp = Xev::TCP.new(Socket::IPAddress.new("::1", 0))
    tcp.ipv6_only = true
    tcp.ipv6_only?.should be_true
    LibC.close(tcp.fd)
  end

  it "sets UDP broadcast and multicast options" do
    udp = Xev::UDP.new(LOCALHOST)
    udp.broadcast = true
    udp.broadcast?.should be_true
    udp.multicast_loopback = false
    udp.multicast_hops = 4
    udp.get_option(LibC::IPPROTO_IP, LibXev::IP_MULTICAST_TTL).should eq 4
    LibC.close(udp.fd)
  end

  it "delivers multicast datagrams to a joined group" do
    # Stays on the loopback interface: Wi-Fi and firewalls may drop
    # multicast that leaves through the default route.
    group = Socket::IPAddress.new("239.255.43.21", 0)
    receiver = Xev::UDP.new(group)
    receiver.reuse_port = true
    receiver.bind(Socket::IPAddress.new("0.0.0.0", 0))
    port = receiver.local_address.port
    receiver.join_group(group, "lo")
    loop = Xev::Loop.new
    sender = Xev::UDP.new(group)
    sender.multicast_interface = "lo"
    sender.multicast_loopback = true
    buffer = Bytes.new(16)
    got = nil
    receiver.read(loop, Xev::Completion.new, buffer, timeout: 2.seconds) do |_, _, r|
      got = r.ok? ? String.new(buffer[0, r.value]) : r.errno.to_s
      nil
    end
    sender.write(loop, Xev::Completion.new, "multicast".to_slice, Socket::IPAddress.new("239.255.43.21", port)) { nil }
    loop.run
    got.should eq "multicast"
    receiver.leave_group(group, "lo")
    LibC.close(receiver.fd)
    LibC.close(sender.fd)
    loop.close
  end

  it "raises for an unknown interface" do
    udp = Xev::UDP.new(LOCALHOST)
    expect_raises(Socket::Error, /nonexistent0/) { udp.multicast_interface = "nonexistent0" }
    LibC.close(udp.fd)
  end
end

describe Xev::Signal do
  each_backend do |kind|
    it "delivers signals to every watcher" do
      loop = Xev::Loop.new(kind)
      first = Xev::Signal.new(Signal::USR1)
      second = Xev::Signal.new(Signal::USR1)
      counts = [] of Int32
      {first, second}.each do |watcher|
        watcher.wait(loop, Xev::Completion.new) { |_, _, n| counts << n.as(Int32); nil }
      end
      Thread.new do
        Thread.sleep(5.milliseconds)
        LibC.kill(Process.pid, LibC::SIGUSR1)
      end
      loop.run
      counts.should eq [1, 1]
      first.close
      second.close
      loop.close
    end

    it "coalesces signals that arrive before the wait" do
      loop = Xev::Loop.new(kind)
      watcher = Xev::Signal.new(Signal::USR2)
      3.times { LibC.kill(Process.pid, LibC::SIGUSR2) }
      count = 0
      watcher.wait(loop, Xev::Completion.new) { |_, _, n| count = n.as(Int32); nil }
      loop.run
      count.should be >= 1
      count.should be <= 3
      watcher.close
      loop.close
    end
  end

  it "refuses signals that belong to the runtime" do
    expect_raises(ArgumentError) { Xev::Signal.new(Signal::CHLD) }
    expect_raises(ArgumentError) { Xev::Signal.new(Signal::SEGV) }
  end

  it "restores the previous handler when the last watcher closes" do
    received = Channel(Nil).new(1)
    Signal::HUP.trap { received.send(nil) }
    watcher = Xev::Signal.new(Signal::HUP)
    watcher.close
    LibC.kill(Process.pid, LibC::SIGHUP)
    select
    when received.receive
    when timeout(1.second)
      fail "the previous handler did not run"
    end
    Signal::HUP.reset
  end
end

describe Xev::Inotify do
  each_backend do |kind|
    it "reports created, modified and deleted files" do
      loop = Xev::Loop.new(kind)
      dir = scratch_dir
      watcher = Xev::Inotify.new
      wd = watcher.add(dir, Xev::Inotify::Events.flags(Create, CloseWrite, Delete))
      path = File.join(dir, "watched")
      File.write(path, "data")
      File.delete(path)
      events = [] of Xev::Inotify::Event
      watcher.wait(loop, Xev::Completion.new) do |_, _, batch|
        events.concat(batch.as(Array(Xev::Inotify::Event)))
        events.size < 3 ? Xev::Action::Rearm : nil
      end
      loop.run
      events.map(&.wd).uniq.should eq [wd]
      events.map(&.name).uniq.should eq ["watched"]
      events.map(&.mask).should eq [
        Xev::Inotify::Events::Create,
        Xev::Inotify::Events::CloseWrite,
        Xev::Inotify::Events::Delete,
      ]
      watcher.remove(wd)
      watcher.close
      FileUtils.rm_rf(dir)
      loop.close
    end
  end

  it "raises for a missing path" do
    watcher = Xev::Inotify.new
    expect_raises(RuntimeError, /nonexistent/) { watcher.add("/nonexistent/xev") }
    watcher.close
  end
end

describe Xev::DNS do
  each_backend do |kind|
    it "resolves localhost" do
      loop = Xev::Loop.new(kind)
      result = nil
      Xev::DNS.resolve(loop, Xev::Completion.new, "localhost", 80) { |_, _, r| result = r; nil }
      loop.run
      addresses = result.as(Array(Socket::Addrinfo))
      addresses.should_not be_empty
      addresses.all?(&.ip_address.loopback?).should be_true
      addresses.first.ip_address.port.should eq 80
      loop.close
    end

    it "yields the error of a failed lookup" do
      loop = Xev::Loop.new(kind)
      result = nil
      Xev::DNS.resolve(loop, Xev::Completion.new, "nonexistent.invalid") { |_, _, r| result = r; nil }
      loop.run
      result.should be_a(Socket::Addrinfo::Error)
      loop.close
    end
  end
end

describe "Runner additions" do
  each_backend do |kind|
    it "runs file system operations and stats" do
      runner = Xev::Runner.new(kind)
      dir = scratch_dir
      path = File.join(dir, "f")
      fd = runner.open(path, LibC::O_WRONLY | LibC::O_CREAT, 0o600).value
      runner.write(fd, "abc".to_slice).value.should eq 3
      runner.fsync(fd).ok?.should be_true
      result, stat = runner.fstat(fd)
      result.ok?.should be_true
      stat.not_nil!.size.should eq 3
      runner.close(fd)
      runner.rename(path, path + "2").ok?.should be_true
      runner.stat(path)[1].should be_nil
      runner.stat(path + "2")[1].not_nil!.permissions.value.should eq 0o600
      runner.unlink(path + "2").ok?.should be_true
      runner.mkdir(File.join(dir, "d")).ok?.should be_true
      runner.unlink(File.join(dir, "d"), directory: true).ok?.should be_true
      FileUtils.rm_rf(dir)
      runner.close
    end

    it "runs work, resolves names and times out" do
      runner = Xev::Runner.new(kind)
      runner.work { 7 }.value.should eq 7
      runner.resolve("localhost").should_not be_empty
      expect_raises(Socket::Addrinfo::Error) { runner.resolve("nonexistent.invalid") }
      reader, writer = IO.pipe
      runner.read(reader.fd, Bytes.new(1), timeout: 10.milliseconds).timed_out?.should be_true
      reader.close
      writer.close
      runner.close
    end

    it "waits on watchers" do
      runner = Xev::Runner.new(kind)
      async = Xev::Async.new
      spawn { sleep 5.milliseconds; async.notify }
      runner.wait(async).ok?.should be_true
      async.close

      process = Xev::Process.new(Process.new("sh", ["-c", "exit 3"]))
      runner.wait(process).should eq Process::Status[3]
      process.close

      signal = Xev::Signal.new(Signal::USR1)
      spawn { sleep 5.milliseconds; LibC.kill(Process.pid, LibC::SIGUSR1) }
      runner.wait(signal).should eq 1
      signal.close

      dir = scratch_dir
      inotify = Xev::Inotify.new
      inotify.add(dir, :create)
      spawn { sleep 5.milliseconds; File.write(File.join(dir, "n"), "") }
      runner.wait(inotify).map(&.name).should eq ["n"]
      inotify.close
      FileUtils.rm_rf(dir)
      runner.close
    end

    it "cancels the operation a fiber waits on" do
      runner = Xev::Runner.new(kind)
      reader, writer = IO.pipe
      done = Channel(Xev::Result).new
      waiter = spawn { done.send(runner.read(reader.fd, Bytes.new(1))) }
      sleep 10.milliseconds
      runner.cancel(waiter)
      select
      when result = done.receive
        result.canceled?.should be_true
      when timeout(2.seconds)
        fail "cancel did not finish the read"
      end
      reader.close
      writer.close
      runner.close
    end

    it "raises when a watcher wait is canceled" do
      runner = Xev::Runner.new(kind)
      signal = Xev::Signal.new(Signal::USR2)
      done = Channel(Exception?).new
      waiter = spawn do
        runner.wait(signal)
        done.send(nil)
      rescue ex
        done.send(ex)
      end
      sleep 10.milliseconds
      runner.cancel(waiter)
      done.receive.should be_a(Xev::Error)
      signal.close
      runner.close
    end

    it "returns Unix datagram senders" do
      runner = Xev::Runner.new(kind)
      dir = scratch_dir
      a = Xev::UNIX.new(:dgram)
      a.bind(File.join(dir, "a"))
      b = Xev::UNIX.new(:dgram)
      b.bind(File.join(dir, "b"))
      spawn { runner.sendmsg(a.fd, "hi".to_slice, Socket::UNIXAddress.new(File.join(dir, "b"))) }
      buffer = Bytes.new(8)
      result, from = runner.recv_from(b.fd, buffer)
      result.value.should eq 2
      from.should eq Socket::UNIXAddress.new(File.join(dir, "a"))
      LibC.close(a.fd)
      LibC.close(b.fd)
      FileUtils.rm_rf(dir)
      runner.close
    end
  end
end
