module Xev
  # Watches files and directories for changes with Linux inotify.
  #
  # One watcher holds any number of watched paths; `#wait` delivers the
  # events read in one go, in kernel order.
  #
  # ```
  # watcher = Xev::Inotify.new
  # wd = watcher.add("/tmp", :create | :delete)
  # watcher.wait(loop, c) do |_, _, events|
  #   events.as(Array).each { |e| puts "#{e.name} #{e.mask}" }
  #   Xev::Action::Rearm
  # end
  # ```
  class Inotify
    include Ops

    # What to watch for and what happened, as in inotify(7).
    @[Flags]
    enum Events : UInt32
      Access       = 0x00000001
      Modify       = 0x00000002
      Attrib       = 0x00000004
      CloseWrite   = 0x00000008
      CloseNoWrite = 0x00000010
      Open         = 0x00000020
      MovedFrom    = 0x00000040
      MovedTo      = 0x00000080
      Create       = 0x00000100
      Delete       = 0x00000200
      DeleteSelf   = 0x00000400
      MoveSelf     = 0x00000800
      # Set in results only: the watched file system was unmounted.
      Unmount = 0x00002000
      # Set in results only: the kernel's event queue overflowed and events
      # were lost.
      Overflow = 0x00004000
      # Set in results only: the watch was removed, explicitly or because
      # its target went away.
      Ignored = 0x00008000
      # Watch only directories.
      OnlyDir = 0x01000000
      # Do not follow a symlink being watched.
      DontFollow = 0x02000000
      # Ignore events on children unlinked from a watched directory.
      ExclUnlink = 0x04000000
      # Add to the mask of an existing watch instead of replacing it.
      MaskAdd = 0x20000000
      # Set in results only: the subject is a directory.
      IsDir = 0x40000000
      # Remove the watch after its first event.
      Oneshot = 0x80000000_u32

      # Every change event.
      Changes = Modify | Attrib | CloseWrite | MovedFrom | MovedTo | Create | Delete | DeleteSelf | MoveSelf
    end

    # One inotify event.
    record Event,
      # Watch descriptor returned by `Inotify#add`.
      wd : Int32,
      mask : Events,
      # Links the `MovedFrom` and `MovedTo` events of one rename.
      cookie : UInt32,
      # Name of the child inside a watched directory, `nil` for the watched
      # path itself.
      name : String? do
      def directory? : Bool
        mask.is_dir?
      end
    end

    @fd : Int32
    @buffer : Bytes

    # Creates a watcher whose reads take up to *buffer_size* bytes of events
    # at a time; a buffer too small for one event fails with `EINVAL`.
    def initialize(buffer_size : Int32 = 4096)
      @fd = LibXev.inotify_init1(LibXev::IN_NONBLOCK | LibXev::IN_CLOEXEC)
      raise RuntimeError.from_errno("inotify_init1") if @fd < 0
      @buffer = Bytes.new(buffer_size)
    end

    # Watches *path* for *events*; returns its watch descriptor. Adding a
    # path twice returns the same descriptor and replaces its mask unless it
    # includes `Events::MaskAdd`.
    def add(path : Path | String, events : Events = Events::Changes) : Int32
      path = path.to_s
      raise ArgumentError.new("Path contains a null byte") if path.includes?('\0')
      wd = LibXev.inotify_add_watch(@fd, path, events.value)
      raise RuntimeError.from_errno("inotify_add_watch #{path.inspect}") if wd < 0
      wd
    end

    # Stops watching *wd*; its last event carries `Events::Ignored`.
    def remove(wd : Int32) : Nil
      raise RuntimeError.from_errno("inotify_rm_watch") if LibXev.inotify_rm_watch(@fd, wd) < 0
    end

    # Runs *block* with the next batch of events. Return `Action::Rearm` to
    # keep waiting.
    def wait(loop : Loop, c : Completion, &block : Loop, Completion, Array(Event) | Error -> Action?) : Nil
      buffer = @buffer
      loop.read(c, @fd, buffer) do |l, comp, r|
        if error = r.error
          next block.call(l, comp, error)
        end
        block.call(l, comp, Inotify.parse(buffer[0, r.value]))
      end
    end

    # :nodoc:
    def self.parse(bytes : Bytes) : Array(Event)
      events = [] of Event
      offset = 0
      header = sizeof(LibXev::InotifyEvent)
      while offset + header <= bytes.size
        raw = (bytes.to_unsafe + offset).as(LibXev::InotifyEvent*).value
        name = nil
        if raw.len > 0
          name = String.new(bytes[offset + header, raw.len], truncate_at_null: true)
        end
        events << Event.new(raw.wd, Events.new(raw.mask), raw.cookie, name)
        offset += header + raw.len
      end
      events
    end

    # Closes the inotify fd. Call only while no wait is active.
    def close : Nil
      return if @fd < 0
      LibC.close(@fd)
      @fd = -1
    end

    def finalize
      close
    end
  end
end
