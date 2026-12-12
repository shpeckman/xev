require "./spec_helper"
require "http/server"
require "http/client"
require "openssl"

private def echo_listener(runner)
  listener = Xev::Listener.tcp(runner, "127.0.0.1", 0)
  spawn do
    while client = listener.accept?
      echo(client)
    end
  end
  listener
end

# A fiber spawned inside the `while` above would share `client` with the
# loop, which sets it to nil when the listener closes; passing it to a method
# gives each fiber its own.
private def echo(client)
  spawn do
    while line = client.gets
      client.puts line
    end
    client.close
  end
end

private def port(listener)
  listener.local_address.as(Socket::IPAddress).port
end

describe Xev::Stream do
  each_backend do |kind|
    it "talks lines over TCP" do
      runner = Xev::Runner.new(kind)
      listener = echo_listener(runner)
      stream = Xev::Stream.connect(runner, "127.0.0.1", port(listener))
      stream.puts "hello"
      stream.gets.should eq "hello"
      stream.remote_address.should eq listener.local_address
      stream.close
      stream.closed?.should be_true
      listener.close
      runner.close
    end

    it "reads to the end of a pipe" do
      runner = Xev::Runner.new(kind)
      reader, writer = IO.pipe
      stream = Xev::Stream.new(runner, reader.fd, close_fd: false)
      writer.print "a\nb\n"
      writer.close
      stream.gets_to_end.should eq "a\nb\n"
      stream.close
      reader.close
      runner.close
    end

    it "writes and reads a file" do
      runner = Xev::Runner.new(kind)
      path = File.tempname("xev-stream")
      Xev::Stream.open(runner, path, "w").tap { |f| f.print "one\ntwo\n" }.close
      file = Xev::Stream.open(runner, path)
      file.gets.should eq "one"
      file.gets.should eq "two"
      file.gets.should be_nil
      file.rewind
      file.gets.should eq "one"
      file.close
      expect_raises(File::NotFoundError) { Xev::Stream.open(runner, path + ".missing") }
      runner.close
    ensure
      File.delete?(path) if path
    end

    it "times out a read" do
      runner = Xev::Runner.new(kind)
      reader, writer = IO.pipe
      stream = Xev::Stream.new(runner, reader.fd, close_fd: false, read_timeout: 20.milliseconds)
      expect_raises(IO::TimeoutError, "Read timed out") { stream.gets }
      stream.close
      runner.close
      reader.close
      writer.close
    end

    it "fails reads another fiber waits on when closed" do
      runner = Xev::Runner.new(kind)
      a, b = Xev::UNIX.pair
      stream = Xev::Stream.new(runner, a.fd)
      error = Channel(Exception?).new
      spawn do
        stream.gets
        error.send(nil)
      rescue ex
        error.send(ex)
      end
      sleep 10.milliseconds
      stream.close
      error.receive.should be_a(IO::Error)
      expect_raises(IO::Error, "Closed stream") { stream.gets }
      LibC.close(b.fd)
      runner.close
    end

    it "sends a file without copying it" do
      runner = Xev::Runner.new(kind)
      dir = temp_dir
      path = File.join(dir, "data")
      content = String.build { |io| 20_000.times { |i| io << (i % 10) } }
      File.write(path, content)
      a, b = Xev::UNIX.pair
      stream = Xev::Stream.new(runner, a.fd)
      received = Channel(String).new
      spawn do
        peer = Xev::Stream.new(runner, b.fd)
        received.send(peer.gets_to_end)
        peer.close
      end
      File.open(path) do |file|
        stream.print "head:"
        stream.send_file(file, 10, 15_000).should eq 15_000
        stream.send_file(file, 19_990).should eq 10
        stream.send_file(file, 30_000).should eq 0
        file.pos.should eq 0
      end
      stream.close
      received.receive.should eq "head:" + content[10, 15_000] + content[19_990..]
      FileUtils.rm_rf(dir)
      runner.close
    end

    it "refuses a connection to a closed port" do
      runner = Xev::Runner.new(kind)
      listener = Xev::Listener.tcp(runner, "127.0.0.1", 0)
      address = listener.local_address.as(Socket::IPAddress)
      listener.close
      expect_raises(Socket::ConnectError) { Xev::Stream.connect(runner, address) }
      runner.close
    end

    it "connects to a name whose first address refuses" do
      runner = Xev::Runner.new(kind)
      # "localhost" resolves to ::1 and 127.0.0.1; only one of them listens.
      {"127.0.0.1", "::1"}.each do |host|
        listener = begin
          Xev::Listener.tcp(runner, host, 0)
        rescue Socket::Error
          next # No IPv6 here.
        end
        port = listener.local_address.as(Socket::IPAddress).port
        spawn { listener.accept { |client| client.puts client.gets.to_s.upcase } }
        stream = Xev::Stream.connect(runner, "localhost", port)
        stream.puts "eyeballs"
        stream.gets.should eq "EYEBALLS"
        stream.close
        listener.close
      end
      runner.close
    end

    it "raises when no address of a name connects" do
      runner = Xev::Runner.new(kind)
      listener = Xev::Listener.tcp(runner, "127.0.0.1", 0)
      port = listener.local_address.as(Socket::IPAddress).port
      listener.close
      expect_raises(Socket::ConnectError) { Xev::Stream.connect(runner, "localhost", port) }
      runner.close
    end

    it "passes file descriptors over a Unix socket" do
      runner = Xev::Runner.new(kind)
      left, right = UNIXSocket.pair
      sender = Xev::Stream.new(runner, left.fd, close_fd: false, sync: true)
      receiver = Xev::Stream.new(runner, right.fd, close_fd: false)
      receiver.read_buffering = false
      reader, writer = IO.pipe
      spawn do
        sender.print "data"
        sender.send_fd(writer)
      end
      receiver.read_string(4).should eq "data"
      fd = receiver.receive_fd
      fd.should_not eq writer.fd
      (LibC.fcntl(fd, LibC::F_GETFD) & LibC::FD_CLOEXEC).should_not eq 0
      writer.close
      passed = IO::FileDescriptor.new(fd)
      passed.print "via"
      passed.close
      reader.gets_to_end.should eq "via"
      reader.close
      sender.close
      receiver.close
      left.close
      right.close
      runner.close
    end

    it "raises when the byte read carries no file descriptor" do
      runner = Xev::Runner.new(kind)
      left, right = UNIXSocket.pair
      left.write("x".to_slice)
      receiver = Xev::Stream.new(runner, right.fd, close_fd: false)
      expect_raises(IO::Error, "No file descriptor received") { receiver.receive_fd }
      left.close
      expect_raises(IO::EOFError) { receiver.receive_fd }
      receiver.close
      right.close
      runner.close
    end

    it "splices a stream into another" do
      runner = Xev::Runner.new(kind)
      left, right = UNIXSocket.pair
      reader, writer = IO.pipe(read_blocking: false, write_blocking: false)
      source = Xev::Stream.new(runner, right.fd, close_fd: false)
      sink = Xev::Stream.new(runner, writer.fd, close_fd: false)
      payload = Random.new(7).random_bytes(300_000)
      spawn do
        left.write(payload)
        left.close_write
      end
      received = Channel(Bytes).new(1)
      spawn { received.send(reader.getb_to_end) }
      source.splice_to(sink).should eq payload.size
      writer.close
      received.receive.should eq payload
      expect_raises(ArgumentError) { source.splice_to(Xev::Stream.open(runner, __FILE__)) }
      reader.close
      left.close
      right.close
      runner.close
    end

    it "proxies two connections both ways" do
      runner = Xev::Runner.new(kind)
      upstream = echo_listener(runner)
      front = Xev::Listener.tcp(runner, "127.0.0.1", 0)
      counts = Channel({Int64, Int64}).new(1)
      spawn do
        client = front.accept
        server = Xev::Stream.connect(runner, "127.0.0.1", port(upstream))
        counts.send(Xev::Stream.proxy(client, server))
        client.close
        server.close
      end
      stream = Xev::Stream.connect(runner, "127.0.0.1", port(front))
      stream.puts "through"
      stream.gets.should eq "through"
      stream.close_write
      stream.gets.should be_nil
      counts.receive.should eq({8_i64, 8_i64})
      stream.close
      front.close
      upstream.close
      runner.close
    end

    it "cancels the other direction of a proxy that fails" do
      runner = Xev::Runner.new(kind)
      a_left, a_right = UNIXSocket.pair
      b_left, b_right = UNIXSocket.pair
      a = Xev::Stream.new(runner, a_right.fd, close_fd: false, read_timeout: 50.milliseconds)
      b = Xev::Stream.new(runner, b_right.fd, close_fd: false)
      started = Time.instant
      expect_raises(IO::TimeoutError) { Xev::Stream.proxy(a, b) }
      (Time.instant - started).should be < 2.seconds
      {a_left, a_right, b_left, b_right}.each(&.close)
      runner.close
    end

    it "talks over a Unix socket" do
      runner = Xev::Runner.new(kind)
      path = File.tempname("xev", ".sock")
      listener = Xev::Listener.unix(runner, path)
      spawn { listener.accept { |client| client.puts client.gets.to_s.upcase } }
      stream = Xev::Stream.unix(runner, path)
      stream.puts "unix"
      stream.gets.should eq "UNIX"
      stream.close
      listener.close
      File.exists?(path).should be_false
      runner.close
    end
  end
end

describe Xev::Listener do
  each_backend do |kind|
    it "returns nil from accept? once closed" do
      runner = Xev::Runner.new(kind)
      listener = Xev::Listener.tcp(runner, "127.0.0.1", 0)
      result = Channel(Xev::Stream?).new
      spawn { result.send(listener.accept?) }
      sleep 10.milliseconds
      listener.close
      result.receive.should be_nil
      expect_raises(IO::Error) { listener.accept }
      runner.close
    end

    it "takes over sockets passed by the service manager" do
      runner = Xev::Runner.new(kind)
      listener = Xev::Listener.tcp(runner, "127.0.0.1", 0)
      # Activation passes sockets from fd 3 on, which an event loop of this
      # process holds: swap the listener in only for the call, which does not
      # switch fibers, and put fd 3 back with its flags.
      saved = LibC.fcntl(3, LibXev::F_DUPFD_CLOEXEC, 10)
      flags = LibC.fcntl(3, LibC::F_GETFD)
      LibC.dup2(listener.fd, 3).should eq 3
      ENV["LISTEN_FDS"] = "1"
      ENV["LISTEN_PID"] = Process.pid.to_s
      ENV["LISTEN_FDNAMES"] = "http"
      activated = Xev::Listener.activated(runner)
      cloexec = LibC.fcntl(3, LibC::F_GETFD) & LibC::FD_CLOEXEC
      if saved >= 0
        LibC.dup2(saved, 3)
        LibC.fcntl(3, LibC::F_SETFD, flags)
        LibC.close(saved)
      else
        LibC.close(3)
      end
      activated.map(&.fd).should eq [3]
      cloexec.should_not eq 0
      {"LISTEN_FDS", "LISTEN_PID", "LISTEN_FDNAMES"}.each { |name| ENV[name]?.should be_nil }

      ENV["LISTEN_FDS"] = "1"
      ENV["LISTEN_PID"] = (Process.pid + 1).to_s
      Xev::Listener.activated(runner).should be_empty
      ENV["LISTEN_FDS"]?.should be_nil
      listener.close
      runner.close
    end

    it "serves every connection until closed" do
      runner = Xev::Runner.new(kind)
      listener = Xev::Listener.tcp(runner, "127.0.0.1", 0)
      done = Channel(Nil).new(1)
      spawn do
        listener.serve { |stream| stream.puts stream.gets.to_s.upcase }
        done.send(nil)
      end
      3.times do |i|
        stream = Xev::Stream.connect(runner, "127.0.0.1", port(listener))
        stream.puts "client #{i}"
        stream.gets.should eq "CLIENT #{i}"
        stream.gets.should be_nil
        stream.close
      end
      listener.close
      done.receive
      runner.close
    end

    it "lets open connections finish after the listener closes" do
      runner = Xev::Runner.new(kind)
      listener = Xev::Listener.tcp(runner, "127.0.0.1", 0)
      done = Channel(Nil).new(1)
      spawn do
        listener.serve { |stream| stream.puts stream.gets }
        done.send(nil)
      end
      stream = Xev::Stream.connect(runner, "127.0.0.1", port(listener))
      sleep 20.milliseconds
      listener.close
      select
      when done.receive then fail "serve returned before its connection finished"
      when timeout(50.milliseconds)
      end
      stream.puts "late"
      stream.gets.should eq "late"
      done.receive
      stream.close
      runner.close
    end

    it "cancels connections still open after the drain time" do
      runner = Xev::Runner.new(kind)
      listener = Xev::Listener.tcp(runner, "127.0.0.1", 0)
      outcome = Channel(Exception?).new(1)
      done = Channel(Nil).new(1)
      spawn do
        listener.serve(drain: 50.milliseconds) do |stream|
          stream.gets
          outcome.send(nil)
        rescue ex
          outcome.send(ex)
          raise ex
        end
        done.send(nil)
      end
      stream = Xev::Stream.connect(runner, "127.0.0.1", port(listener))
      sleep 20.milliseconds
      started = Time.instant
      listener.close
      done.receive
      (Time.instant - started).should be < 1.second
      outcome.receive.should be_a(IO::Error)
      stream.close
      runner.close
    end

    it "serves HTTP" do
      runner = Xev::Runner.new(kind)
      server = HTTP::Server.new do |context|
        context.response.print "hi #{context.request.path} from #{context.request.remote_address}"
      end
      listener = Xev::Listener.tcp(runner, "127.0.0.1", 0)
      server.bind(listener)
      spawn { server.listen }
      client = HTTP::Client.new(Xev::Stream.connect(runner, "127.0.0.1", port(listener)))
      client.get("/a").body.should start_with "hi /a from 127.0.0.1:"
      client.get("/b").body.should start_with "hi /b from 127.0.0.1:"
      client.close
      server.close
      runner.close
    end

    it "serves TLS" do
      runner = Xev::Runner.new(kind)
      context = OpenSSL::SSL::Context::Server.new
      context.certificate_chain = "#{__DIR__}/data/cert.pem"
      context.private_key = "#{__DIR__}/data/key.pem"
      listener = Xev::Listener.tcp(runner, "127.0.0.1", 0)
      tls_server = OpenSSL::SSL::Server.new(listener, context)
      spawn do
        tls_server.accept { |client| client.puts "tls:#{client.gets}"; client.flush }
      end
      client_context = OpenSSL::SSL::Context::Client.insecure
      socket = OpenSSL::SSL::Socket::Client.new(Xev::Stream.connect(runner, "127.0.0.1", port(listener)), client_context)
      socket.puts "ping"
      socket.flush
      socket.gets.should eq "tls:ping"
      socket.close
      tls_server.close
      runner.close
    end
  end
end

describe Xev::RunnerPool do
  each_backend do |kind|
    it "hands out its runners in turn" do
      pool = Xev::RunnerPool.new(3, kind)
      pool.size.should eq 3
      picked = Array.new(6) { pool.pick }
      picked[0, 3].uniq.size.should eq 3
      picked[3, 3].should eq picked[0, 3]
      pool.close
      pool.closed?.should be_true
    end

    it "serves one port from every runner" do
      pool = Xev::RunnerPool.new(2, kind)
      listeners = Xev::Listener.tcp(pool, "127.0.0.1", 0)
      listeners.size.should eq 2
      ports = listeners.map(&.local_address.as(Socket::IPAddress).port).uniq
      ports.size.should eq 1
      listeners.map(&.runner).should eq pool.to_a
      listeners.each do |listener|
        spawn do
          while client = listener.accept?
            echo(client)
          end
        end
      end
      address = Socket::IPAddress.new("127.0.0.1", ports.first)
      8.times do |i|
        stream = Xev::Stream.connect(pool.pick, address)
        stream.puts "ping #{i}"
        stream.gets.should eq "ping #{i}"
        stream.close
      end
      listeners.each(&.close)
      pool.close
    end

    it "rejects an empty pool" do
      expect_raises(ArgumentError) { Xev::RunnerPool.new(0, kind) }
    end
  end
end
