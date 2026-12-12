require "./spec_helper"
require "file_utils"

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

describe "links, hints, tee and extended attributes" do
  each_backend do |kind|
    it "creates hard and symbolic links" do
      loop = Xev::Loop.new(kind)
      dir = File.tempname("xev-links")
      Dir.mkdir(dir)
      File.write(File.join(dir, "a"), "data")
      linked = symlinked = missing = nil
      loop.link(Xev::Completion.new, File.join(dir, "a"), File.join(dir, "b")) { |_, _, r| linked = r; nil }
      loop.symlink(Xev::Completion.new, "a", File.join(dir, "c")) { |_, _, r| symlinked = r; nil }
      loop.link(Xev::Completion.new, File.join(dir, "missing"), File.join(dir, "d")) { |_, _, r| missing = r; nil }
      loop.run
      linked.not_nil!.ok?.should be_true
      symlinked.not_nil!.ok?.should be_true
      missing.not_nil!.errno.should eq Errno::ENOENT
      File.read(File.join(dir, "b")).should eq "data"
      File.same?(File.join(dir, "a"), File.join(dir, "b")).should be_true
      File.readlink(File.join(dir, "c")).should eq "a"
      loop.close
    ensure
      FileUtils.rm_rf(dir) if dir
    end

    it "opens beneath a directory" do
      loop = Xev::Loop.new(kind)
      dir = LibC.open(Dir.tempdir, LibC::O_RDONLY | 0o200000 | LibC::O_CLOEXEC) # O_DIRECTORY
      name = File.basename(File.tempname("xev-beneath"))
      File.write(File.join(Dir.tempdir, name), "x")
      inside = outside = nil
      loop.open(Xev::Completion.new, name, dir: dir, resolve: Xev::Resolve::Beneath) { |_, _, r| inside = r; nil }
      loop.open(Xev::Completion.new, "../etc/hostname", dir: dir, resolve: Xev::Resolve::Beneath) { |_, _, r| outside = r; nil }
      loop.run
      fd = inside.not_nil!.value
      fd.should be > 0
      LibC.close(fd)
      outside.not_nil!.errno.should eq Errno::EXDEV
      loop.close
    ensure
      File.delete(File.join(Dir.tempdir, name)) if name
      LibC.close(dir) if dir
    end

    it "gives hints and writes back file ranges" do
      loop = Xev::Loop.new(kind)
      File.tempfile("xev-hints") do |file|
        file.print "x" * 8192
        file.flush
        file = Xev::File.new(file.fd)
        advised = synced = invalid = nil
        file.fadvise(loop, Xev::Completion.new, 0, 0, Xev::Advice::Sequential) { |_, _, r| advised = r; nil }
        file.sync_file_range(loop, Xev::Completion.new, 0, 8192, Xev::SyncRange::Write | Xev::SyncRange::WaitAfter) { |_, _, r| synced = r; nil }
        loop.fadvise(Xev::Completion.new, file.fd, 0, 0, Xev::Advice.new(99)) { |_, _, r| invalid = r; nil }
        loop.run
        advised.not_nil!.ok?.should be_true
        synced.not_nil!.ok?.should be_true
        invalid.not_nil!.errno.should eq Errno::EINVAL
      end.delete
      loop.close
    end

    it "copies pipe data with tee without consuming it" do
      loop = Xev::Loop.new(kind)
      a_r, a_w = IO.pipe
      b_r, b_w = IO.pipe
      a_w.print "tee me"
      copied = nil
      loop.tee(Xev::Completion.new, a_r.fd, b_w.fd, 6) { |_, _, r| copied = r; nil }
      loop.run
      copied.not_nil!.value.should eq 6
      a_r.read_string(6).should eq "tee me"
      b_r.read_string(6).should eq "tee me"
      loop.close
      {a_r, a_w, b_r, b_w}.each(&.close)
    end

    it "sets and reads extended attributes" do
      loop = Xev::Loop.new(kind)
      path = File.tempname("xev-xattr", dir: Dir.current)
      File.write(path, "")
      set = nil
      loop.setxattr(Xev::Completion.new, path, "user.xev", "value".to_slice) { |_, _, r| set = r; nil }
      loop.run
      if set.not_nil!.errno == Errno::EOPNOTSUPP
        # The file system has no user attributes.
        next
      end
      set.not_nil!.ok?.should be_true
      buffer = Bytes.new(16)
      by_path = by_fd = size = again = nil
      File.open(path) do |file|
        loop.getxattr(Xev::Completion.new, path, "user.xev", buffer) { |_, _, r| by_path = r; nil }
        loop.getxattr(Xev::Completion.new, path, "user.xev", Bytes.empty) { |_, _, r| size = r; nil }
        loop.setxattr(Xev::Completion.new, file.fd, "user.xev", "x".to_slice, Xev::XattrMode::Create) { |_, _, r| again = r; nil }
        loop.run
        Xev::File.new(file.fd).getxattr(loop, Xev::Completion.new, "user.xev", buffer) { |_, _, r| by_fd = r; nil }
        loop.run
      end
      String.new(buffer[0, by_path.not_nil!.value]).should eq "value"
      by_fd.not_nil!.value.should eq 5
      size.not_nil!.value.should eq 5
      again.not_nil!.errno.should eq Errno::EEXIST
      loop.close
    ensure
      File.delete(path) if path && File.exists?(path)
    end

    it "sends datagrams with zero-copy sendmsg" do
      loop = Xev::Loop.new(kind)
      server = Xev::UDP.new(LOCALHOST)
      server.bind(LOCALHOST)
      client = Xev::UDP.new(LOCALHOST)
      buffer = Bytes.new(16)
      got = nil
      loop.recv(Xev::Completion.new, server.fd, buffer) { |_, _, r| got = String.new(buffer[0, r.value]); nil }
      loop.sendmsg(Xev::Completion.new, client.fd, "zc".to_slice, server.local_address, zerocopy: true) { |_, _, r| r.value.should eq 2; nil }
      loop.run
      got.should eq "zc"
      server.close(loop) { }
      client.close(loop) { }
      loop.run
      loop.close
    end
  end
end

describe "Runner file operations" do
  each_backend do |kind|
    it "links through a runner" do
      runner = Xev::Runner.new(kind)
      dir = File.tempname("xev-rlinks")
      Dir.mkdir(dir)
      File.write(File.join(dir, "a"), "r")
      runner.symlink("a", File.join(dir, "b")).ok?.should be_true
      runner.link(File.join(dir, "a"), File.join(dir, "c")).ok?.should be_true
      File.read(File.join(dir, "c")).should eq "r"
      runner.close
    ensure
      FileUtils.rm_rf(dir) if dir
    end
  end
end
