require "./spec_helper"

# The workspace compiles the CLI and garnet-math specs in one program.
# Keep that namespace present when testing the PE reader on its own too.
module Garnet::Math
end

# A minimal PE32+ image with one `.idata` section: an import table naming
# *imports* and a delay-load table naming *delayed*.
private def pe_image(imports : Array(String), delayed = [] of String) : Bytes
  io = IO::Memory.new
  le = IO::ByteFormat::LittleEndian
  section_rva = 0x1000_u32
  section_offset = 0x200_u32
  header = 0x80_u32
  optional_size = 240_u16 # PE32+ with 16 data directories

  # Section contents: import descriptors (20 bytes, zero-terminated), delay
  # descriptors (32 bytes, zero-terminated), then the names.
  imports_size = (imports.size + 1) * 20
  delayed_size = (delayed.size + 1) * 32
  names_start = imports_size + delayed_size
  section = IO::Memory.new
  name_offsets = [] of UInt32
  cursor = names_start
  (imports + delayed).each do |name|
    name_offsets << section_rva + cursor
    cursor += name.bytesize + 1
  end
  imports.each_with_index do |_, index|
    3.times { section.write_bytes(0_u32, le) }
    section.write_bytes(name_offsets[index], le)
    section.write_bytes(0_u32, le)
  end
  section.write(Bytes.new(20))
  delayed.each_with_index do |_, index|
    section.write_bytes(1_u32, le)
    section.write_bytes(name_offsets[imports.size + index], le)
    section.write(Bytes.new(24))
  end
  section.write(Bytes.new(32))
  (imports + delayed).each { |name| section << name << '\0' }
  contents = section.to_slice

  io.write(Bytes.new(header))
  io.pos = 0
  io << "MZ"
  io.pos = 0x3c
  io.write_bytes(header, le)
  io.pos = header
  io << "PE\0\0"
  io.write_bytes(0x8664_u16, le)    # machine
  io.write_bytes(1_u16, le)         # sections
  io.write(Bytes.new(12))           # timestamp, symbol table, symbols
  io.write_bytes(optional_size, le) # optional header size
  io.write_bytes(0x22_u16, le)      # characteristics
  optional = io.pos
  io.write_bytes(0x20b_u16, le) # PE32+
  io.write(Bytes.new(106))
  io.write_bytes(16_u32, le) # NumberOfRvaAndSizes
  16.times do |index|
    case index
    when 1
      io.write_bytes(section_rva, le)
      io.write_bytes(imports_size.to_u32, le)
    when 13
      io.write_bytes(delayed.empty? ? 0_u32 : section_rva + imports_size, le)
      io.write_bytes(delayed_size.to_u32, le)
    else
      io.write(Bytes.new(8))
    end
  end
  io.pos.should eq(optional + optional_size)
  io << ".idata\0\0"
  io.write_bytes(contents.size.to_u32, le) # virtual size
  io.write_bytes(section_rva, le)
  io.write_bytes(contents.size.to_u32, le) # raw size
  io.write_bytes(section_offset, le)
  io.write(Bytes.new(16))
  io.write(Bytes.new(section_offset - io.pos))
  io.write(contents)
  io.to_slice
end

describe Garnet::CLI::WindowsRuntime do
  it "reads the import and delay-load tables of a PE image" do
    image = pe_image(["glfw3.dll", "KERNEL32.dll"], delayed: ["SDL3.dll"])
    Garnet::CLI::WindowsRuntime.imports(IO::Memory.new(image)).should eq(["glfw3.dll", "KERNEL32.dll", "SDL3.dll"])
  end

  it "rejects files that are not PE images" do
    expect_raises(Garnet::CLI::WindowsRuntime::FormatError) do
      Garnet::CLI::WindowsRuntime.imports(IO::Memory.new("#!/bin/sh\necho not a PE image\n" + " " * 64))
    end
  end

  it "treats API sets and DLLs in the system directories as provided by Windows" do
    with_tree({"System32/KERNEL32.dll" => ""}) do |root|
      system = [File.join(root, "System32")]
      Garnet::CLI::WindowsRuntime.system?("api-ms-win-crt-runtime-l1-1-0.dll", system).should be_true
      Garnet::CLI::WindowsRuntime.system?("KERNEL32.dll", system).should be_true
      Garnet::CLI::WindowsRuntime.system?("glfw3.dll", system).should be_false
    end
  end

  it "copies the DLLs an executable imports, and theirs, from the search directories" do
    with_tree({"System32/KERNEL32.dll" => ""}) do |root|
      build = File.join(root, "build")
      glfw = File.join(root, "glfw")
      sdl = File.join(root, "sdl")
      deps = File.join(root, "deps")
      {build, glfw, sdl, deps}.each { |dir| Dir.mkdir_p(dir) }
      File.write(File.join(build, "Hello.exe"), pe_image(["glfw3.dll", "KERNEL32.dll", "gc.dll", "missing.dll"], delayed: ["SDL3.dll"]))
      File.write(File.join(build, "gc.dll"), pe_image(["KERNEL32.dll"]))
      File.write(File.join(glfw, "glfw3.dll"), pe_image(["KERNEL32.dll", "api-ms-win-crt-heap-l1-1-0.dll"]))
      File.write(File.join(sdl, "SDL3.dll"), pe_image(["helper.dll"]))
      File.write(File.join(deps, "helper.dll"), pe_image(["KERNEL32.dll"]))
      File.write(File.join(deps, "glfw3.dll"), "a later copy that must not win")

      deployment = Garnet::CLI::WindowsRuntime.deploy(File.join(build, "Hello.exe"), [glfw, sdl, deps], [File.join(root, "System32")])

      deployment.copied.map { |path| File.basename(path) }.should eq(["glfw3.dll", "SDL3.dll", "helper.dll"])
      deployment.missing.should eq(["missing.dll"])
      File.read(File.join(build, "glfw3.dll")).should eq(File.read(File.join(glfw, "glfw3.dll")))
      File.exists?(File.join(build, "KERNEL32.dll")).should be_false
    end
  end

  it "copies the Visual C++ runtime beside the executable from the redistributable folder, even when System32 has it" do
    with_tree({"System32/KERNEL32.dll" => "", "System32/vcruntime140.dll" => "", "System32/msvcp140.dll" => ""}) do |root|
      build = File.join(root, "build")
      redist = File.join(root, "redist")
      deps = File.join(root, "deps")
      {build, redist, deps}.each { |dir| Dir.mkdir_p(dir) }
      File.write(File.join(build, "Hello.exe"), pe_image(["KERNEL32.dll", "VCRUNTIME140.dll", "garnet-spine.dll"]))
      File.write(File.join(deps, "garnet-spine.dll"), pe_image(["MSVCP140.dll", "vcruntime140_1.dll", "api-ms-win-crt-heap-l1-1-0.dll"]))
      File.write(File.join(redist, "VCRUNTIME140.dll"), pe_image(["KERNEL32.dll"]))
      File.write(File.join(redist, "MSVCP140.dll"), pe_image(["KERNEL32.dll", "VCRUNTIME140.dll"]))
      File.write(File.join(redist, "vcruntime140_1.dll"), pe_image(["KERNEL32.dll"]))
      File.write(File.join(deps, "VCRUNTIME140.dll"), "a copy that must not win over the redistributable")

      deployment = Garnet::CLI::WindowsRuntime.deploy(File.join(build, "Hello.exe"), [deps], [File.join(root, "System32")], [redist])

      deployment.copied.map { |path| File.basename(path) }.should eq(["VCRUNTIME140.dll", "garnet-spine.dll", "MSVCP140.dll", "vcruntime140_1.dll"])
      deployment.missing.should be_empty
      File.read(File.join(build, "VCRUNTIME140.dll")).should eq(File.read(File.join(redist, "VCRUNTIME140.dll")))
    end
  end

  it "recognises the Visual C++ runtime DLLs but not the Universal CRT" do
    {"vcruntime140.dll", "VCRUNTIME140_1.dll", "msvcp140.dll", "msvcp140_atomic_wait.dll", "concrt140.dll"}.each do |name|
      Garnet::CLI::WindowsRuntime.vc_runtime?(name).should be_true
    end
    {"ucrtbase.dll", "api-ms-win-crt-runtime-l1-1-0.dll", "msvcrt.dll", "vcruntime140.dll.bak"}.each do |name|
      Garnet::CLI::WindowsRuntime.vc_runtime?(name).should be_false
    end
  end

  it "finds the redistributable runtime from VCToolsRedistDir, then the newest Visual Studio redist" do
    with_tree({"VS/VC/Redist/MSVC/14.29.30133/x64/Microsoft.VC142.CRT/vcruntime140.dll" => "",
               "VS/VC/Redist/MSVC/14.44.35112/x64/Microsoft.VC143.CRT/vcruntime140.dll" => "",
               "VS/VC/Redist/MSVC/v143/MergeModules/x.msm"                              => "",
               "Dev/x64/Microsoft.VC143.CRT/vcruntime140.dll"                           => ""}) do |root|
      Garnet::CLI::WindowsRuntime.redist_dirs(File.join(root, "Dev"), File.join(root, "VS")).should eq([
        File.join(root, "Dev", "x64", "Microsoft.VC143.CRT"),
        File.join(root, "VS", "VC", "Redist", "MSVC", "14.44.35112", "x64", "Microsoft.VC143.CRT"),
      ])
      Garnet::CLI::WindowsRuntime.redist_dirs(nil, nil).should be_empty
    end
  end

  it "searches CRYSTAL_LIBRARY_PATH, then the compiler's directory, then PATH" do
    Garnet::CLI::WindowsRuntime.search_dirs("C:\\crystal\\lib;C:\\glfw\\lib-vc2022;", "C:\\crystal", "C:\\Windows;C:\\crystal\\lib")
      .should eq(["C:\\crystal\\lib", "C:\\glfw\\lib-vc2022", "C:\\crystal", "C:\\Windows"])
  end
end
