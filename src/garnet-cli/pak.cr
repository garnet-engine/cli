require "digest/sha256"
require "file_utils"
require "json"

module Garnet::CLI
  # Standalone `.pak` archive tool matching `Garnet::Content::Pak` ("GPAK" v1)
  # with pure-Crystal LZ4 block compression and SHA-256 verification.
  module Pak
    MAGIC       = "GPAK".to_slice
    VERSION     =  1_u32
    HEADER_SIZE = 32_u64
    ALIGNMENT   = 16_u64
    SIDECAR     = ".garnet.json"

    INCOMPRESSIBLE_EXTENSIONS = Set{
      ".png", ".jpg", ".jpeg", ".webp", ".ktx2", ".avif", ".gif",
      ".ogg", ".opus", ".mp3", ".flac", ".aac", ".m4a",
      ".mp4", ".webm", ".mkv",
      ".zip", ".gz", ".bz2", ".xz", ".zst", ".br", ".lz4", ".woff2",
    }

    enum Compression : UInt8
      None = 0
      LZ4  = 1

      def self.parse_name(name : String) : self
        case name.downcase
        when "none", "store", "raw" then None
        when "lz4"                  then LZ4
        else                             raise Error.new("Unknown pak compression #{name.inspect} (expected lz4 or none)")
        end
      end

      def label : String
        none? ? "none" : "lz4"
      end
    end

    record Entry,
      path : String,
      offset : UInt64,
      stored_size : UInt64,
      original_size : UInt64,
      compression : Compression,
      sha256 : String do
      def to_json(json : JSON::Builder) : Nil
        json.object do
          json.field "path", path
          json.field "offset", offset
          json.field "stored_size", stored_size
          json.field "original_size", original_size
          json.field "compression", compression.label
          json.field "sha256", sha256
        end
      end
    end

    # Pure-Crystal LZ4 block codec compatible with `Garnet::Content::LZ4`.
    module LZ4
      private MIN_MATCH     =  4
      private HASH_LOG      = 14
      private HASH_SIZE     = 1 << HASH_LOG
      private MAX_DISTANCE  =            65_535
      private MFLIMIT       =                12
      private LAST_LITERALS =                 5
      private HASH_PRIME    = 2_654_435_761_u32

      def self.compress(input : Bytes) : Bytes
        size = input.size
        return Bytes.empty if size == 0
        output = IO::Memory.new(size + (size // 255) + 16)
        if size < MFLIMIT + 1
          write_literals(output, input, 0, size)
          return output.to_slice.dup
        end

        table = Slice(Int32).new(HASH_SIZE, -1)
        src = input.to_unsafe
        limit = size - MFLIMIT
        match_limit = size - LAST_LITERALS
        anchor = 0
        table[hash4(src, 0)] = 0
        pos = 1

        while pos <= limit
          pos, match_pos = find_match(src, table, pos, limit)
          break if match_pos < 0
          while pos > anchor && match_pos > 0 && src[pos - 1] == src[match_pos - 1]
            pos -= 1
            match_pos -= 1
          end
          offset = pos - match_pos
          match_end = extend_match(src, match_pos + MIN_MATCH, pos + MIN_MATCH, match_limit)
          write_sequence(output, input, anchor, pos - anchor, offset, match_end - pos - MIN_MATCH)
          pos = match_end
          anchor = pos
          break if pos > limit
          table[hash4(src, pos - 2)] = pos - 2
        end

        write_literals(output, input, anchor, size - anchor)
        output.to_slice.dup
      end

      def self.decompress(input : Bytes, uncompressed_size : Int32) : Bytes
        return Bytes.empty if empty_decompress?(input, uncompressed_size)
        output = Bytes.new(uncompressed_size)
        src = input.to_unsafe
        dst = output.to_unsafe
        src_pos = 0
        src_size = input.size
        dst_pos = 0

        while src_pos < src_size
          src_pos, dst_pos, done = decode_sequence(src, src_pos, src_size, dst, dst_pos, uncompressed_size)
          break if done
        end
        raise Error.new("LZ4 decompressed size mismatch: expected #{uncompressed_size}, got #{dst_pos}") unless dst_pos == uncompressed_size
        output
      end

      private def self.empty_decompress?(input : Bytes, uncompressed_size : Int32) : Bool
        raise Error.new("Invalid LZ4 uncompressed size: #{uncompressed_size}") if uncompressed_size < 0
        if uncompressed_size == 0
          raise Error.new("Unexpected trailing bytes in empty LZ4 block") unless input.empty?
          return true
        end
        raise Error.new("Empty LZ4 block for non-empty output") if input.empty?
        false
      end

      private def self.decode_sequence(src : Pointer(UInt8), src_pos : Int32, src_size : Int32,
                                       dst : Pointer(UInt8), dst_pos : Int32, uncompressed_size : Int32) : {Int32, Int32, Bool}
        token = src[src_pos]
        src_pos += 1
        lit_len, src_pos = read_ext_length(src, src_pos, src_size, (token >> 4).to_i32, uncompressed_size - dst_pos, "literal")
        raise Error.new("Truncated LZ4 literals") if lit_len > src_size - src_pos
        raise Error.new("LZ4 literal output overflow") if lit_len > uncompressed_size - dst_pos
        if lit_len > 0
          (dst + dst_pos).copy_from(src + src_pos, lit_len)
          src_pos += lit_len
          dst_pos += lit_len
        end
        return {src_pos, dst_pos, true} if src_pos == src_size
        offset, src_pos = read_match_offset(src, src_pos, src_size, dst_pos)
        match_extra, src_pos = read_ext_length(src, src_pos, src_size, (token & 0x0F).to_i32, uncompressed_size - dst_pos - MIN_MATCH, "match")
        match_len = match_extra + MIN_MATCH
        raise Error.new("LZ4 match output overflow") if match_len > uncompressed_size - dst_pos
        copy_match(dst, dst_pos, offset, match_len)
        {src_pos, dst_pos + match_len, false}
      end

      private def self.read_match_offset(src : Pointer(UInt8), src_pos : Int32, src_size : Int32, dst_pos : Int32) : {Int32, Int32}
        raise Error.new("Truncated LZ4 match offset") if src_size - src_pos < 2
        offset = src[src_pos].to_i32 | (src[src_pos + 1].to_i32 << 8)
        raise Error.new("Invalid LZ4 match offset: #{offset}") if offset == 0 || offset > dst_pos
        {offset, src_pos + 2}
      end

      private def self.find_match(src : Pointer(UInt8), table : Slice(Int32), pos : Int32, limit : Int32) : {Int32, Int32}
        step = 1
        search_match_nb = 1 << 6
        while pos <= limit
          hash = hash4(src, pos)
          candidate = table[hash]
          table[hash] = pos
          if candidate >= 0 && (pos - candidate) <= MAX_DISTANCE && match4?(src, candidate, pos)
            return {pos, candidate}
          end
          pos += step
          step = search_match_nb >> 6
          search_match_nb += 1
        end
        {pos, -1}
      end

      private def self.extend_match(src : Pointer(UInt8), ref_pos : Int32, match_pos : Int32, match_limit : Int32) : Int32
        while match_pos < match_limit && src[match_pos] == src[ref_pos]
          match_pos += 1
          ref_pos += 1
        end
        match_pos
      end

      private def self.read_ext_length(src : Pointer(UInt8), src_pos : Int32, src_size : Int32,
                                       base : Int32, remaining : Int32, label : String) : {Int32, Int32}
        length = base
        return {length, src_pos} unless base == 15
        loop do
          raise Error.new("Truncated LZ4 #{label} length") if src_pos >= src_size
          extra = src[src_pos]
          src_pos += 1
          length += extra.to_i32
          raise Error.new("LZ4 #{label} length overflow") if length > remaining
          break if extra < 255
        end
        {length, src_pos}
      end

      private def self.copy_match(dst : Pointer(UInt8), dst_pos : Int32, offset : Int32, match_len : Int32) : Nil
        ref_pos = dst_pos - offset
        if offset >= match_len
          (dst + dst_pos).copy_from(dst + ref_pos, match_len)
        else
          match_len.times { |index| dst[dst_pos + index] = dst[ref_pos + index] }
        end
      end

      private def self.hash4(ptr : Pointer(UInt8), index : Int32) : Int32
        value = ptr[index].to_u32 |
                (ptr[index + 1].to_u32 << 8) |
                (ptr[index + 2].to_u32 << 16) |
                (ptr[index + 3].to_u32 << 24)
        ((value &* HASH_PRIME) >> (32 - HASH_LOG)).to_i32
      end

      private def self.match4?(ptr : Pointer(UInt8), left : Int32, right : Int32) : Bool
        ptr[left] == ptr[right] &&
          ptr[left + 1] == ptr[right + 1] &&
          ptr[left + 2] == ptr[right + 2] &&
          ptr[left + 3] == ptr[right + 3]
      end

      private def self.write_length(io : IO, length : Int32) : Nil
        remaining = length
        while remaining >= 255
          io.write_byte(255_u8)
          remaining -= 255
        end
        io.write_byte(remaining.to_u8)
      end

      private def self.write_literals(io : IO, input : Bytes, start : Int32, length : Int32) : Nil
        lit_token = length < 15 ? length : 15
        io.write_byte((lit_token << 4).to_u8)
        write_length(io, length - 15) if length >= 15
        io.write(input[start, length]) if length > 0
      end

      private def self.write_sequence(io : IO, input : Bytes, lit_start : Int32, lit_len : Int32,
                                      offset : Int32, match_len : Int32) : Nil
        lit_token = lit_len < 15 ? lit_len : 15
        match_token = match_len < 15 ? match_len : 15
        io.write_byte(((lit_token << 4) | match_token).to_u8)
        write_length(io, lit_len - 15) if lit_len >= 15
        io.write(input[lit_start, lit_len]) if lit_len > 0
        io.write_byte((offset & 0xFF).to_u8)
        io.write_byte(((offset >> 8) & 0xFF).to_u8)
        write_length(io, match_len - 15) if match_len >= 15
      end
    end

    # Packs every file under *directory* into a `.pak` archive at *output*.
    def self.pack(directory : String, output : String, *,
                  compression : Compression = Compression::LZ4,
                  manifest_path : String? = nil,
                  exclude_dotfiles : Bool = true,
                  exclude_sidecars : Bool = true) : Array(Entry)
      root = File.realpath(directory)
      raise Error.new("Not a directory: #{directory}") unless Dir.exists?(root)

      files = [] of {String, String}
      walk(root, "", exclude_dotfiles, exclude_sidecars, files)
      if manifest_path
        raise Error.new("Manifest file not found: #{manifest_path}") unless File.file?(manifest_path)
        unless files.any? { |(virtual_path, _)| virtual_path == "manifest.json" }
          files << {"manifest.json", File.realpath(manifest_path)}
        end
      end
      files.sort_by!(&.[0])

      target = File.expand_path(output)
      FileUtils.mkdir_p(File.dirname(target))
      temp = "#{target}.tmp-#{Process.pid}"
      entries = [] of Entry
      begin
        File.open(temp, "wb") do |io|
          io.write(Bytes.new(HEADER_SIZE.to_i32, 0_u8))
          offset = HEADER_SIZE
          files.each do |(virtual_path, full_path)|
            entry, offset = write_entry(io, virtual_path, full_path, offset, compression)
            entries << entry
          end
          write_index_and_header(io, entries, offset)
        end
        File.rename(temp, target)
      rescue error
        File.delete?(temp)
        raise error
      end
      entries
    end

    # Lists all entries in *archive_path*.
    def self.list(archive_path : String) : Array(Entry)
      raise Error.new("Archive not found: #{archive_path}") unless File.file?(archive_path)
      File.open(archive_path, "rb") { |io| read_index(io) }
    end

    # Verifies header, index, decompression, and SHA-256 digests of every entry.
    def self.verify(archive_path : String) : Array(Entry)
      raise Error.new("Archive not found: #{archive_path}") unless File.file?(archive_path)
      File.open(archive_path, "rb") do |io|
        entries = read_index(io)
        entries.each { |entry| read_entry_bytes(io, entry, verify: true) }
        entries
      end
    end

    # Extracts every entry from *archive_path* into *destination*.
    def self.unpack(archive_path : String, destination : String, *, verify : Bool = true) : Array(Entry)
      raise Error.new("Archive not found: #{archive_path}") unless File.file?(archive_path)
      root = File.expand_path(destination)
      Dir.mkdir_p(root)
      File.open(archive_path, "rb") do |io|
        entries = read_index(io)
        entries.each do |entry|
          data = read_entry_bytes(io, entry, verify: verify)
          target = File.join(root, entry.path)
          FileUtils.mkdir_p(File.dirname(target))
          File.write(target, data)
        end
        entries
      end
    end

    private def self.normalize_path(path : String) : String
      if path.empty? || path.includes?('\\') || path.includes?(':') || path.includes?('\0')
        raise Error.new("Invalid archive path: #{path}")
      end
      parts = path.split('/')
      if parts.any? { |part| part.empty? || part == "." || part == ".." }
        raise Error.new("Archive path must be normalized and relative: #{path}")
      end
      path
    end

    private def self.walk(root : String, relative : String, exclude_dotfiles : Bool,
                          exclude_sidecars : Bool, files : Array({String, String})) : Nil
      dir = relative.empty? ? root : File.join(root, relative)
      Dir.children(dir).sort.each do |name|
        next if exclude_dotfiles && name.starts_with?('.')
        child_rel = relative.empty? ? name : "#{relative}/#{name}"
        child_full = File.join(root, child_rel)
        info = File.info?(child_full, follow_symlinks: true)
        next unless info
        if info.directory?
          walk(root, child_rel, exclude_dotfiles, exclude_sidecars, files)
        elsif info.file?
          next if exclude_sidecars && name.ends_with?(SIDECAR)
          files << {normalize_path(child_rel), child_full}
        end
      end
    end

    private def self.write_entry(io : IO, virtual_path : String, full_path : String,
                                 offset : UInt64, compression : Compression) : {Entry, UInt64}
      bytes = File.open(full_path, "rb", &.getb_to_end)
      digest = Digest::SHA256.hexdigest(bytes)
      chosen = Compression::None
      payload = bytes
      if compression.lz4? && bytes.size > 0 && !INCOMPRESSIBLE_EXTENSIONS.includes?(File.extname(virtual_path).downcase)
        compressed = LZ4.compress(bytes)
        if compressed.size < bytes.size
          chosen = Compression::LZ4
          payload = compressed
        end
      end

      rem = offset % ALIGNMENT
      if rem != 0
        pad = (ALIGNMENT - rem).to_i32
        io.write(Bytes.new(pad, 0_u8))
        offset += pad.to_u64
      end

      entry_offset = offset
      io.write(payload) unless payload.empty?
      offset += payload.size.to_u64
      entry = Entry.new(virtual_path, entry_offset, payload.size.to_u64, bytes.size.to_u64, chosen, digest)
      {entry, offset}
    end

    private def self.write_index_and_header(io : IO, entries : Array(Entry), index_offset : UInt64) : Nil
      index_io = IO::Memory.new
      entries.each do |entry|
        path_bytes = entry.path.to_slice
        index_io.write_bytes(path_bytes.size.to_u16, IO::ByteFormat::LittleEndian)
        index_io.write(path_bytes)
        index_io.write_byte(entry.compression.value)
        index_io.write_byte(0_u8)
        index_io.write_bytes(entry.offset, IO::ByteFormat::LittleEndian)
        index_io.write_bytes(entry.stored_size, IO::ByteFormat::LittleEndian)
        index_io.write_bytes(entry.original_size, IO::ByteFormat::LittleEndian)
        index_io.write(entry.sha256.hexbytes)
      end
      index_bytes = index_io.to_slice
      io.write(index_bytes)

      io.seek(0)
      io.write(MAGIC)
      io.write_bytes(VERSION, IO::ByteFormat::LittleEndian)
      io.write_bytes(0_u32, IO::ByteFormat::LittleEndian)
      io.write_bytes(entries.size.to_u32, IO::ByteFormat::LittleEndian)
      io.write_bytes(index_offset, IO::ByteFormat::LittleEndian)
      io.write_bytes(index_bytes.size.to_u64, IO::ByteFormat::LittleEndian)
      io.flush
    end

    private def self.read_index(io : File) : Array(Entry)
      file_size = io.info.size.to_u64
      raise Error.new("Truncated .pak header") if file_size < HEADER_SIZE
      header = Bytes.new(HEADER_SIZE.to_i32)
      io.read_fully(header)
      raise Error.new("Invalid .pak magic") unless header[0, 4] == MAGIC

      hdr = IO::Memory.new(header)
      hdr.seek(4)
      version = hdr.read_bytes(UInt32, IO::ByteFormat::LittleEndian)
      raise Error.new("Unsupported .pak version: #{version}") unless version == VERSION
      flags = hdr.read_bytes(UInt32, IO::ByteFormat::LittleEndian)
      raise Error.new("Unsupported .pak flags: #{flags}") unless flags == 0_u32
      count = hdr.read_bytes(UInt32, IO::ByteFormat::LittleEndian)
      index_offset = hdr.read_bytes(UInt64, IO::ByteFormat::LittleEndian)
      index_size = hdr.read_bytes(UInt64, IO::ByteFormat::LittleEndian)
      if index_offset < HEADER_SIZE || index_offset > file_size || index_size > file_size - index_offset
        raise Error.new("Invalid .pak index bounds")
      end

      io.seek(index_offset.to_i64)
      index_bytes = Bytes.new(index_size.to_i32)
      io.read_fully(index_bytes)
      index_io = IO::Memory.new(index_bytes)
      entries = [] of Entry
      seen = Set(String).new
      count.times do
        entry = read_index_entry(index_io, index_bytes.size, index_offset, seen)
        entries << entry
        seen << entry.path
      end
      raise Error.new("Trailing bytes in .pak index") unless index_io.pos == index_bytes.size
      entries
    end

    private def self.read_index_entry(index_io : IO::Memory, index_len : Int32, index_offset : UInt64, seen : Set(String)) : Entry
      raise Error.new("Truncated .pak index entry") if index_io.pos + 2 > index_len
      path_len = index_io.read_bytes(UInt16, IO::ByteFormat::LittleEndian).to_i32
      raise Error.new("Truncated .pak index entry") if index_io.pos + path_len + 58 > index_len
      path_slice = Bytes.new(path_len)
      index_io.read_fully(path_slice)
      path = normalize_path(String.new(path_slice))
      comp_byte = index_io.read_byte || raise Error.new("Truncated .pak index entry")
      compression = Compression.from_value?(comp_byte) || raise Error.new("Unsupported compression #{comp_byte}")
      reserved = index_io.read_byte || raise Error.new("Truncated .pak index entry")
      raise Error.new("Unsupported entry flags for #{path}") unless reserved == 0_u8
      offset = index_io.read_bytes(UInt64, IO::ByteFormat::LittleEndian)
      stored_size = index_io.read_bytes(UInt64, IO::ByteFormat::LittleEndian)
      original_size = index_io.read_bytes(UInt64, IO::ByteFormat::LittleEndian)
      digest = Bytes.new(32)
      index_io.read_fully(digest)
      if offset < HEADER_SIZE || offset > index_offset || stored_size > index_offset - offset
        raise Error.new("Archive entry payload out of bounds: #{path}")
      end
      raise Error.new("Duplicate archive entry: #{path}") if seen.includes?(path)
      Entry.new(path, offset, stored_size, original_size, compression, digest.hexstring)
    end

    private def self.read_entry_bytes(io : File, entry : Entry, *, verify : Bool) : Bytes
      io.seek(entry.offset.to_i64)
      raw = Bytes.new(entry.stored_size.to_i32)
      io.read_fully(raw)
      data = case entry.compression
             in .none? then raw
             in .lz4?  then LZ4.decompress(raw, entry.original_size.to_i32)
             end
      if verify
        actual = Digest::SHA256.hexdigest(data)
        raise Error.new("SHA-256 mismatch for #{entry.path}: expected #{entry.sha256}, got #{actual}") unless actual == entry.sha256
      end
      data
    end
  end
end
