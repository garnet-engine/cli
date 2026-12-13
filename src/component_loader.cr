# Persistent Crystal::Repl schema loader daemon for dynamic game components.
#
# Compiled WITHOUT `-Dpreview_mt` (Crystal's interpreter requires single-threaded
# runtime). Speaks newline-delimited JSON on STDIN/STDOUT:
#
#   -> {"cmd":"load_all","files":["/abs/path/health.cr", ...]}
#   <- {"event":"schemas","tier":2,"elapsed_ms":35.1,"types":[...],"errors":[...]}
#   or {"event":"batch_error","failed_path":"...","error":{...}}
#
#   -> {"cmd":"reload","path":"/abs/path/health.cr"}
#   <- {"event":"schemas","tier":1,"elapsed_ms":12.3,"types":[...],"errors":[]}
#   or {"event":"error","path":"/abs/path/health.cr","line":12,"column":5,"message":"..."}
#   or {"event":"need_fresh_repl","reason":"signature_changed"}
#
#   -> {"cmd":"remove","path":"/abs/path/health.cr"}
#   <- {"event":"need_fresh_repl","reason":"file_removed"}
#
#   -> {"cmd":"ping"}
#   <- {"event":"pong"}
#
#   -> {"cmd":"quit"}

class Crystal::Repl
  class PryReader
    property? color : Bool = false
    property prompt_info : String = ""

    def initialize(*args, **kwargs)
    end

    def read_next
      nil
    end

    def reset
    end
  end
end

class Crystal::ReplReader
  property? color : Bool = false

  def initialize(*, repl)
  end

  def read_loop(&)
  end
end

require "json"
require "compiler/crystal/annotatable"
require "compiler/crystal/program"
require "compiler/crystal/tools/dependencies"
require "compiler/crystal/compiler"
require "compiler/crystal/config"
require "compiler/crystal/crystal_path"
require "compiler/crystal/error"
require "compiler/crystal/exception"
require "compiler/crystal/progress_tracker"
require "compiler/crystal/types"
require "compiler/crystal/util"
require "compiler/crystal/warnings"
require "compiler/crystal/syntax"
require "compiler/crystal/formatter"
require "compiler/crystal/semantic"
require "compiler/crystal/macros/*"
require "compiler/crystal/codegen/*"
require "compiler/crystal/loader"
require "compiler/crystal/ffi"
require "compiler/crystal/interpreter/c"
require "compiler/crystal/interpreter/cast"
require "compiler/crystal/interpreter/class_vars"
require "compiler/crystal/interpreter/closure"
require "compiler/crystal/interpreter/closure_context"
require "compiler/crystal/interpreter/compiled_block"
require "compiler/crystal/interpreter/compiled_def"
require "compiler/crystal/interpreter/compiled_instructions"
require "compiler/crystal/interpreter/compiler"
require "compiler/crystal/interpreter/constants"
require "compiler/crystal/interpreter/context"
require "compiler/crystal/interpreter/debug"
require "compiler/crystal/interpreter/disassembler"
require "compiler/crystal/interpreter/escaping_exception"
require "compiler/crystal/interpreter/ffi_closure_context"
require "compiler/crystal/interpreter/instruction"
require "compiler/crystal/interpreter/instructions"
require "compiler/crystal/interpreter/interpreter"
require "compiler/crystal/interpreter/lib_function"
require "compiler/crystal/interpreter/local_vars"
require "compiler/crystal/interpreter/local_vars_gatherer"
require "compiler/crystal/interpreter/multidispatch"
require "compiler/crystal/interpreter/op_code"
require "compiler/crystal/interpreter/primitives"
require "compiler/crystal/interpreter/repl"
require "compiler/crystal/interpreter/to_bool"
require "compiler/crystal/interpreter/value"

class Crystal::Repl
  def eval_source(source : String, filename : String = "", *, wrap_file : Bool = true) : EvalResult
    parser = new_parser(source)
    parser.filename = filename
    node = parser.parse
    return EvalResult.new(value: nil, warnings: parser.warnings) unless node

    target = (wrap_file && !filename.empty?) ? FileNode.new(node, filename) : node
    value = interpret(target)
    EvalResult.new(value: value, warnings: parser.warnings)
  end

  # Parses and evaluates multiple files in a single semantic pass so cross-file
  # forward references (e.g. enums or helper structs defined in another file)
  # resolve cleanly without alphabetical ordering assumptions.
  def eval_batch(files : Array({String, String})) : EvalResult
    nodes = [] of ASTNode
    files.each do |path, source|
      parser = new_parser(source)
      parser.filename = path
      node = parser.parse
      nodes << FileNode.new(node, path) if node
    end
    return EvalResult.new(value: nil, warnings: WarningCollection.new) if nodes.empty?

    value = interpret(Expressions.new(nodes))
    EvalResult.new(value: value, warnings: WarningCollection.new)
  end
end

module Garnet::ComponentLoader
  BOOT_PRELUDE = <<-CR
    require "json"
    require "garnet-ecs"
    require "garnet-reflect"
    require "garnet-math"
    require "garnet-math/reflect"
    require "garnet-color"

    module Garnet::SceneData
      struct PersistentRef
        getter guid : String

        def initialize(@guid : String)
          raise ArgumentError.new("PersistentRef guid cannot be empty") if @guid.empty?
        end
      end
    end

    module Garnet::Reflect
      module Codec
        def self.kind(type : Garnet::Color.class) : FieldKind
          FieldKind::Color
        end

        def self.lane_index(type : Garnet::Color.class, name : String) : Int32?
          case name
          when "r", "red", "0"   then 0
          when "g", "green", "1" then 1
          when "b", "blue", "2"  then 2
          when "a", "alpha", "3" then 3
          end
        end

        def self.read_scalar(value : Garnet::Color, lane : Int32 = -1) : ScalarValue
          case lane
          when 0 then value.red.to_f64
          when 1 then value.green.to_f64
          when 2 then value.blue.to_f64
          when 3 then value.alpha.to_f64
          end
        end

        def self.with_scalar(current : Garnet::Color, scalar : Float64, lane : Int32 = -1) : Garnet::Color
          case lane
          when 0 then Garnet::Color.new(scalar.to_f32, current.green, current.blue, current.alpha)
          when 1 then Garnet::Color.new(current.red, scalar.to_f32, current.blue, current.alpha)
          when 2 then Garnet::Color.new(current.red, current.green, scalar.to_f32, current.alpha)
          when 3 then Garnet::Color.new(current.red, current.green, current.blue, scalar.to_f32)
          else        current
          end
        end

        def self.write_binary(writer : BinaryWriter, value : Garnet::Color, quant : Quantization? = nil) : Nil
          writer.write_f32(value.red)
          writer.write_f32(value.green)
          writer.write_f32(value.blue)
          writer.write_f32(value.alpha)
        end

        def self.read_binary(reader : BinaryReader, type : Garnet::Color.class, quant : Quantization? = nil) : Garnet::Color
          Garnet::Color.new(reader.read_f32, reader.read_f32, reader.read_f32, reader.read_f32)
        end

        def self.write_json(builder : JSON::Builder, value : Garnet::Color) : Nil
          builder.array do
            builder.number(value.red.to_f64)
            builder.number(value.green.to_f64)
            builder.number(value.blue.to_f64)
            builder.number(value.alpha.to_f64)
          end
        end

        def self.read_json(parser : JSON::PullParser, type : Garnet::Color.class) : Garnet::Color
          items = [] of Float32
          parser.read_array { items << parser.read_float.to_f32 }
          Garnet::Color.new(items[0]? || 0_f32, items[1]? || 0_f32, items[2]? || 0_f32, items[3]? || 1_f32)
        end

        def self.kind(type : Garnet::SceneData::PersistentRef.class) : FieldKind
          FieldKind::PersistentRef
        end

        def self.write_binary(writer : BinaryWriter, value : Garnet::SceneData::PersistentRef, quant : Quantization? = nil) : Nil
          writer.write_string(value.guid)
        end

        def self.read_binary(reader : BinaryReader, type : Garnet::SceneData::PersistentRef.class, quant : Quantization? = nil) : Garnet::SceneData::PersistentRef
          Garnet::SceneData::PersistentRef.new(reader.read_string)
        end

        def self.write_json(builder : JSON::Builder, value : Garnet::SceneData::PersistentRef) : Nil
          builder.string(value.guid)
        end

        def self.read_json(parser : JSON::PullParser, type : Garnet::SceneData::PersistentRef.class) : Garnet::SceneData::PersistentRef
          Garnet::SceneData::PersistentRef.new(parser.read_string)
        end
      end
    end

    # Pre-warm common Reflect::Codec & TypeInfo#to_json instantiations during
    # asynchronous standby boot so Tier 2 swaps avoid first-time JIT/macro cost.
    module Garnet::ComponentLoaderInternal
      @[Garnet::Reflect::Type(id: "__garnet.warmup", role: :record)]
      struct Warmup
        include Garnet::Reflect::Object

        @[Garnet::Reflect::Field(min: 0, max: 100, step: 1, label: "F")]
        getter f : Float32 = 1.0_f32
        @[Garnet::Reflect::Field]
        getter d : Float64 = 1.0
        @[Garnet::Reflect::Field(min: 0, max: 10)]
        getter i : Int32 = 1
        @[Garnet::Reflect::Field]
        getter b : Bool = true
        @[Garnet::Reflect::Field]
        getter s : String = ""
        @[Garnet::Reflect::Field]
        getter v2 : Garnet::Math::Vec2 = Garnet::Math::Vec2.new(0_f32, 0_f32)
        @[Garnet::Reflect::Field]
        getter v3 : Garnet::Math::Vec3 = Garnet::Math::Vec3.new(0_f32, 0_f32, 0_f32)
        @[Garnet::Reflect::Field]
        getter c : Garnet::Color = Garnet::Color::WHITE

        def initialize(
          @f = 1.0_f32,
          @d = 1.0,
          @i = 1,
          @b = true,
          @s = "",
          @v2 = Garnet::Math::Vec2.new(0_f32, 0_f32),
          @v3 = Garnet::Math::Vec3.new(0_f32, 0_f32, 0_f32),
          @c = Garnet::Color::WHITE,
        )
        end
      end

      _ = Warmup.reflect_type_info.to_json
    end
    CR

  record FieldSignature,
    type_str : String,
    default_str : String,
    has_reflect_field : Bool

  record TypeSignature,
    full_name : String,
    kind : String,
    superclass : String,
    has_type_annotation : Bool,
    includes_reflect : Bool,
    is_component_super : Bool,
    fields : Hash(String, FieldSignature)

  record FileSignature,
    types : Hash(String, TypeSignature),
    enums : Hash(String, String),
    aliases : Hash(String, String)

  record LoaderError,
    path : String,
    line : Int32?,
    column : Int32?,
    message : String

  record ExtractedType,
    id : String,
    path : String,
    json : String

  # Extracts structural signatures from a Crystal source file using the Crystal
  # parser alone (no semantic pass). Used to choose between Tier 1 in-place
  # reload and Tier 2 warm-standby swap.
  class SignatureExtractor
    def self.parse(source : String, filename : String) : FileSignature
      parser = Crystal::Parser.new(source)
      parser.filename = filename
      node = parser.parse
      extractor = new
      extractor.visit(node, [] of String) if node
      FileSignature.new(extractor.types, extractor.enums, extractor.aliases)
    end

    getter types = {} of String => TypeSignature
    getter enums = {} of String => String
    getter aliases = {} of String => String

    def visit(node : Crystal::ASTNode, namespace : Array(String), pending_annotations : Array(Crystal::Annotation) = [] of Crystal::Annotation) : Nil
      case node
      when Crystal::Expressions
        anns = [] of Crystal::Annotation
        node.expressions.each do |expr|
          if expr.is_a?(Crystal::Annotation)
            anns << expr
          else
            visit(expr, namespace, anns)
            anns = [] of Crystal::Annotation
          end
        end
      when Crystal::ModuleDef
        child_ns = push_namespace(namespace, node.name)
        visit(node.body, child_ns) unless node.body.is_a?(Crystal::Nop)
      when Crystal::ClassDef
        child_ns = push_namespace(namespace, node.name)
        full_name = child_ns.join("::")
        kind = node.struct? ? "struct" : "class"
        superclass = node.superclass.try(&.to_s) || ""
        has_type_ann = pending_annotations.any? { |a| annotation_matches?(a, "Type") }
        includes_reflect = false
        fields = {} of String => FieldSignature

        unless node.body.is_a?(Crystal::Nop)
          includes_reflect = collect_type_body(node.body, child_ns, fields)
        end

        is_comp_super = {"Garnet::Component", "::Garnet::Component", "Component"}.includes?(superclass)

        @types[full_name] = TypeSignature.new(
          full_name: full_name,
          kind: kind,
          superclass: superclass,
          has_type_annotation: has_type_ann,
          includes_reflect: includes_reflect,
          is_component_super: is_comp_super,
          fields: fields,
        )
      when Crystal::EnumDef
        child_ns = push_namespace(namespace, node.name)
        @enums[child_ns.join("::")] = node.to_s
      when Crystal::Alias
        child_ns = push_namespace(namespace, node.name)
        @aliases[child_ns.join("::")] = node.value.to_s
      end
    end

    private def collect_type_body(body : Crystal::ASTNode, namespace : Array(String), fields : Hash(String, FieldSignature)) : Bool
      includes_reflect = false
      exprs = body.is_a?(Crystal::Expressions) ? body.expressions : [body] of Crystal::ASTNode
      anns = [] of Crystal::Annotation

      exprs.each do |expr|
        case expr
        when Crystal::Annotation
          anns << expr
        when Crystal::Include
          if include_reflect?(expr.name)
            includes_reflect = true
          end
          anns = [] of Crystal::Annotation
        when Crystal::TypeDeclaration
          record_decl(expr, anns, fields)
          anns = [] of Crystal::Annotation
        when Crystal::Assign
          if (target = expr.target).is_a?(Crystal::InstanceVar)
            name = target.name.lchop('@')
            has_field = anns.any? { |a| annotation_matches?(a, "Field") }
            fields[name] = FieldSignature.new("", expr.value.to_s, has_field)
          end
          anns = [] of Crystal::Annotation
        when Crystal::Call
          record_accessors(expr, anns, fields)
          anns = [] of Crystal::Annotation
        when Crystal::ModuleDef, Crystal::ClassDef, Crystal::EnumDef, Crystal::Alias
          visit(expr, namespace, anns)
          anns = [] of Crystal::Annotation
        else
          anns = [] of Crystal::Annotation
        end
      end

      includes_reflect
    end

    private def record_accessors(expr : Crystal::Call, anns : Array(Crystal::Annotation), fields : Hash(String, FieldSignature)) : Nil
      if expr.obj.nil? && {"getter", "property", "setter", "getter?", "property?"}.includes?(expr.name)
        has_field = anns.any? { |a| annotation_matches?(a, "Field") }
        expr.args.each do |arg|
          case arg
          when Crystal::TypeDeclaration
            record_decl(arg, anns, fields, force_field: has_field)
          when Crystal::Assign
            var_name = arg.target.to_s.lchop('@')
            fields[var_name] = FieldSignature.new("", arg.value.to_s, has_field)
          when Crystal::Var, Crystal::SymbolLiteral, Crystal::StringLiteral
            var_name = arg.to_s.lchop(':').lchop('@')
            fields[var_name] ||= FieldSignature.new("", "", has_field)
          end
        end
      end
    end

    private def record_decl(decl : Crystal::TypeDeclaration, anns : Array(Crystal::Annotation), fields : Hash(String, FieldSignature), *, force_field : Bool = false) : Nil
      var_name = decl.var.to_s.lchop('@')
      type_str = decl.declared_type.to_s
      default_str = decl.value.try(&.to_s) || ""
      has_field = force_field || anns.any? { |a| annotation_matches?(a, "Field") }
      fields[var_name] = FieldSignature.new(type_str, default_str, has_field)
    end

    private def push_namespace(base : Array(String), path : Crystal::Path) : Array(String)
      if path.global?
        path.names.dup
      else
        base + path.names
      end
    end

    private def annotation_matches?(ann : Crystal::Annotation, suffix : String) : Bool
      ann.path.names.last? == suffix
    end

    private def include_reflect?(node : Crystal::ASTNode) : Bool
      return false unless node.is_a?(Crystal::Path)
      names = node.names
      names.last? == "Object" && (names.includes?("Reflect") || names == ["Object"])
    end
  end

  def self.requires_tier2?(old_sig : FileSignature?, new_sig : FileSignature) : Bool
    return false unless old_sig
    return true if old_sig.enums != new_sig.enums
    return true if old_sig.aliases != new_sig.aliases

    # If a helper (non-Component) struct changed, other files might embed it;
    # run a clean Tier 2 reload so dependent components pick up the change.
    old_sig.types.each do |name, old_type|
      new_type = new_sig.types[name]?
      return true unless new_type
      return true if type_changed?(old_type, new_type)
    end

    false
  end

  private def self.type_changed?(old_type : TypeSignature, new_type : TypeSignature) : Bool
    return true if old_type.kind != new_type.kind
    return true if old_type.superclass != new_type.superclass
    return true if old_type.has_type_annotation && !new_type.has_type_annotation
    return true if old_type.includes_reflect != new_type.includes_reflect
    return true if !old_type.is_component_super && old_type != new_type

    changed_fields?(old_type, new_type)
  end

  private def self.changed_fields?(old_type : TypeSignature, new_type : TypeSignature) : Bool
    old_type.fields.each do |field_name, old_field|
      new_field = new_type.fields[field_name]?
      return true unless new_field
      return true if old_field.type_str != new_field.type_str
      return true if old_field.default_str != new_field.default_str
      return true if old_field.has_reflect_field && !new_field.has_reflect_field
    end
    false
  end

  class Server
    @active : Crystal::Repl
    @loaded_any = false
    @dirty_active = false
    @files = {} of String => String
    @signatures = {} of String => FileSignature
    @file_types = {} of String => Array(ExtractedType)
    @out : IO

    def initialize(@out : IO)
      t0 = Time.instant
      @active = boot_repl
      boot_ms = (Time.instant - t0).total_milliseconds
      emit_ready(boot_ms)
    end

    def run(input : IO) : Nil
      while line = input.gets
        trimmed = line.strip
        next if trimmed.empty?
        handle_line(trimmed)
      end
    end

    private def boot_repl : Crystal::Repl
      repl = Crystal::Repl.new
      repl.program.warnings.level = Crystal::WarningLevel::None
      repl.run_code(BOOT_PRELUDE)
      repl
    end

    private def handle_line(line : String) : Nil
      msg = JSON.parse(line)
      cmd = msg["cmd"]?.try(&.as_s?) || ""
      case cmd
      when "ping"
        emit_json { |j| j.object { j.field("event", "pong") } }
      when "quit"
        exit 0
      when "load_all"
        files = msg["files"]?.try(&.as_a?).try(&.compact_map(&.as_s?)) || [] of String
        handle_load_all(files)
      when "reload"
        path = msg["path"]?.try(&.as_s?) || ""
        handle_reload(path)
      when "remove"
        path = msg["path"]?.try(&.as_s?) || ""
        handle_remove(path)
      else
        emit_error("", nil, nil, "Unknown command: #{cmd.inspect}")
      end
    rescue ex : JSON::ParseException
      emit_error("", nil, nil, "Invalid JSON request: #{ex.message}")
    rescue ex : Exception
      emit_error("", nil, nil, "Loader error: #{ex.message}")
    end

    private def expanded_paths(paths : Array(String)) : Array(String)
      paths.map { |file| File.expand_path(file) }.uniq!.sort!
    end

    private def parse_files(paths : Array(String), valid_batch : Array({String, String}), parsed_sigs : Hash(String, FileSignature), errors : Array(LoaderError)) : Nil
      expanded_paths(paths).each do |path|
        unless File.file?(path)
          errors << LoaderError.new(path, nil, nil, "File does not exist")
          next
        end
        source = File.read(path)
        sig = begin
          SignatureExtractor.parse(source, path)
        rescue ex : Crystal::SyntaxException
          errors << syntax_error(path, ex)
          next
        end
        valid_batch << {path, source}
        parsed_sigs[path] = sig
      end
    end

    private def handle_load_all(paths : Array(String)) : Nil
      if @loaded_any || @dirty_active
        emit_need_fresh_repl("reload_all")
        return
      end

      t0 = Time.instant
      @loaded_any = true
      @files.clear
      @signatures.clear
      @file_types.clear

      errors = [] of LoaderError
      valid_batch = [] of {String, String}
      parsed_sigs = {} of String => FileSignature

      parse_files(paths, valid_batch, parsed_sigs, errors)

      unless valid_batch.empty?
        begin
          @active.eval_batch(valid_batch)
          valid_batch.each do |path, source|
            @files[path] = source
            @signatures[path] = parsed_sigs[path]
          end
        rescue ex : Crystal::CodeError
          @dirty_active = true
          err = code_error(valid_batch.first[0], ex)
          if valid_batch.size > 1
            emit_batch_error(err)
            return
          end
          errors << err
        rescue ex : Crystal::Repl::EscapingException
          @dirty_active = true
          err = LoaderError.new(valid_batch.first[0], nil, nil, "Runtime exception while loading: #{ex.to_s.strip}")
          if valid_batch.size > 1
            emit_batch_error(err)
            return
          end
          errors << err
        rescue ex : Exception
          @dirty_active = true
          err = LoaderError.new(valid_batch.first[0], nil, nil, ex.message || ex.class.name)
          if valid_batch.size > 1
            emit_batch_error(err)
            return
          end
          errors << err
        end
      end

      extract_errors = refresh_all_extracted_types
      errors.concat(extract_errors)
      types_json, dup_errors = assemble_types_json
      errors.concat(dup_errors)

      elapsed_ms = (Time.instant - t0).total_milliseconds
      emit_schemas(tier: 2, elapsed_ms: elapsed_ms, types_json: types_json, errors: errors)
    end

    private def handle_reload(raw_path : String) : Nil
      t0 = Time.instant
      path = File.expand_path(raw_path)
      unless File.file?(path)
        handle_remove(path)
        return
      end

      source = File.read(path)
      new_sig = begin
        SignatureExtractor.parse(source, path)
      rescue ex : Crystal::SyntaxException
        err = syntax_error(path, ex)
        emit_error(err.path, err.line, err.column, err.message)
        return
      end

      old_sig = @signatures[path]?
      if @dirty_active || ComponentLoader.requires_tier2?(old_sig, new_sig)
        emit_need_fresh_repl("signature_changed")
        return
      end

      reload_tier1(path, source, new_sig, t0)
    end

    private def reload_tier1(path : String, source : String, new_sig : FileSignature, t0 : Time::Instant) : Nil
      begin
        @active.eval_source(source, path)
      rescue ex : Crystal::CodeError
        @dirty_active = true
        err = code_error(path, ex)
        emit_error(err.path, err.line, err.column, err.message)
        return
      rescue ex : Crystal::Repl::EscapingException
        @dirty_active = true
        emit_error(path, nil, nil, "Runtime exception while loading: #{ex.to_s.strip}")
        return
      rescue ex : Exception
        @dirty_active = true
        emit_error(path, nil, nil, ex.message || ex.class.name)
        return
      end

      @loaded_any = true
      @files[path] = source
      @signatures[path] = new_sig

      # Incremental O(1) extraction: only re-extract types belonging to `path`,
      # reusing cached JSON strings for all unchanged files!
      extracted, extract_errors = extract_file_types(path, new_sig)
      @file_types[path] = extracted
      types_json, dup_errors = assemble_types_json
      all_errors = extract_errors + dup_errors

      elapsed_ms = (Time.instant - t0).total_milliseconds
      emit_schemas(tier: 1, elapsed_ms: elapsed_ms, types_json: types_json, errors: all_errors)
    end

    private def handle_remove(raw_path : String) : Nil
      emit_need_fresh_repl("file_removed")
    end

    private def emit_need_fresh_repl(reason : String) : Nil
      emit_json do |j|
        j.object do
          j.field("event", "need_fresh_repl")
          j.field("reason", reason)
        end
      end
    end

    private def emit_batch_error(err : LoaderError) : Nil
      emit_json do |j|
        j.object do
          j.field("event", "batch_error")
          j.field("failed_path", err.path)
          j.field("error") do
            j.object do
              j.field("path", err.path)
              j.field("line", err.line) if err.line
              j.field("column", err.column) if err.column
              j.field("message", err.message)
            end
          end
        end
      end
    end

    # Extracts reflected component TypeInfos across all loaded files in one
    # single interpreter evaluation, partitioning results by source file.
    private def refresh_all_extracted_types : Array(LoaderError)
      @file_types.clear
      entries = [] of {String, String}
      @signatures.keys.sort!.each do |path|
        @signatures[path].types.each do |full_name, sig|
          entries << {path, full_name} if sig.includes_reflect
        end
      end
      return [] of LoaderError if entries.empty?

      extracted, errors = extract_named_types(entries)
      extracted.each do |item|
        (@file_types[item.path] ||= [] of ExtractedType) << item
      end
      errors
    end

    private def extract_file_types(path : String, sig : FileSignature) : {Array(ExtractedType), Array(LoaderError)}
      entries = [] of {String, String}
      sig.types.each do |full_name, tsig|
        entries << {path, full_name} if tsig.includes_reflect
      end
      return {[] of ExtractedType, [] of LoaderError} if entries.empty?
      extract_named_types(entries)
    end

    private def extract_named_types(entries : Array({String, String})) : {Array(ExtractedType), Array(LoaderError)}
      snippet = String.build do |io|
        io << "begin\n"
        io << "  \"OK:\" + ::String.build do |__garnet_io|\n"
        io << "    __garnet_io << '['\n"
        io << "    __garnet_first = true\n"
        entries.each do |path, name|
          io << "    {% if ::#{name} < ::Garnet::Reflect::Object %}\n"
          io << "      ::#{name}.reset_reflect_type_info!\n"
          io << "      __info = ::#{name}.reflect_type_info\n"
          io << "      {% if ::#{name} < ::Garnet::Component %}\n"
          io << "        if __info.role == ::Garnet::Reflect::TypeRole::Record\n"
          io << "          __info = ::Garnet::Reflect::TypeInfo.new(\n"
          io << "            id: __info.id, type_name: __info.type_name, version: __info.version,\n"
          io << "            role: ::Garnet::Reflect::TypeRole::Component, label: __info.label,\n"
          io << "            category: __info.category, description: __info.description,\n"
          io << "            live: __info.live?, fields: __info.fields,\n"
          io << "          )\n"
          io << "        end\n"
          io << "        __garnet_io << ',' unless __garnet_first\n"
          io << "        __garnet_first = false\n"
          io << "        __garnet_io << \"{\\\"path\\\":\" << #{path.to_json.inspect} << \",\\\"id\\\":\" << __info.id.to_json << \",\\\"info\\\":\" << __info.to_json << '}'\n"
          io << "      {% else %}\n"
          io << "        if __info.role == ::Garnet::Reflect::TypeRole::Component\n"
          io << "          __garnet_io << ',' unless __garnet_first\n"
          io << "          __garnet_first = false\n"
          io << "          __garnet_io << \"{\\\"path\\\":\" << #{path.to_json.inspect} << \",\\\"id\\\":\" << __info.id.to_json << \",\\\"info\\\":\" << __info.to_json << '}'\n"
          io << "        end\n"
          io << "      {% end %}\n"
          io << "    {% end %}\n"
        end
        io << "    __garnet_io << ']'\n"
        io << "  end\n"
        io << "rescue __garnet_ex\n"
        io << "  \"ERR:\#{__garnet_ex.class}: \#{__garnet_ex.message}\"\n"
        io << "end\n"
      end

      res = @active.eval_source(snippet, "<garnet-component-extract>", wrap_file: false)
      raw = res.value.try(&.value).as?(String) || "OK:[]"
      if raw.starts_with?("ERR:")
        return {[] of ExtractedType, [LoaderError.new("<extract>", nil, nil, raw.lchop("ERR:"))]}
      end

      parsed = JSON.parse(raw.lchop("OK:"))
      results = [] of ExtractedType
      parsed.as_a.each do |entry|
        results << ExtractedType.new(
          id: entry["id"].as_s,
          path: entry["path"].as_s,
          json: entry["info"].to_json,
        )
      end
      {results, [] of LoaderError}
    rescue ex : Crystal::CodeError
      {[] of ExtractedType, [code_error("<extract>", ex)]}
    rescue ex : Crystal::Repl::EscapingException
      {[] of ExtractedType, [LoaderError.new("<extract>", nil, nil, ex.to_s.strip.presence || "EscapingException")]}
    rescue ex : Exception
      msg = ex.message.presence || ex.to_s.presence || ex.class.name
      {[] of ExtractedType, [LoaderError.new("<extract>", nil, nil, "#{ex.class}: #{msg}")]}
    end

    # Combines per-file extracted TypeInfo JSONs in deterministic path order and
    # detects duplicate component IDs across files.
    private def assemble_types_json : {String, Array(LoaderError)}
      seen_id_path = {} of String => String
      errors = [] of LoaderError
      jsons = [] of String

      @file_types.keys.sort!.each do |path|
        @file_types[path].each do |item|
          if prev_path = seen_id_path[item.id]?
            errors << LoaderError.new(
              path: item.path,
              line: nil,
              column: nil,
              message: "Duplicate component id '#{item.id}' (already defined in #{File.basename(prev_path)})",
            )
          else
            seen_id_path[item.id] = item.path
            jsons << item.json
          end
        end
      end

      {"[#{jsons.join(',')}]", errors}
    end

    private def syntax_error(path : String, ex : Crystal::SyntaxException) : LoaderError
      LoaderError.new(
        path: path,
        line: ex.line_number,
        column: ex.column_number,
        message: clean_message(ex.message || "Syntax error"),
      )
    end

    private def code_error(default_path : String, ex : Crystal::CodeError) : LoaderError
      chain = [] of Crystal::CodeError
      cur : Crystal::CodeError? = ex
      while cur
        chain << cur
        cur = cur.is_a?(Crystal::TypeException) ? cur.inner : nil
      end

      leaf = chain.reverse.find { |e| !e.message.to_s.strip.empty? } || chain.last
      loc_err = chain.reverse.find { |e| !e.true_filename.empty? && !e.true_filename.starts_with?('<') } || leaf

      leaf.color = false
      leaf.error_trace = false
      tf = loc_err.true_filename
      path = tf.empty? ? default_path : tf
      line = loc_err.responds_to?(:line_number) ? loc_err.line_number : nil
      column = loc_err.responds_to?(:column_number) ? loc_err.column_number : nil
      msg = leaf.message.to_s.strip
      if msg.empty?
        ex.color = false
        ex.error_trace = false
        msg = ex.to_s.lines.reverse!.find(&.starts_with?("Error:")) || ex.to_s.strip
      end
      LoaderError.new(
        path: path,
        line: line,
        column: column,
        message: clean_message(msg),
      )
    end

    private def clean_message(msg : String) : String
      msg.strip
    end

    private def emit_ready(boot_ms : Float64) : Nil
      emit_json do |j|
        j.object do
          j.field("event", "ready")
          j.field("boot_ms", boot_ms.round(2))
        end
      end
    end

    private def emit_schemas(*, tier : Int32, elapsed_ms : Float64, types_json : String, errors : Array(LoaderError)) : Nil
      emit_json do |j|
        j.object do
          j.field("event", "schemas")
          j.field("tier", tier)
          j.field("elapsed_ms", elapsed_ms.round(2))
          j.field("types") { j.raw(types_json) }
          j.field("errors") do
            j.array do
              errors.each do |err|
                j.object do
                  j.field("path", err.path)
                  j.field("line", err.line) if err.line
                  j.field("column", err.column) if err.column
                  j.field("message", err.message)
                end
              end
            end
          end
        end
      end
    end

    private def emit_error(path : String, line : Int32?, column : Int32?, message : String) : Nil
      emit_json do |j|
        j.object do
          j.field("event", "error")
          j.field("path", path)
          j.field("line", line) if line
          j.field("column", column) if column
          j.field("message", message)
        end
      end
    end

    private def emit_json(& : JSON::Builder ->) : Nil
      line = JSON.build { |j| yield j }
      @out.puts(line)
      @out.flush
    end
  end
end

{% if flag?(:unix) %}
  lib GarnetLoaderPosix
    fun dup(oldfd : LibC::Int) : LibC::Int
  end
{% end %}

def open_protocol_out : IO
  {% if flag?(:unix) %}
    protocol_fd = GarnetLoaderPosix.dup(STDOUT.fd)
    raise IO::Error.from_errno("dup") if protocol_fd < 0
    out = IO::FileDescriptor.new(protocol_fd)
    out.sync = true
    STDOUT.reopen(STDERR)
    out
  {% else %}
    STDOUT.sync = true
    STDOUT
  {% end %}
end

server = Garnet::ComponentLoader::Server.new(open_protocol_out)
server.run(STDIN)
