require "file_utils"

module Garnet::CLI
  # Ships the DLLs a Windows executable needs beside it.
  #
  # Crystal copies the DLLs named by `@[Link(dll: ...)]` annotations (Boehm
  # GC, iconv, `glfw3.dll`) when it finds them. `WindowsRuntime` covers the
  # rest, such as libraries a target links through `link` flags: it reads the
  # executable's PE import tables and copies each imported DLL that Windows
  # does not provide from the library search directories, then does the same
  # for the DLLs it copied.
  module WindowsRuntime
    # The result of `.deploy`: the DLLs copied beside the executable and the
    # imported DLLs found nowhere.
    record Deployment, copied : Array(String), missing : Array(String)

    # Raised for a file that is not a PE image.
    class FormatError < Exception
    end

    private IMPORT_DIRECTORY       =         1
    private DELAY_IMPORT_DIRECTORY =        13
    private PE32                   = 0x10b_u16
    private PE32_PLUS              = 0x20b_u16

    # The DLL names in the import and delay-load import tables of the PE
    # image at *path*, in table order.
    def self.imports(path : String) : Array(String)
      File.open(path, "rb") { |file| imports(file) }
    end

    # :ditto:
    def self.imports(io : IO) : Array(String)
      Image.new(io).imports
    end

    # Copies every DLL that *executable* needs and that is neither beside it
    # nor part of Windows from the first of *search* that holds it.
    # *system_dirs* hold the DLLs Windows provides (normally `System32`).
    def self.deploy(executable : String, search : Array(String), system_dirs : Array(String)) : Deployment
      directory = File.dirname(executable)
      copied = [] of String
      missing = [] of String
      seen = Set(String).new
      pending = [executable]
      while file = pending.shift?
        imports(file).each do |name|
          next unless seen.add?(name.downcase)
          next if system?(name, system_dirs)
          local = File.join(directory, name)
          if File.file?(local)
            pending << local
          elsif source = search.map { |dir| File.join(dir, name) }.find { |candidate| File.file?(candidate) }
            File.copy(source, local)
            copied << local
            pending << local
          else
            missing << name
          end
        end
      end
      Deployment.new(copied, missing)
    end

    # Whether Windows provides *name*: an API set (`api-ms-win-*`,
    # `ext-ms-*`) or a DLL in one of *system_dirs*.
    def self.system?(name : String, system_dirs : Array(String)) : Bool
      lower = name.downcase
      return true if lower.starts_with?("api-ms-win-") || lower.starts_with?("ext-ms-")
      system_dirs.any? { |dir| File.file?(File.join(dir, name)) }
    end

    # The directories `.deploy` searches, in Crystal's order:
    # *library_path* (`CRYSTAL_LIBRARY_PATH`), the compiler's directory, then
    # *path* (`PATH`), all `;`-separated.
    def self.search_dirs(library_path : String, compiler_dir : String?, path : String) : Array(String)
      dirs = library_path.split(';').reject(&.empty?)
      compiler_dir.try { |dir| dirs << dir }
      dirs.concat(path.split(';').reject(&.empty?))
      dirs.uniq
    end

    # Reads the import tables of a PE image.
    private struct Image
      record Section, address : UInt32, size : UInt32, offset : UInt32

      @sections = [] of Section
      @directories = [] of Tuple(UInt32, UInt32)

      def initialize(@io : IO)
        raise FormatError.new("not a PE image (no MZ header)") unless read_bytes(0, 2) == "MZ".to_slice
        header = u32(0x3c)
        raise FormatError.new("not a PE image (no PE signature)") unless read_bytes(header, 4) == Bytes[0x50, 0x45, 0, 0]
        coff = header + 4
        section_count = u16(coff + 2)
        optional_size = u16(coff + 16)
        optional = coff + 20
        magic = u16(optional)
        count_offset, directory_offset = case magic
                                         when PE32      then {92, 96}
                                         when PE32_PLUS then {108, 112}
                                         else                raise FormatError.new("unknown PE optional header magic 0x#{magic.to_s(16)}")
                                         end
        count = Math.min(u32(optional + count_offset), 16_u32)
        count.times do |index|
          entry = optional + directory_offset + index * 8
          @directories << {u32(entry), u32(entry + 4)}
        end
        table = optional + optional_size
        section_count.times do |index|
          entry = table + index * 40
          virtual_size = u32(entry + 8)
          raw_size = u32(entry + 16)
          @sections << Section.new(u32(entry + 12), Math.max(virtual_size, raw_size), u32(entry + 20))
        end
      end

      def imports : Array(String)
        names = [] of String
        each_descriptor(IMPORT_DIRECTORY, 20, 12) { |name| names << name }
        each_descriptor(DELAY_IMPORT_DIRECTORY, 32, 4) { |name| names << name }
        names
      end

      # Yields the DLL name of each *size*-byte descriptor in directory
      # *index*, whose name RVA sits at *name_field*. A zero name ends the table.
      private def each_descriptor(index : Int32, size : Int32, name_field : Int32, &) : Nil
        address, _ = @directories[index]? || return
        return if address == 0
        offset = file_offset(address) || return
        loop do
          name_address = u32(offset + name_field)
          break if name_address == 0
          name_offset = file_offset(name_address) || raise FormatError.new("import name outside every section")
          yield c_string(name_offset)
          offset += size
        end
      end

      private def file_offset(address : UInt32) : UInt32?
        @sections.find { |section| section.address <= address < section.address &+ section.size }.try do |section|
          address - section.address + section.offset
        end
      end

      private def c_string(offset : UInt32) : String
        @io.seek(offset)
        String.build do |builder|
          256.times do
            byte = @io.read_byte || raise FormatError.new("truncated import name")
            break if byte == 0
            builder.write_byte(byte)
          end
        end
      end

      private def read_bytes(offset, count : Int32) : Bytes
        @io.seek(offset)
        bytes = Bytes.new(count)
        @io.read_fully(bytes)
        bytes
      rescue IO::EOFError
        raise FormatError.new("truncated PE image")
      end

      private def u16(offset) : UInt16
        IO::ByteFormat::LittleEndian.decode(UInt16, read_bytes(offset, 2))
      end

      private def u32(offset) : UInt32
        IO::ByteFormat::LittleEndian.decode(UInt32, read_bytes(offset, 4))
      end
    end
  end
end
