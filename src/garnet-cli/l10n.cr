require "json"

module Garnet::CLI
  # Extracts localization keys (`locale_key`, `localization_key`, `i18n_key`)
  # from a project's `.scene.json` and `.ui.json` files into sorted JSON or `.po`.
  module L10nExtractor
    KEY_FIELDS = {"locale_key", "localization_key", "i18n_key"}

    record Entry, key : String, default_text : String, sources : Array(String)

    def self.extract(project : Project) : Array(Entry)
      found = {} of String => Tuple(String, Set(String))
      scan_roots(project).each do |root_dir|
        next unless Dir.exists?(root_dir)
        scan_directory(root_dir, project.dir, found)
      end
      found.keys.sort!.map do |key|
        default_text, sources = found[key]
        Entry.new(key, default_text, sources.to_a.sort!)
      end
    end

    def self.format_json(entries : Array(Entry)) : String
      JSON.build(indent: 2) do |json|
        json.object do
          entries.each do |entry|
            json.field entry.key, entry.default_text
          end
        end
      end
    end

    def self.format_po(entries : Array(Entry), locale : String = "en") : String
      io = IO::Memory.new
      io << %(msgid ""\nmsgstr ""\n"Language: #{locale}\\n"\n"Content-Type: text/plain; charset=UTF-8\\n"\n\n)
      entries.each do |entry|
        entry.sources.each { |src| io << "#: " << src << '\n' }
        io << "msgid " << escape_po(entry.key) << '\n'
        io << "msgstr " << escape_po(entry.default_text) << "\n\n"
      end
      io.to_s
    end

    private def self.scan_roots(project : Project) : Array(String)
      roots = project.asset_roots.map { |rel| File.join(project.dir, rel) }
      roots << project.dir if roots.empty?
      roots.uniq!
    end

    private def self.scan_directory(dir : String, base_dir : String,
                                    found : Hash(String, Tuple(String, Set(String)))) : Nil
      Dir.glob(File.join(dir, "**", "*.json").gsub('\\', '/')).sort!.each do |file|
        next unless file.ends_with?(".ui.json") || file.ends_with?(".scene.json") || scene_file?(file)
        rel = Path[file].relative_to(Path[base_dir]).to_posix.to_s
        begin
          parsed = JSON.parse(File.read(file))
          walk_json(parsed, rel, found)
        rescue JSON::ParseException
          next
        end
      end
    end

    private def self.scene_file?(path : String) : Bool
      File.exists?("#{path}.garnet-meta") && File.read("#{path}.garnet-meta").includes?(%("kind":"scene"))
    end

    private def self.walk_json(any : JSON::Any, source : String,
                               found : Hash(String, Tuple(String, Set(String)))) : Nil
      if hash = any.as_h?
        extract_from_object(hash, source, found)
        hash.each_value { |val| walk_json(val, source, found) }
      elsif arr = any.as_a?
        arr.each { |item| walk_json(item, source, found) }
      end
    end

    private def self.extract_from_object(hash : Hash(String, JSON::Any), source : String,
                                         found : Hash(String, Tuple(String, Set(String)))) : Nil
      KEY_FIELDS.each do |field|
        key = hash[field]?.try(&.as_s?)
        next if key.nil? || key.empty?
        fallback = hash["text"]?.try(&.as_s?) || hash["markup"]?.try(&.as_s?) || hash["label"]?.try(&.as_s?) || ""
        if existing = found[key]?
          existing[1] << source
          found[key] = {fallback, existing[1]} if existing[0].empty? && !fallback.empty?
        else
          found[key] = {fallback, Set{source}}
        end
      end
    end

    private def self.escape_po(text : String) : String
      escaped = text.gsub("\\", "\\\\").gsub("\"", "\\\"").gsub("\n", "\\n").gsub("\t", "\\t")
      %("#{escaped}")
    end
  end
end
