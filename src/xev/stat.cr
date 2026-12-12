module Xev
  # File metadata returned by `Loop#stat`, read with statx(2).
  struct Stat
    # File type, from the mode bits.
    enum Type # semcheck:disable EnumBaseType (never stored; public API)
      File
      Directory
      Symlink
      Pipe
      Socket
      CharacterDevice
      BlockDevice
      Unknown
    end

    # Returns the size in bytes.
    getter size : UInt64

    # Returns the permission and type bits, as in `st_mode`.
    getter mode : UInt32

    getter uid : UInt32
    getter gid : UInt32

    # Returns the inode number.
    getter inode : UInt64

    # Returns the number of hard links.
    getter links : UInt32

    # Returns the number of 512-byte blocks allocated.
    getter blocks : UInt64

    # Returns the preferred I/O block size.
    getter block_size : UInt32

    # Returns the last access time.
    getter access_time : Time

    # Returns the last content modification time.
    getter modification_time : Time

    # Returns the last status change time.
    getter change_time : Time

    # Returns the creation time, or `nil` when the file system does not
    # report it.
    getter birth_time : Time?

    # :nodoc:
    def initialize(statx : LibXev::Statx)
      @size = statx.stx_size
      @mode = statx.stx_mode.to_u32
      @uid = statx.stx_uid
      @gid = statx.stx_gid
      @inode = statx.stx_ino
      @links = statx.stx_nlink
      @blocks = statx.stx_blocks
      @block_size = statx.stx_blksize
      @access_time = time(statx.stx_atime)
      @modification_time = time(statx.stx_mtime)
      @change_time = time(statx.stx_ctime)
      @birth_time = statx.stx_mask & LibXev::STATX_BTIME != 0 ? time(statx.stx_btime) : nil
    end

    # Returns the file type.
    def type : Type
      case @mode & 0o170000
      when 0o100000 then Type::File
      when 0o040000 then Type::Directory
      when 0o120000 then Type::Symlink
      when 0o010000 then Type::Pipe
      when 0o140000 then Type::Socket
      when 0o020000 then Type::CharacterDevice
      when 0o060000 then Type::BlockDevice
      else               Type::Unknown
      end
    end

    # Returns the permission bits.
    def permissions : ::File::Permissions
      ::File::Permissions.new((@mode & 0o7777).to_i16)
    end

    def file? : Bool
      type.file?
    end

    def directory? : Bool
      type.directory?
    end

    def symlink? : Bool
      type.symlink?
    end

    private def time(ts : LibXev::StatxTimestamp) : Time
      Time.unix(ts.tv_sec) + ts.tv_nsec.nanoseconds
    end
  end
end
