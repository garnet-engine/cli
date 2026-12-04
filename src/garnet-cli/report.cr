require "json"
require "./project"

module Garnet::CLI
  # Machine-readable results for `--json` commands.
  module Report
    # A problem with a stable code, the path of the offending value and a
    # message, like a scene-data error (`SceneData::Error#to_json`).
    record Problem, code : String, message : String, path : String? = nil, file : String? = nil,
      line : Int32? = nil, column : Int32? = nil do
      include JSON::Serializable
    end

    # The problems of an invalid `garnet.project.json`: each `"path: message"`
    # line `Project` reports becomes `{code: "invalid_manifest", path, message}`.
    def self.manifest_problems(error : ProjectError, file : String) : Array(Problem)
      error.problems.map do |text|
        path, _, message = text.partition(": ")
        message.empty? ? Problem.new("invalid_manifest", text, file: file) : Problem.new("invalid_manifest", message, path, file)
      end
    end

    # The compiler errors in *log*, from `crystal build -f json` output:
    # each becomes `{code: "compile_error", file, line, column, message}`.
    # Text that isn't a JSON error list is ignored.
    def self.compiler_errors(log : String) : Array(Problem)
      problems = [] of Problem
      log.each_line do |line|
        next unless line.starts_with?('[') && line.ends_with?(']')
        entries = begin
          JSON.parse(line).as_a?
        rescue JSON::ParseException
          nil
        end
        next unless entries
        entries.each do |entry|
          next unless message = entry["message"]?.try(&.as_s?)
          problems << Problem.new("compile_error", message.lines.first? || message,
            file: entry["file"]?.try(&.as_s?), line: entry["line"]?.try(&.as_i?), column: entry["column"]?.try(&.as_i?))
        end
      end
      problems
    end

    # Compiler and build warnings in *log*: `Warning: ...` lines the
    # compiler prints and `garnet: warning: ...` lines from the build.
    def self.warnings(log : String) : Array(Problem)
      problems = [] of Problem
      log.each_line do |line|
        if match = line.match(/\AWarning: (.+)\z/)
          problems << Problem.new("compile_warning", match[1].strip)
        elsif match = line.match(/\Agarnet: warning: (.+)\z/)
          problems << Problem.new("build_warning", match[1].strip)
        end
      end
      problems.uniq
    end

    # The last *bytes* of *text*, for logs in JSON results.
    def self.tail(text : String, bytes = 4096) : String
      text.bytesize <= bytes ? text : text.byte_slice(text.bytesize - bytes, bytes).scrub
    end
  end
end
