require "json"
require "file_utils"
require "./build"
require "./pak"

module Garnet::CLI
  # Files that carry license terms.
  module Notices
    PATTERN = /\A(LICEN[CS]E|COPYING|NOTICE|COPYRIGHT)([._-].*)?\z/i

    # License files directly in *dir*.
    def self.in(dir : String) : Array(String)
      return [] of String unless Dir.exists?(dir)
      Dir.children(dir).sort.select { |child| child.matches?(PATTERN) && File.file?(File.join(dir, child)) }.map { |child| File.join(dir, child) }
    end

    # Copies *dir*'s license files into *destination*. Returns whether any existed.
    def self.copy(dir : String, destination : String) : Bool
      files = self.in(dir)
      return false if files.empty?
      Dir.mkdir_p(destination)
      files.each { |file| File.copy(file, File.join(destination, File.basename(file))) }
      true
    end

    # Directories under `native/vendor` of *shard_dir* (to *depth*) holding
    # license files, relative to the shard: the third-party code a shard's
    # native library compiles in.
    def self.vendored(shard_dir : String, depth : Int32 = 3) : Array(String)
      found = [] of String
      walk(File.join(shard_dir, "native", "vendor"), "native/vendor", depth, found)
      found
    end

    private def self.walk(dir : String, relative : String, depth : Int32, found : Array(String)) : Nil
      return unless Dir.exists?(dir)
      found << relative unless self.in(dir).empty?
      return if depth == 0
      Dir.children(dir).sort.each do |child|
        next if child.starts_with?('.')
        path = File.join(dir, child)
        walk(path, "#{relative}/#{child}", depth - 1, found) if File.info?(path, follow_symlinks: false).try(&.directory?)
      end
    end

    # Copies the notices of every shard in *shards* and its vendored native
    # code into `licenses/<shard>/`. Returns the shards with notices.
    def self.collect(shards : Enumerable(ShardManifest), licenses : String) : Array(String)
      shards.compact_map do |shard|
        next if shard.name.starts_with?(Project::ROOT_PREFIX)
        destination = File.join(licenses, shard.name)
        copied = copy(shard.dir, destination)
        vendored(shard.dir).each do |relative|
          copied = copy(File.join(shard.dir, relative), File.join(destination, relative)) || copied
        end
        shard.name if copied
      end
    end
  end

  # Copies the non-system dynamic libraries an executable loads into a
  # bundle's Frameworks directory and rewrites load commands to find them
  # there. Port of scripts/release/apple.rb's MacLibraries.
  class MacLibraries
    getter libraries = {} of String => String
    @notices : String
    @main_rpaths : Array(String)

    def initialize(@executable : String, @frameworks : String, resources : String)
      @notices = File.join(resources, "Licenses")
      @main_rpaths = rpaths(@executable)
    end

    # Rewrites *destination* (the installed copy of the executable).
    def bundle(destination : String) : Nil
      rewrite(@executable, destination, "@executable_path/../Frameworks", dylib: false)
    end

    # Ad hoc or identity-signs each bundled library.
    def sign(identity : String, options : Array(String)) : Nil
      libraries.keys.sort.each do |name|
        MacLibraries.run("codesign", ["--force", "--sign", identity] + options + [File.join(@frameworks, name)])
      end
    end

    # Runs a tool, raising on failure.
    def self.run(command : String, arguments : Array(String)) : Nil
      status = Process.run(command, arguments, output: Process::Redirect::Close, error: Process::Redirect::Inherit)
      raise Error.new("#{command} failed: #{arguments.join(' ')}") unless status.success?
    end

    # Runs a tool, returning its output.
    def self.capture(command : String, arguments : Array(String)) : String
      io = IO::Memory.new
      status = Process.run(command, arguments, output: io, error: Process::Redirect::Inherit)
      raise Error.new("#{command} failed: #{arguments.join(' ')}") unless status.success?
      io.to_s
    end

    private def rpaths(binary : String) : Array(String)
      listing = MacLibraries.capture("otool", ["-l", binary])
      listing.scan(/cmd LC_RPATH\s+cmdsize \d+\s+path (.+?) \(offset \d+\)/).map { |match| expand_anchor(match[1], binary) }
    end

    private def expand_anchor(path : String, source : String) : String
      path.sub(/\A@loader_path(?=\/|\z)/, File.dirname(source)).sub(/\A@executable_path(?=\/|\z)/, File.dirname(@executable))
    end

    private def resolve(name : String, source : String) : String?
      if name.starts_with?("@rpath/")
        relative = name.lchop("@rpath/")
        return (rpaths(source) + @main_rpaths).uniq.map { |root| File.expand_path(relative, root) }.find { |path| File.file?(path) }
      end
      path = expand_anchor(name, source)
      path if path.starts_with?('/') && File.file?(path)
    end

    private def system_library?(name : String) : Bool
      name.starts_with?("/System/Library/") || name.starts_with?("/usr/lib/")
    end

    private def rewrite(source : String, destination : String, prefix : String, dylib : Bool) : Nil
      lines = MacLibraries.capture("otool", ["-L", source]).lines.skip(dylib ? 2 : 1)
      dependencies = lines.compact_map { |line| line.match(/^\s+(.+?) \(compatibility version /).try(&.[1]) }
      dependencies.each do |name|
        next if system_library?(name)
        located = resolve(name, source) || raise Error.new("Cannot resolve #{name} for #{File.basename(source)}")
        next if system_library?(located)
        filename = File.basename(name)
        original = File.realpath(located)
        if existing = libraries[filename]?
          raise Error.new("Conflicting native libraries named #{filename}") unless existing == original
        else
          libraries[filename] = original
          bundled = File.join(@frameworks, filename)
          File.copy(original, bundled)
          keg = File.dirname(File.dirname(original))
          Notices.copy(keg, File.join(@notices, filename)) if File.basename(File.dirname(original)) == "lib"
          File.chmod(bundled, File.info(bundled).permissions.value | 0o200)
          rewrite(original, bundled, "@loader_path", dylib: true)
          MacLibraries.run("install_name_tool", ["-id", "@rpath/#{filename}", bundled])
        end
        MacLibraries.run("install_name_tool", ["-change", name, "#{prefix}/#{filename}", destination])
      end
    end
  end

  # Assembles a signed macOS .app from a project: executable, Info.plist,
  # icon, assets, extra resources, bundled dylibs, and license notices for
  # every shard in the dependency graph.
  class Bundler
    def initialize(@builder : Builder)
    end

    # The Info.plist for *project*.
    def self.info_plist(project : Project) : String
      entries = {
        "CFBundleName"               => project.name,
        "CFBundleDisplayName"        => project.name,
        "CFBundleExecutable"         => project.executable,
        "CFBundleIdentifier"         => project.app_id,
        "CFBundlePackageType"        => "APPL",
        "CFBundleShortVersionString" => project.version,
        "CFBundleVersion"            => project.build,
      }
      icon = project.icon.try { |path| File.basename(path) }
      String.build do |io|
        io << %(<?xml version="1.0" encoding="UTF-8"?>\n)
        io << %(<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n)
        io << %(<plist version="1.0">\n<dict>\n)
        entries.each { |key, value| io << "  <key>" << key << "</key><string>" << escape(value) << "</string>\n" }
        io << "  <key>CFBundleIconFile</key><string>" << escape(icon) << "</string>\n" if icon
        io << "  <key>NSHighResolutionCapable</key><true/>\n"
        usage_descriptions(project).each { |key, value| io << "  <key>" << key << "</key><string>" << escape(value) << "</string>\n" }
        io << "</dict>\n</plist>\n"
      end
    end

    # The Info.plist usage-description keys for the permissions *project*
    # opted into, such as `NSMicrophoneUsageDescription`.
    def self.usage_descriptions(project : Project) : Hash(String, String)
      keys = {} of String => String
      project.microphone_usage.try { |text| keys["NSMicrophoneUsageDescription"] = text }
      keys
    end

    # *plist* (an XML property list, such as an iOS target's `info_plist`)
    # with the project's usage descriptions added where it doesn't already
    # define them. Raises `Error` for a plist that isn't XML.
    def self.add_usage_descriptions(plist : String, project : Project) : String
      missing = usage_descriptions(project).reject { |key, _| plist.includes?("<key>#{key}</key>") }
      return plist if missing.empty?
      close = plist.rindex("</dict>") || raise Error.new("Info.plist must be an XML property list to add #{missing.keys.join(", ")}")
      lines = missing.join { |key, value| "  <key>#{key}</key><string>#{escape(value)}</string>\n" }
      plist.insert(close, lines)
    end

    # Entitlements for a hardened-runtime macOS bundle that *project* needs,
    # or `nil`: microphone access needs `com.apple.security.device.audio-input`.
    def self.entitlements(project : Project) : String?
      return unless project.microphone_usage
      String.build do |io|
        io << %(<?xml version="1.0" encoding="UTF-8"?>\n)
        io << %(<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n)
        io << %(<plist version="1.0">\n<dict>\n)
        io << "  <key>" << AUDIO_INPUT << "</key><true/>\n"
        io << "</dict>\n</plist>\n"
      end
    end

    # The hardened-runtime entitlement for microphone access.
    AUDIO_INPUT = "com.apple.security.device.audio-input"

    # `codesign` options naming the app's entitlements: the
    # `GARNET_MACOS_ENTITLEMENTS` file when set, else what *project* needs
    # under the hardened runtime (*hardened*), written to *work*.
    def self.entitlement_options(project : Project, hardened : Bool, work : String, custom : String?, output : IO) : Array(String)
      if custom
        if project.microphone_usage && hardened && !File.read(custom).includes?(AUDIO_INPUT)
          output.puts "garnet: warning: #{custom} lacks #{AUDIO_INPUT}; the hardened runtime will deny microphone access"
        end
        return ["--entitlements", custom]
      end
      return [] of String unless hardened
      plist = entitlements(project) || return [] of String
      path = File.join(work, "entitlements.plist")
      File.write(path, plist)
      ["--entitlements", path]
    end

    private def self.escape(text : String) : String
      text.gsub({'&' => "&amp;", '<' => "&lt;", '>' => "&gt;", '"' => "&quot;"})
    end

    # Builds (unless *executable* is given) and bundles into *output*.
    # *output* must not exist unless *replace* is set.
    def bundle(output : String? = nil, executable : String? = nil, replace : Bool = false, *,
               pak : Bool? = nil) : String
      {% unless flag?(:darwin) %}
        raise Error.new("garnet bundle builds macOS .app bundles and must run on macOS")
      {% end %}
      project = @builder.project
      target = @builder.target
      raise Error.new("garnet bundle packages desktop targets; #{target.name} is #{target.platform}") if target.ios?
      default = output.nil?
      output = File.expand_path(output || File.join(@builder.project_state, "dist", "#{project.name}.app"))
      raise Error.new("Bundle output must end in .app: #{output}") unless output.ends_with?(".app")
      if File.exists?(output) || File.symlink?(output)
        raise Error.new("Output already exists: #{output} (pass --force to replace it)") unless replace || default
        FileUtils.rm_rf(output)
      end
      source = File.realpath(executable || @builder.build(release: true))
      Dir.mkdir_p(File.dirname(output))
      staging = File.join(File.dirname(output), ".garnet-bundle-#{Process.pid}")
      FileUtils.rm_rf(staging)
      Dir.mkdir(staging)
      begin
        app = File.join(staging, File.basename(output))
        contents = File.join(app, "Contents")
        binary = File.join(contents, "MacOS", project.executable)
        frameworks = File.join(contents, "Frameworks")
        resources = File.join(contents, "Resources")
        [File.dirname(binary), frameworks, resources].each { |dir| Dir.mkdir_p(dir) }
        File.copy(source, binary)
        File.write(File.join(contents, "Info.plist"), Bundler.info_plist(project))
        stage_content(resources, pak: pak)
        project.icon.try { |icon| File.copy(project.path(icon), File.join(resources, File.basename(icon))) }
        libraries = MacLibraries.new(source, frameworks, resources)
        libraries.bundle(binary)
        File.write(File.join(resources, "NativeLibraries.tsv"), libraries.libraries.to_a.sort.map { |(name, path)| "#{name}\t#{path}\n" }.join)
        shards = Notices.collect(@builder.graph.shards, File.join(resources, "Licenses"))
        unlicensed = @builder.graph.shards.map(&.name).reject { |name| name.starts_with?(Project::ROOT_PREFIX) || shards.includes?(name) }
        unless unlicensed.empty?
          @builder.context.output.puts "garnet: warning: no license file to bundle for #{unlicensed.join(", ")}"
        end
        File.write(File.join(resources, "garnet-bundle.json"), {
          "version"  => 1,
          "project"  => project.name,
          "app_id"   => project.app_id,
          "target"   => target.name,
          "shards"   => @builder.graph.shards.reject(&.name.starts_with?(Project::ROOT_PREFIX)).to_h { |shard| {shard.name, shard.version || ""} },
          "licensed" => shards,
        }.to_pretty_json + "\n")
        identity = ENV["GARNET_MACOS_SIGN_IDENTITY"]? || "-"
        options = identity == "-" ? [] of String : ["--options", "runtime", "--timestamp"]
        libraries.sign(identity, options)
        app_options = Bundler.entitlement_options(project, identity != "-", staging, ENV["GARNET_MACOS_ENTITLEMENTS"]?,
          @builder.context.output)
        MacLibraries.run("codesign", ["--force", "--sign", identity] + options + app_options + [app])
        MacLibraries.run("codesign", ["--verify", "--deep", "--strict", app])
        File.rename(app, output)
      ensure
        FileUtils.rm_rf(staging)
      end
      output
    end

    # Copies the game's runtime project, assets and extra resources into
    # *resources*. Shared by desktop packages and Android APKs.
    #
    # When *pak* is `true` (or `nil` and `project.assets_pak` is enabled),
    # staged assets are packed into `assets.pak` inside *resources*.
    def stage_content(resources : String, *, pak : Bool? = nil) : Nil
      project = @builder.project
      use_pak = pak.nil? ? project.assets_pak : pak
      if use_pak && !project.assets_embedded
        staged = File.join(Dir.tempdir, "garnet-pak-stage-#{Process.pid}-#{Random::Secure.hex(4)}")
        Dir.mkdir_p(staged)
        begin
          stage_assets(project, staged)
          entries = Bundler.pack_staged(staged, resources)
          @builder.context.output.puts "garnet: packed #{entries.size} assets into assets.pak" unless entries.empty?
        ensure
          FileUtils.rm_rf(staged)
        end
      else
        stage_assets(project, resources)
      end
      project.resources.each do |(from, to)|
        destination = File.join(resources, to)
        Dir.mkdir_p(File.dirname(destination))
        copy(project.path(from), destination)
      end
      # The loader needs a loose project even when packing or filtering
      # all source files. Replace any authoring copy from an asset root
      # of "." so the player never validates build-time source paths.
      source = project.path(Project::FILENAME)
      if File.file?(source)
        Dir.mkdir_p(resources)
        runtime = Android.runtime_project(File.read(source), @builder.target.name)
        File.write(File.join(resources, Project::FILENAME), runtime)
      end
    end

    # Packs a staged asset directory *staged* into `assets.pak` inside *resources*.
    # Returns the written `Pak::Entry` list (empty if *staged* contains no files).
    def self.pack_staged(staged : String, resources : String, *,
                         compression : Pak::Compression = Pak::Compression::LZ4) : Array(Pak::Entry)
      return [] of Pak::Entry unless Dir.exists?(staged)
      destination = File.join(resources, "assets.pak")
      entries = Pak.pack(staged, destination, compression: compression, exclude_dotfiles: true, exclude_sidecars: true)
      File.delete?(destination) if entries.empty?
      entries
    end

    private def stage_assets(project : Project, resources : String) : Nil
      return if project.assets_embedded
      rules = @builder.content_rules
      if manifest = project.asset_manifest
        if rules && !rules.default?
          @builder.context.output.puts "garnet: warning: content rules don't apply to #{manifest}; it lists the assets that ship"
        end
        root = project.asset_roots.first? || raise Error.new("assets.manifest needs an assets.roots entry holding the files it lists")
        content = @builder.context.shard("garnet-content")
        graph = @builder.context.graph([content])
        tool = File.join(content.dir, "tools", "stage_assets.cr")
        environment = @builder.context.environment(graph, File.join(@builder.project_state, "cache", "stage-assets"), tool)
        status = Process.run("crystal", ["run", tool, "--", project.path(root), project.path(manifest), resources],
          env: environment, output: Process::Redirect::Inherit, error: Process::Redirect::Inherit)
        raise Error.new("Staging assets from #{manifest} failed") unless status.success?
      else
        project.asset_roots.each do |asset_root|
          source = project.path(asset_root)
          destination = File.join(resources, File.basename(asset_root))
          Bundler.copy_tree(source, destination)
          stage_imports(source, destination) if Bundler.tracked?(source) && rules.try(&.compression) != "none"
          next unless rules
          removed = rules.filter(destination)
          @builder.context.output.puts "garnet: content rules left out #{removed.size} files of #{asset_root}" unless removed.empty?
        end
      end
    end

    # Shards whose default importers change what ships (textures compress,
    # models import); the staging tool links those the game depends on.
    IMPORTER_SHARDS = {"garnet-graphics-stb", "garnet-model-gltf"}

    # Replaces the tracked assets under *destination* (copied from asset
    # root *source*) with their imported artifacts for this target's
    # platform, such as BC7 or ASTC KTX2 textures under their original
    # names. Untracked files stay as copied.
    private def stage_imports(source : String, destination : String) : Nil
      target = @builder.target
      requires = @builder.graph.shards.map(&.name).select { |name| IMPORTER_SHARDS.includes?(name) }
      tool = File.join(@builder.project_state, "stage-assets", "stage.cr")
      Dir.mkdir_p(File.dirname(tool))
      File.write(tool, Bundler.stage_tool(requires))
      staged = File.join(Dir.tempdir, "garnet-stage-#{Process.pid}-#{Random::Secure.hex(4)}")
      begin
        environment = @builder.context.environment(@builder.graph, File.join(@builder.project_state, "cache", "stage-assets"), tool)
        status = Process.run("crystal", ["run", tool, "--", source, staged, target.platform, target.backend],
          env: environment, output: Process::Redirect::Inherit, error: Process::Redirect::Inherit)
        raise Error.new("Staging the imported assets of #{source} failed") unless status.success?
        Bundler.copy_tree(staged, destination)
      ensure
        FileUtils.rm_rf(staged)
      end
    end

    # The staging tool: imports every tracked asset under ARGV[0] with the
    # platform overrides ARGV[2..] and writes the artifacts under ARGV[1].
    def self.stage_tool(requires : Enumerable(String)) : String
      String.build do |io|
        io << "require \"garnet-content\"\n"
        requires.each { |name| io << "require " << name.inspect << '\n' }
        io << <<-'CRYSTAL'
          database = Garnet::Content::AssetDatabase.new(ARGV[0], platforms: ARGV[2..])
          database.register_defaults
          database.scan
          manifest = database.stage(ARGV[1])
          puts "garnet: staged #{manifest.assets.size} imported assets"

          CRYSTAL
      end
    end

    # Whether *root* holds assets tracked by `.garnet.json` sidecars.
    def self.tracked?(root : String) : Bool
      return false unless Dir.exists?(root)
      Dir.each_child(root) do |name|
        next if name.starts_with?('.')
        path = File.join(root, name)
        return true if name.ends_with?(".garnet.json")
        return true if Dir.exists?(path) && !File.symlink?(path) && tracked?(path)
      end
      false
    end

    # Copies *source* into *destination* recursively, merging with what is
    # there and leaving out dot files and folders (`.garnet`, `.git`).
    def self.copy_tree(source : String, destination : String) : Nil
      unless Dir.exists?(source)
        Dir.mkdir_p(File.dirname(destination))
        File.copy(source, destination)
        return
      end
      Dir.mkdir_p(destination)
      inside = File.expand_path(destination)
      Dir.each_child(source) do |name|
        next if name.starts_with?('.')
        from = File.join(source, name)
        next if File.symlink?(from) && !File.exists?(from)
        # Never copy the bundle being built into itself.
        next if Host.inside?(inside, from)
        copy_tree(from, File.join(destination, name))
      end
    end

    private def copy(source : String, destination : String) : Nil
      if Dir.exists?(source)
        FileUtils.cp_r(source, destination)
      else
        File.copy(source, destination)
      end
    end
  end
end
