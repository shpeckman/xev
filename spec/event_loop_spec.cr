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
  end
{% end %}
