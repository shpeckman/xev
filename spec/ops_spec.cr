require "./spec_helper"

describe "completion-free overloads" do
  each_backend do |kind|
    it "returns the completion it allocated" do
      loop = Xev::Loop.new(kind)
      fired = false
      c = loop.timer(1.millisecond) { fired = true; nil }
      c.state.dead?.should be_false
      loop.run
      fired.should be_true
      c.state.dead?.should be_true
      loop.close
    end

    it "lets the returned completion be canceled" do
      loop = Xev::Loop.new(kind)
      result = nil
      c = loop.timer(10.seconds) { |_, _, r| result = r; nil }
      loop.cancel(c, Xev::Completion.new) { }
      loop.run
      result.not_nil!.canceled?.should be_true
      loop.close
    end

    it "drives TCP watchers without caller completions" do
      loop = Xev::Loop.new(kind)
      server = Xev::TCP.new(LOCALHOST)
      server.bind(LOCALHOST)
      server.listen
      client = Xev::TCP.new(LOCALHOST)
      received = ""
      buffer = Bytes.new(16)
      server.accept(loop) do |l, _, peer|
        peer.as(Xev::TCP).read(l, buffer) do |l2, _, r|
          received = String.new(buffer[0, r.value])
          peer.as(Xev::TCP).close(l2) { }
          nil
        end
        nil
      end
      client.connect(loop, server.local_address) do |l|
        client.write(l, "hello".to_slice) { |l2| client.close(l2) { }; nil }
        nil
      end
      loop.run
      received.should eq "hello"
      server.close(loop) { }
      loop.run
      loop.close
    end

    it "waits on an Async without a caller completion" do
      loop = Xev::Loop.new(kind)
      async = Xev::Async.new
      woken = false
      async.wait(loop) { woken = true; nil }
      async.notify
      loop.run
      woken.should be_true
      async.close
      loop.close
    end
  end
end
