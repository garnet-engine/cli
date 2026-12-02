require "json"

module Garnet::CLI
  # Compile timings from `crystal build --stats`: how long each compiler
  # phase took and how much memory the compiler held after it, plus how
  # many object files the build reused from the cache.
  module Timings
    record Phase, name : String, seconds : Float64, memory_mb : Float64 do
      def to_json(json : JSON::Builder) : Nil
        json.object do
          json.field "name", name
          json.field "seconds", seconds.round(4)
          json.field "memory_mb", memory_mb.round(1)
        end
      end
    end

    # One phase line: `Codegen (crystal):   00:00:00.424 ( 180.25MB)`.
    PHASE = /([A-Za-z][^:\n]*?):\s+(\d+):(\d+):(\d+(?:\.\d+)?)\s+\(\s*([\d.]+)MB\)/

    # The phases in *output*, in order, each once.
    def self.parse(output : String) : Array(Phase)
      phases = [] of Phase
      output.scan(PHASE) do |match|
        seconds = match[2].to_i * 3600 + match[3].to_i * 60 + match[4].to_f
        phase = Phase.new(match[1].strip, seconds, match[5].to_f)
        phases.reject!(&.name.==(phase.name))
        phases << phase
      end
      phases
    end

    # How many object files the build reused from the cache, and out of how
    # many, when the compiler said.
    def self.reuse(output : String) : Tuple(Int32, Int32)?
      if match = output.match(/(\d+)\/(\d+) \.o files were reused/)
        {match[1].to_i, match[2].to_i}
      elsif output.includes?("no previous .o files were reused")
        {0, 0}
      end
    end

    # The timings document `garnet build --timings` writes.
    def self.document(output : String, *, project : String, target : String, release : Bool, seconds : Float64) : JSON::Any
      phases = parse(output)
      JSON.parse(JSON.build do |json|
        json.object do
          json.field "project", project
          json.field "target", target
          json.field "release", release
          json.field "seconds", seconds.round(3)
          json.field "compiler_seconds", phases.sum(&.seconds).round(3)
          json.field "peak_memory_mb", (phases.max_of?(&.memory_mb) || 0.0).round(1)
          json.field "phases", phases
          if reused = reuse(output)
            json.field("object_files") { json.object { json.field "reused", reused[0]; json.field "total", reused[1] } }
          end
        end
      end)
    end
  end
end
