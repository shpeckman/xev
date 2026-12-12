require "./spec_helper"
require "http/server"
require "http/client"

# These run only in a build with `-Devloop=xev`; pick the backend with
# `XEV_BACKEND=io_uring` or `XEV_BACKEND=epoll`.
{% if flag?("evloop=xev") %}
  describe Xev::EventLoop do
    it "is the event loop of the current context" do
      Crystal::EventLoop.current.should be_a(Xev::EventLoop)
    end

    it "sleeps" do
      started = Time.instant
      sleep 20.milliseconds
      (Time.instant - started).should be >= 20.milliseconds
    end

    it "times out a select" do
      channel = Channel(Int32).new
      select
      when channel.receive
        fail "received"
      when timeout(10.milliseconds)
      end
    end

    it "keeps select timeouts bounded while fibers stay busy" do
      channel = Channel(Int32).new
      done = Channel(Nil).new
      spawn do
        while channel.receive? != 0
        end
        done.send(nil)
      end
      # The receiver is always ready, so the scheduler seldom runs the event
      # loop; each select's timer stays queued until it does.
      100_000.times do
        select
        when channel.send(1)
        when timeout(1.second)
          fail "timed out"
        end
      end
      channel.send(0)
      done.receive
      GC.collect
      stats = GC.stats
      (stats.heap_size - stats.free_bytes).should be < 16 * 1024 * 1024
    end

    it "reuses select timeouts a channel beat" do
      channel = Channel(Int32).new
      ping = Channel(Int32).new(1)
      reader, writer = IO.pipe
      spawn do
        loop { ping.receive; channel.send(1) }
      end
      spawn do
        buffer = Bytes.new(1)
        while reader.read(buffer) > 0
          channel.send(1)
        end
      end
      # Alternates a sender the event loop never waits for with one woken
      # through the pipe, so timers are dropped both before and after they
      # start.
      400.times do |i|
        if i.even?
          ping.send(1)
        else
          writer.write(Bytes[1])
        end
        select
        when channel.receive
        when timeout(5.milliseconds)
          fail "timed out"
        end
      end
      spawn { sleep 30.milliseconds; ping.send(1) }
      started = Time.instant
      select
      when channel.receive
        (Time.instant - started).should be >= 25.milliseconds
      when timeout(1.second)
        fail "timed out"
      end
      started = Time.instant
      select
      when channel.receive
        fail "received"
      when timeout(10.milliseconds)
        (Time.instant - started).should be >= 10.milliseconds
      end
    end

    it "reads a pipe to EOF" do
      reader, writer = IO.pipe
      spawn { sleep 5.milliseconds; writer.puts "hello"; writer.close }
      reader.gets.should eq "hello"
      reader.gets.should be_nil
      reader.close
    end

    it "reads and writes files" do
      path = File.tempname("xev")
      File.write(path, "contents\n" * 1000)
      File.read(path).bytesize.should eq 9000
      File.open(path) do |file|
        file.seek(9)
        file.gets.should eq "contents"
        file.read_at(18, 8) { |io| io.gets_to_end.should eq "contents" }
      end
    ensure
      File.delete?(path) if path
    end

    it "fails a read another fiber waits on when the IO closes" do
      reader, writer = IO.pipe
      error = Channel(Exception?).new
      spawn do
        reader.gets
        error.send(nil)
      rescue ex
        error.send(ex)
      end
      sleep 10.milliseconds
      reader.close
      error.receive.should be_a(IO::Error)
      writer.close
    end

    it "reads a pipe that refills after a short read" do
      reader, writer = IO.pipe
      reader.read_buffering = false
      writer.sync = true
      spawn do
        3.times do |i|
          sleep 2.milliseconds
          writer.write("chunk#{i}".to_slice)
        end
        writer.close
      end
      buffer = Bytes.new(64)
      received = String.build do |io|
        while (n = reader.read(buffer)) > 0
          io.write(buffer[0, n])
        end
      end
      received.should eq "chunk0chunk1chunk2"
      reader.close
    end

    it "reads every packet a packet-mode pipe holds" do
      fds = uninitialized StaticArray(LibC::Int, 2)
      o_direct = {% if flag?(:aarch64) || flag?(:arm) %} 0o200000 {% else %} 0o40000 {% end %}
      LibC.pipe2(fds, o_direct | LibC::O_CLOEXEC | LibC::O_NONBLOCK).should eq 0
      reader = IO::FileDescriptor.new(fds[0])
      writer = IO::FileDescriptor.new(fds[1])
      reader.read_buffering = false
      writer.sync = true
      buffer = Bytes.new(64)
      writer.write("first".to_slice)
      writer.write("second".to_slice)
      writer.write("third".to_slice)
      {"first", "second", "third"}.each do |packet|
        String.new(buffer[0, reader.read(buffer)]).should eq packet
      end
      reader.close
      writer.close
    end

    it "reads a pipe whose refills switch between the reading fiber and another" do
      reader, writer = IO.pipe
      reader.read_buffering = false
      writer.sync = true
      buffer = Bytes.new(64)
      3.times do |round|
        # Refilled by the reader itself: each read finds the data.
        200.times do |i|
          writer.write("a#{i}".to_slice)
          String.new(buffer[0, reader.read(buffer)]).should eq "a#{i}"
        end
        # Refilled by another fiber after the reader waits.
        20.times do |i|
          spawn { writer.write("b#{round}#{i}".to_slice) }
          String.new(buffer[0, reader.read(buffer)]).should eq "b#{round}#{i}"
        end
      end
      reader.close
      writer.close
    end

    it "times out a read" do
      reader, writer = IO.pipe
      reader.read_timeout = 10.milliseconds
      expect_raises(IO::TimeoutError, "Read timed out") { reader.gets }
      reader.close
      writer.close
    end

    it "talks TCP" do
      server = TCPServer.new("127.0.0.1", 0)
      spawn do
        server.accept? { |client| client.puts client.gets.to_s.upcase }
      end
      socket = TCPSocket.new("127.0.0.1", server.local_address.port)
      socket.puts "echo"
      socket.gets.should eq "ECHO"
      socket.close
      server.close
    end

    it "streams TCP in pieces and in bulk" do
      server = TCPServer.new("127.0.0.1", 0)
      payload = Bytes.new(4 * 1024 * 1024) { |i| i.to_u8! }
      spawn do
        server.accept? do |client|
          client.sync = true
          {"ab", "cd", "e\n"}.each do |piece|
            client.write(piece.to_slice)
            sleep 2.milliseconds
          end
          client.write(payload)
        end
      end
      socket = TCPSocket.new("127.0.0.1", server.local_address.port)
      socket.gets.should eq "abcde"
      received = Bytes.new(payload.size)
      socket.read_fully(received)
      received.should eq payload
      socket.read(Bytes.new(1)).should eq 0
      socket.close
      server.close
    end

    it "reads the end of a TCP stream whose last data came with the hangup" do
      server = TCPServer.new("127.0.0.1", 0)
      client = TCPSocket.new("127.0.0.1", server.local_address.port)
      peer = server.accept
      client.read_buffering = false
      reads = Channel({Int32, Int32}).new
      spawn do
        buffer = Bytes.new(64)
        first = client.read(buffer)
        reads.send({first, client.read(buffer)})
      end
      sleep 10.milliseconds
      peer.write("abc".to_slice)
      peer.close
      select
      when result = reads.receive then result.should eq({3, 0})
      when timeout(2.seconds)     then fail "the read after the hangup never returned"
      end
      client.close
      server.close
    end

    it "exchanges datagrams" do
      a = UDPSocket.new
      a.bind("127.0.0.1", 0)
      b = UDPSocket.new
      b.bind("127.0.0.1", 0)
      b.send("dgram", to: a.local_address)
      message, from = a.receive
      message.should eq "dgram"
      from.should eq b.local_address
      a.close
      b.close
    end

    it "serves HTTP" do
      server = HTTP::Server.new { |context| context.response.print "hi #{context.request.path}" }
      address = server.bind_tcp("127.0.0.1", 0)
      spawn { server.listen }
      done = Channel(Nil).new
      4.times do
        spawn do
          5.times { HTTP::Client.get("http://127.0.0.1:#{address.port}/x").body.should eq "hi /x" }
          done.send(nil)
        end
      end
      4.times { done.receive }
      server.close
    end

    it "resolves names and runs processes" do
      Socket::Addrinfo.resolve("localhost", 80, type: :stream).should_not be_empty
      output = Process.run("echo", ["child"], output: :pipe) { |process| process.output.gets_to_end }
      output.should eq "child\n"
    end

    it "keeps other fibers running while names resolve" do
      done = Channel(Nil).new
      ticks = 0
      spawn do
        5.times { sleep 1.millisecond; ticks += 1 }
        done.send(nil)
      end
      10.times { Socket::Addrinfo.resolve("localhost", 80, type: :stream).should_not be_empty }
      done.receive
      ticks.should eq 5
    end

    it "reports failed lookups" do
      expect_raises(Socket::Addrinfo::Error) do
        Socket::Addrinfo.resolve("localhost", 70000, type: :stream)
      end
      expect_raises(Socket::Addrinfo::Error) do
        Socket::Addrinfo.resolve("name.invalid", 80, type: :stream)
      end
    end
  end
{% end %}
