# Persistent Crystal::Repl gameplay runtime daemon for playable Editor Preview.
#
# Compiled WITHOUT `-Dpreview_mt` (Crystal's interpreter requires single-threaded
# runtime). Hosts a mirrored `Garnet::World` running the project's pure-Crystal
# components (`src/components/*.cr`) and gameplay plugins (`src/plugins/*.cr`)
# with live Tier 1 in-place plugin hot-swap and Tier 2 state-preserving standby
# swap. Speaks newline-delimited JSON on STDIN/STDOUT.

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

class Crystal::Repl::Interpreter
  def compile_cached(node : ASTNode, meta_vars : MetaVars) : {ASTNode, Type, CompiledInstructions}
    migrate_local_vars(@local_vars, meta_vars) if @local_vars.block_level == 0
    compiler = Compiler.new(@context, @local_vars)
    compiler.block_level = @block_level
    compiler.closure_context = @closure_context
    compiler.compile(node)
    {node, node.type, compiler.instructions}
  end

  def run_cached(cached : {ASTNode, Type, CompiledInstructions}) : Value
    node, node_type, instrs = cached
    @call_stack.clear
    @instructions = instrs
    interpret(node, node_type)
  end
end

class Crystal::Repl
  alias CachedCall = {ASTNode, Type, CompiledInstructions}

  def eval_source(source : String, filename : String = "", *, wrap_file : Bool = true) : EvalResult
    parser = new_parser(source)
    parser.filename = filename
    node = parser.parse
    return EvalResult.new(value: nil, warnings: parser.warnings) unless node

    target = (wrap_file && !filename.empty?) ? FileNode.new(node, filename) : node
    value = interpret(target)
    EvalResult.new(value: value, warnings: parser.warnings)
  end

  def compile_cached_call(expression : String) : CachedCall
    parser = new_parser(expression)
    node = parser.parse || raise ArgumentError.new("Expected a callable expression")
    @main_visitor = MainVisitor.new(from_main_visitor: @main_visitor)
    node = @program.normalize(node)
    node = @program.semantic(node, main_visitor: @main_visitor)
    @interpreter.compile_cached(node, @main_visitor.meta_vars)
  end

  def run_cached_call(call : CachedCall) : Value
    @interpreter.run_cached(call)
  end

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

module Garnet::PreviewRunner
  BOOT_PRELUDE = <<-'CR'
    require "json"
    require "garnet-ecs"
    require "garnet-reflect"
    require "garnet-math"
    require "garnet-math/reflect"
    require "garnet-color"
    require "garnet-input/keys"

    class Garnet::Scene
    end

    require "garnet-scene/transform3d"

    # Crystal 1.19.1's interpreter hits an arithmetic overflow compiling
    # `Pointer(Struct)#value.field` in `Garnet::Mut(T)`. Override `Mut(T)` in
    # the interpreted Preview runtime to read/write through `value`/`value=`
    # while preserving exact semantics (including change tracking & hooks).
    struct Garnet::Mut(T)
      def set(**fields) : Nil
        self.value = value.copy_with(**fields)
      end

      macro method_missing(call)
        {% if call.name.ends_with?("=") && call.args.size == 1 && !%w(== != === <= >= =~).includes?(call.name.stringify) %}
          %argument = {{call.args[0]}}
          %copy = value
          %copy.__garnet_assign({{call.name[0..-2].id}}: %argument)
          self.value = %copy
          %argument
        {% elsif call.args.empty? && call.named_args.nil? && !call.block %}
          \{% if T.instance_vars.any? { |ivar| ivar.name.stringify == {{call.name.stringify}} } %}
            %v = value
            %v.{{call.name.id}}
          \{% else %}
            %before = value
            %copy = %before
            %result = %copy.{{call.name.id}}
            self.value = %copy unless %copy == %before
            %result
          \{% end %}
        {% else %}
          %before = value
          %copy = %before
          %result = %copy.{{call}}
          self.value = %copy unless %copy == %before
          %result
        {% end %}
      end
    end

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

    # Interpreter-safe plugin installation helper that accepts a freshly-typed
    # builder block so Tier 1 hot-swaps always invoke the newly defined `build`
    # body instead of a cached generic `World#add_plugin(P)` AST instantiation.
    class Garnet::World
      def __garnet_install_plugin(plugin : Garnet::Plugin, & : Garnet::World ->) : Nil
        @plugins << plugin
        previous, @installing = @installing, [] of Schedule::Registration
        begin
          yield self
          @plugin_registrations[plugin.object_id] = @installing.not_nil!
        rescue ex
          @plugins.delete(plugin)
          @installing.try &.each(&.close)
          raise ex
        ensure
          @installing = previous
        end
      end
    end

    # Pure-Crystal mirrors of core 2D/3D scene components so gameplay plugins
    # compile identically in both Preview and standalone builds.
    class Garnet::Scene
      module Components
        struct Visibility < Garnet::Component
          getter? visible : Bool

          def initialize(@visible : Bool = true)
          end
        end

        struct Transform < Garnet::Component
          getter x : Float32, y : Float32, angle : Float32, scale_x : Float32, scale_y : Float32

          def initialize(x : Number = 0, y : Number = 0, angle : Number = 0, scale_x : Number = 1, scale_y : Number = 1)
            @x, @y, @angle = x.to_f32, y.to_f32, angle.to_f32
            @scale_x, @scale_y = scale_x.to_f32, scale_y.to_f32
          end

          def self.new(*, x : Number = 0, y : Number = 0, angle : Number = 0, scale : Number) : self
            new(x, y, angle, scale, scale)
          end

          def self.new(position : Garnet::Math::Vec2, angle : Number = 0, scale : Garnet::Math::Vec2 | Number = 1) : self
            sx, sy = scale.is_a?(Number) ? {scale, scale} : {scale.x, scale.y}
            new(position.x, position.y, angle, sx, sy)
          end

          def position : Garnet::Math::Vec2
            Garnet::Math::Vec2.new(@x, @y)
          end

          def scale : Garnet::Math::Vec2
            Garnet::Math::Vec2.new(@scale_x, @scale_y)
          end

          def with_position(position : Garnet::Math::Vec2) : self
            self.class.new(position.x, position.y, @angle, @scale_x, @scale_y)
          end

          def translated(offset : Garnet::Math::Vec2) : self
            with_position(position + offset)
          end

          def translated(dx : Number, dy : Number) : self
            self.class.new(@x + dx.to_f32, @y + dy.to_f32, @angle, @scale_x, @scale_y)
          end
        end

        struct FloatingPopup < Garnet::Component
          alias V = Garnet::Math::Vec3

          getter text : String
          getter color : Garnet::Color
          getter lifetime : Float32
          getter elapsed : Float32
          getter rise_speed : Float32
          getter offset : V

          def initialize(@text = "", @color = Garnet::Color::WHITE,
                         @lifetime = 1.2_f32, @elapsed = 0.0_f32,
                         @rise_speed = 1.4_f32, @offset = V.new(0_f32, 1.8_f32, 0_f32))
          end
        end
      end
    end

    # Interpreter-safe `Garnet::Input::Devices` matching the compiled shard's
    # read API, populated directly from host Preview input snapshots each frame.
    module Garnet::Input
      class Keyboard
        getter modifiers : Modifiers = Modifiers::None
        @held = Set(Int32).new
        @pressed = Set(Int32).new
        @released = Set(Int32).new

        def held?(key : Key) : Bool
          @held.includes?(key.value)
        end

        def pressed?(key : Key) : Bool
          @pressed.includes?(key.value)
        end

        def released?(key : Key) : Bool
          @released.includes?(key.value)
        end

        def each_held(& : Key ->) : Nil
          @held.each do |val|
            if k = Key.from_value?(val)
              yield k
            end
          end
        end

        def __apply(held : Array(Int32), pressed : Array(Int32), released : Array(Int32), mods : Int32) : Nil
          @held.clear
          held.each { |v| @held << v }
          @pressed.clear
          pressed.each { |v| @pressed << v }
          @released.clear
          released.each { |v| @released << v }
          @modifiers = Modifiers.from_value(mods.to_u8)
        end
      end

      class Mouse
        getter x : Float32 = 0_f32
        getter y : Float32 = 0_f32
        getter dx : Float32 = 0_f32
        getter dy : Float32 = 0_f32
        getter wheel_x : Float32 = 0_f32
        getter wheel_y : Float32 = 0_f32
        getter position : Garnet::Math::Vec2 = Garnet::Math::Vec2.new(0_f32, 0_f32)
        getter delta : Garnet::Math::Vec2 = Garnet::Math::Vec2.new(0_f32, 0_f32)
        getter wheel : Garnet::Math::Vec2 = Garnet::Math::Vec2.new(0_f32, 0_f32)
        @held = Set(Int32).new
        @pressed = Set(Int32).new
        @released = Set(Int32).new

        def held?(button : MouseButton) : Bool
          @held.includes?(button.value)
        end

        def pressed?(button : MouseButton) : Bool
          @pressed.includes?(button.value)
        end

        def released?(button : MouseButton) : Bool
          @released.includes?(button.value)
        end

        def __apply(px : Float32, py : Float32, dx : Float32, dy : Float32, wx : Float32, wy : Float32,
                    held : Array(Int32), pressed : Array(Int32), released : Array(Int32)) : Nil
          @x = px
          @y = py
          @dx = dx
          @dy = dy
          @wheel_x = wx
          @wheel_y = wy
          @position = Garnet::Math::Vec2.new(px, py)
          @delta = Garnet::Math::Vec2.new(dx, dy)
          @wheel = Garnet::Math::Vec2.new(wx, wy)
          @held.clear
          held.each { |v| @held << v }
          @pressed.clear
          pressed.each { |v| @pressed << v }
          @released.clear
          released.each { |v| @released << v }
        end
      end

      class Devices
        getter keyboard : Keyboard = Keyboard.new
        getter mouse : Mouse = Mouse.new
        getter text : String = ""
        getter? focused : Bool = true

        def __apply_json(node : JSON::Any?) : Nil
          unless node && (obj = node.as_h?)
            empty = [] of Int32
            @keyboard.__apply(empty, empty, empty, 0)
            @mouse.__apply(@mouse.x, @mouse.y, 0_f32, 0_f32, 0_f32, 0_f32, empty, empty, empty)
            @text = ""
            return
          end
          held_k = obj["hk"]?.try(&.as_a?).try(&.compact_map(&.as_i?)) || [] of Int32
          press_k = obj["pk"]?.try(&.as_a?).try(&.compact_map(&.as_i?)) || [] of Int32
          rel_k = obj["rk"]?.try(&.as_a?).try(&.compact_map(&.as_i?)) || [] of Int32
          mods = obj["mod"]?.try(&.as_i?) || 0
          @keyboard.__apply(held_k, press_k, rel_k, mods)

          mx = obj["mx"]?.try(&.as_f?).try(&.to_f32) || 0_f32
          my = obj["my"]?.try(&.as_f?).try(&.to_f32) || 0_f32
          dx = obj["dx"]?.try(&.as_f?).try(&.to_f32) || 0_f32
          dy = obj["dy"]?.try(&.as_f?).try(&.to_f32) || 0_f32
          wx = obj["wx"]?.try(&.as_f?).try(&.to_f32) || 0_f32
          wy = obj["wy"]?.try(&.as_f?).try(&.to_f32) || 0_f32
          held_b = obj["hb"]?.try(&.as_a?).try(&.compact_map(&.as_i?)) || [] of Int32
          press_b = obj["pb"]?.try(&.as_a?).try(&.compact_map(&.as_i?)) || [] of Int32
          rel_b = obj["rb"]?.try(&.as_a?).try(&.compact_map(&.as_i?)) || [] of Int32
          @mouse.__apply(mx, my, dx, dy, wx, wy, held_b, press_b, rel_b)

          @text = obj["txt"]?.try(&.as_s?) || ""
          @focused = obj["foc"]?.try(&.as_bool?) != false
        end
      end
    end

    # In-interpreter runtime coordinator bridging the mirrored `Garnet::World`
    # with the host Editor Preview via zero-copy JSON dispatch.
    module Garnet::PreviewRT
      alias X3D = {Float32, Float32, Float32, Float32, Float32, Float32, Float32, Float32, Float32, Float32}
      alias X2D = {Float32, Float32, Float32, Float32, Float32}

      @@world : Garnet::World? = nil
      @@devices : Garnet::Input::Devices? = nil
      @@id_to_entity = {} of String => Garnet::Entity
      @@entity_to_id = {} of UInt64 => String
      @@next_dyn_id = 1_i64

      @@comp_setters = {} of String => Proc(Garnet::Entity, JSON::Any, Nil)
      @@comp_getters = {} of String => Proc(Garnet::Entity, String?)
      @@comp_removers = {} of String => Proc(Garnet::Entity, Nil)

      @@plugin_attachers = {} of String => Proc(Garnet::World, Nil)
      @@plugin_detachers = {} of String => Proc(Garnet::World, Nil)
      @@plugin_order = [] of String

      @@last_x3d = {} of String => X3D
      @@last_x2d = {} of String => X2D
      @@last_vis = {} of String => Bool
      @@last_dyn = {} of String => Hash(String, String)
      @@seen_popups = Set(UInt64).new
      @@mailbox_ptr = Pointer(UInt64).null

      def self.bind_mailbox(hex_addr : String) : Nil
        @@mailbox_ptr = Pointer(UInt64).new(hex_addr.to_u64(16))
      end

      def self.dispatch_mailbox : String
        addr = @@mailbox_ptr[0]
        len = @@mailbox_ptr[1].to_i32
        dispatch(addr, len)
      end

      def self.clear_registrations : Nil
        @@comp_setters.clear
        @@comp_getters.clear
        @@comp_removers.clear
        @@plugin_attachers.clear
        @@plugin_detachers.clear
        @@plugin_order.clear
      end

      def self.register_component(
        id : String,
        setter : Proc(Garnet::Entity, JSON::Any, Nil),
        getter_fn : Proc(Garnet::Entity, String?),
        remover : Proc(Garnet::Entity, Nil),
      ) : Nil
        @@comp_setters[id] = setter
        @@comp_getters[id] = getter_fn
        @@comp_removers[id] = remover
      end

      def self.register_plugin(
        name : String,
        attacher : Proc(Garnet::World, Nil),
        detacher : Proc(Garnet::World, Nil),
      ) : Nil
        @@plugin_order << name unless @@plugin_attachers.has_key?(name)
        @@plugin_attachers[name] = attacher
        @@plugin_detachers[name] = detacher
      end

      def self.detach_plugin(name : String) : Nil
        w = @@world
        return unless w
        if detacher = @@plugin_detachers[name]?
          detacher.call(w)
        end
      end

      def self.attach_plugin(name : String) : String?
        w = @@world
        return nil unless w
        if attacher = @@plugin_attachers[name]?
          begin
            attacher.call(w)
            nil
          rescue ex
            "Plugin #{name} build failed: #{ex.message || ex.class.name}"
          end
        end
      end

      def self.world : Garnet::World?
        @@world
      end

      def self.running? : Bool
        !@@world.nil?
      end

      def self.systems_json(j : JSON::Builder) : Nil
        j.array do
          if w = @@world
            w.schedule.systems.each do |info|
              j.object do
                j.field("name", info.name || "(unnamed)")
                j.field("phase", info.phase.to_s.underscore)
                j.field("enabled", info.enabled)
                if dur = info.last_duration
                  j.field("last_ms", dur.total_milliseconds.round(3))
                end
              end
            end
          end
        end
      end

      def self.dispatch(addr : UInt64, len : Int32) : String
        raw = String.new(Pointer(UInt8).new(addr), len)
        msg = JSON.parse(raw)
        cmd = msg["cmd"]?.try(&.as_s?) || ""
        case cmd
        when "start_session"
          handle_start_session(msg)
        when "step"
          handle_step(msg)
        when "set_system"
          handle_set_system(msg)
        when "snapshot"
          handle_snapshot
        when "stop_session"
          handle_stop_session
        else
          JSON.build { |j| j.object { j.field("event", "error"); j.field("message", "Unknown RT command: #{cmd}") } }
        end
      rescue ex
        JSON.build do |j|
          j.object do
            j.field("event", "error")
            j.field("message", "#{ex.class.name}: #{ex.message}")
          end
        end
      end

      private def self.stop_world : Nil
        if w = @@world
          w.close rescue nil
        end
        @@world = nil
        @@devices = nil
        @@id_to_entity.clear
        @@entity_to_id.clear
        @@last_x3d.clear
        @@last_x2d.clear
        @@last_vis.clear
        @@last_dyn.clear
        @@seen_popups.clear
        @@next_dyn_id = 1_i64
      end

      private def self.handle_stop_session : String
        stop_world
        JSON.build { |j| j.object { j.field("event", "stopped") } }
      end

      private def self.handle_set_system(msg : JSON::Any) : String
        name = msg["name"]?.try(&.as_s?) || ""
        enabled = msg["enabled"]?.try(&.as_bool?) != false
        found = false
        if w = @@world
          found = enabled ? w.schedule.enable(name) : w.schedule.disable(name)
        end
        JSON.build do |j|
          j.object do
            j.field("event", "system_updated")
            j.field("name", name)
            j.field("enabled", enabled)
            j.field("found", found)
            j.field("systems") { systems_json(j) }
          end
        end
      end

      private def self.handle_start_session(msg : JSON::Any) : String
        t0 = Time.instant
        stop_world
        world = Garnet::World.new
        devices = Garnet::Input::Devices.new
        world.add_resource(devices)
        @@world = world
        @@devices = devices

        errors = [] of String
        if entities = msg["entities"]?.try(&.as_a?)
          spawn_initial_entities(world, entities, errors)
        end

        attached = [] of String
        @@plugin_order.each do |pname|
          if attacher = @@plugin_attachers[pname]?
            begin
              attacher.call(world)
              attached << pname
            rescue ex
              errors << "Plugin #{pname} failed to build: #{ex.message || ex.class.name}"
            end
          end
        end

        record_baseline_state

        elapsed_ms = (Time.instant - t0).total_milliseconds.round(2)
        JSON.build do |j|
          j.object do
            j.field("event", "started")
            j.field("elapsed_ms", elapsed_ms)
            j.field("plugins", attached)
            j.field("systems") { systems_json(j) }
            j.field("errors", errors)
          end
        end
      end

      private def self.spawn_initial_entities(world : Garnet::World, entities : Array(JSON::Any), errors : Array(String)) : Nil
        # Pass 1: spawn all entities
        entities.each do |entry|
          obj = entry.as_h? || next
          id = obj["id"]?.try(&.as_s?) || next
          entity = world.spawn
          @@id_to_entity[id] = entity
          @@entity_to_id[entity.object_id] = id
          apply_entity_state(entity, id, obj, errors)
        end
        # Pass 2: link parent hierarchy
        entities.each do |entry|
          obj = entry.as_h? || next
          id = obj["id"]?.try(&.as_s?) || next
          parent_id = obj["parent"]?.try(&.as_s?) || next
          child = @@id_to_entity[id]?
          parent = @@id_to_entity[parent_id]?
          if child && parent && !child.same?(parent)
            parent << child
          end
        end
      end

      private def self.apply_entity_state(entity : Garnet::Entity, id : String, obj : Hash(String, JSON::Any), errors : Array(String)) : Nil
        if name = obj["name"]?.try(&.as_s?)
          entity << Garnet::Name.new(name) unless name.empty?
        end
        if arr = obj["x3d"]?.try(&.as_a?)
          if arr.size >= 10
            px = arr[0].as_f.to_f32
            py = arr[1].as_f.to_f32
            pz = arr[2].as_f.to_f32
            qx = arr[3].as_f.to_f32
            qy = arr[4].as_f.to_f32
            qz = arr[5].as_f.to_f32
            qw = arr[6].as_f.to_f32
            sx = arr[7].as_f.to_f32
            sy = arr[8].as_f.to_f32
            sz = arr[9].as_f.to_f32
            entity << Garnet::Scene::Components::Transform3D.new(
              position: Garnet::Math::Vec3.new(px, py, pz),
              rotation: Garnet::Math::Quaternion.new(qx, qy, qz, qw),
              scale: Garnet::Math::Vec3.new(sx, sy, sz),
            )
            @@last_x3d[id] = {px, py, pz, qx, qy, qz, qw, sx, sy, sz}
          end
        end
        if arr = obj["x2d"]?.try(&.as_a?)
          if arr.size >= 5
            x = arr[0].as_f.to_f32
            y = arr[1].as_f.to_f32
            ang = arr[2].as_f.to_f32
            sx = arr[3].as_f.to_f32
            sy = arr[4].as_f.to_f32
            entity << Garnet::Scene::Components::Transform.new(x, y, ang, sx, sy)
            @@last_x2d[id] = {x, y, ang, sx, sy}
          end
        end
        if !(vis = obj["vis"]?.try(&.as_bool?)).nil?
          entity << Garnet::Scene::Components::Visibility.new(vis)
          @@last_vis[id] = vis
        end
        if dyn = obj["dyn"]?.try(&.as_h?)
          comp_cache = (@@last_dyn[id] ||= {} of String => String)
          dyn.each do |cid, val|
            if val.raw.nil?
              @@comp_removers[cid]?.try &.call(entity)
              comp_cache.delete(cid)
            elsif setter = @@comp_setters[cid]?
              begin
                setter.call(entity, val)
                if getter_fn = @@comp_getters[cid]?
                  if encoded = getter_fn.call(entity)
                    comp_cache[cid] = encoded
                  end
                end
              rescue ex
                errors << "Decode #{id}.#{cid}: #{ex.message}"
              end
            end
          end
        end
      end

      private def self.record_baseline_state : Nil
        @@last_x3d.clear
        @@last_x2d.clear
        @@last_vis.clear
        @@last_dyn.clear
        @@id_to_entity.each do |id, entity|
          next if entity.dead?
          if xf = entity[Garnet::Scene::Components::Transform3D]?
            @@last_x3d[id] = pack_x3d(xf)
          end
          if xf2 = entity[Garnet::Scene::Components::Transform]?
            @@last_x2d[id] = pack_x2d(xf2)
          end
          if vis = entity[Garnet::Scene::Components::Visibility]?
            @@last_vis[id] = vis.visible?
          end
          cache = {} of String => String
          @@comp_getters.each do |cid, getter_fn|
            if encoded = getter_fn.call(entity)
              cache[cid] = encoded
            end
          end
          @@last_dyn[id] = cache unless cache.empty?
        end
      end

      private def self.pack_x3d(xf : Garnet::Scene::Components::Transform3D) : X3D
        {xf.position.x, xf.position.y, xf.position.z,
         xf.rotation.x, xf.rotation.y, xf.rotation.z, xf.rotation.w,
         xf.scale.x, xf.scale.y, xf.scale.z}
      end

      private def self.pack_x2d(xf : Garnet::Scene::Components::Transform) : X2D
        {xf.x, xf.y, xf.angle, xf.scale_x, xf.scale_y}
      end

      private def self.handle_step(msg : JSON::Any) : String
        t0 = Time.instant
        world = @@world
        unless world
          return JSON.build { |j| j.object { j.field("event", "stepped"); j.field("running", false) } }
        end

        dt = (msg["dt"]?.try(&.as_f?) || (1.0 / 60.0)).to_f32.clamp(0_f32, 0.05_f32)
        @@devices.try &.__apply_json(msg["input"]?)

        errors = [] of String
        if sync_arr = msg["sync"]?.try(&.as_a?)
          sync_arr.each do |entry|
            obj = entry.as_h? || next
            id = obj["id"]?.try(&.as_s?) || next
            if obj["removed"]?.try(&.as_bool?) == true
              if ent = @@id_to_entity.delete(id)
                @@entity_to_id.delete(ent.object_id)
                ent.kill! unless ent.dead?
              end
              @@last_x3d.delete(id)
              @@last_x2d.delete(id)
              @@last_vis.delete(id)
              @@last_dyn.delete(id)
              next
            end
            ent = @@id_to_entity[id]?
            if ent.nil? || ent.dead?
              ent = world.spawn
              @@id_to_entity[id] = ent
              @@entity_to_id[ent.object_id] = id
            end
            apply_entity_state(ent, id, obj, errors)
          end
        end

        begin
          world.frame(dt)
        rescue ex
          errors << "Runtime error in gameplay system: #{ex.class.name}: #{ex.message}"
        end

        # Discover newly spawned entities from user gameplay systems
        spawns = [] of Tuple(String, Garnet::Entity)
        world.each_entity do |ent|
          next if ent.dead?
          packed = ent.object_id
          unless @@entity_to_id.has_key?(packed)
            new_id = "dyn_#{@@next_dyn_id}"
            @@next_dyn_id += 1
            @@id_to_entity[new_id] = ent
            @@entity_to_id[packed] = new_id
            spawns << {new_id, ent}
          end
        end

        # Discover killed entities
        kills = [] of String
        @@id_to_entity.keys.each do |id|
          ent = @@id_to_entity[id]
          if ent.dead?
            kills << id
            @@id_to_entity.delete(id)
            @@entity_to_id.delete(ent.object_id)
            @@last_x3d.delete(id)
            @@last_x2d.delete(id)
            @@last_vis.delete(id)
            @@last_dyn.delete(id)
            @@seen_popups.delete(ent.object_id)
          end
        end

        # Discover newly attached FloatingPopups
        popups = [] of Tuple(String, Garnet::Scene::Components::FloatingPopup)
        world.query(Garnet::Scene::Components::FloatingPopup) do |ent, popup|
          next if ent.dead?
          packed = ent.object_id
          unless @@seen_popups.includes?(packed)
            @@seen_popups << packed
            if id = @@entity_to_id[packed]?
              popups << {id, popup}
            end
          end
        end

        want_systems = msg["want_systems"]?.try(&.as_bool?) == true
        elapsed_ms = (Time.instant - t0).total_milliseconds.round(3)

        JSON.build do |j|
          j.object do
            j.field("event", "stepped")
            j.field("elapsed_ms", elapsed_ms)
            j.field("exited", world.exiting?)

            unless spawns.empty?
              j.field("spawns") do
                j.array do
                  spawns.each do |(id, ent)|
                    write_full_entity_json(j, id, ent)
                  end
                end
              end
            end

            unless kills.empty?
              j.field("kills", kills)
            end

            j.field("updates") do
              j.array do
                spawn_ids = spawns.empty? ? nil : spawns.map(&.[0]).to_set
                @@id_to_entity.each do |id, ent|
                  next if ent.dead? || (spawn_ids && spawn_ids.includes?(id))
                  write_entity_delta_json(j, id, ent)
                end
              end
            end

            unless popups.empty?
              j.field("popups") do
                j.array do
                  popups.each do |(id, popup)|
                    j.object do
                      j.field("id", id)
                      j.field("text", popup.text)
                      j.field("color", [popup.color.red, popup.color.green, popup.color.blue, popup.color.alpha])
                      j.field("lifetime", popup.lifetime)
                      j.field("rise_speed", popup.rise_speed)
                      j.field("offset", [popup.offset.x, popup.offset.y, popup.offset.z])
                    end
                  end
                end
              end
            end

            if want_systems
              j.field("systems") { systems_json(j) }
            end
            unless errors.empty?
              j.field("errors", errors)
            end
          end
        end
      end

      private def self.write_x3d_array(j : JSON::Builder, p : X3D) : Nil
        j.array do
          j.number(p[0]); j.number(p[1]); j.number(p[2])
          j.number(p[3]); j.number(p[4]); j.number(p[5]); j.number(p[6])
          j.number(p[7]); j.number(p[8]); j.number(p[9])
        end
      end

      private def self.write_x2d_array(j : JSON::Builder, p : X2D) : Nil
        j.array do
          j.number(p[0]); j.number(p[1]); j.number(p[2]); j.number(p[3]); j.number(p[4])
        end
      end

      private def self.write_full_entity_json(j : JSON::Builder, id : String, ent : Garnet::Entity) : Nil
        j.object do
          j.field("id", id)
          if nm = ent[Garnet::Name]?
            j.field("name", nm.value)
          end
          if (parent = ent.parent) && (pid = @@entity_to_id[parent.object_id]?)
            j.field("parent", pid)
          end
          if xf = ent[Garnet::Scene::Components::Transform3D]?
            packed = pack_x3d(xf)
            @@last_x3d[id] = packed
            j.field("x3d") { write_x3d_array(j, packed) }
          end
          if xf2 = ent[Garnet::Scene::Components::Transform]?
            packed2 = pack_x2d(xf2)
            @@last_x2d[id] = packed2
            j.field("x2d") { write_x2d_array(j, packed2) }
          end
          if vis = ent[Garnet::Scene::Components::Visibility]?
            @@last_vis[id] = vis.visible?
            j.field("vis", vis.visible?)
          end
          dyn_cache = {} of String => String
          @@comp_getters.each do |cid, getter_fn|
            if encoded = getter_fn.call(ent)
              dyn_cache[cid] = encoded
            end
          end
          unless dyn_cache.empty?
            @@last_dyn[id] = dyn_cache
            j.field("dyn") do
              j.object do
                dyn_cache.each do |cid, json_str|
                  j.field(cid) { j.raw(json_str) }
                end
              end
            end
          end
        end
      end

      private def self.write_entity_delta_json(j : JSON::Builder, id : String, ent : Garnet::Entity) : Nil
        x3d_changed : X3D? = nil
        if xf = ent[Garnet::Scene::Components::Transform3D]?
          packed = pack_x3d(xf)
          if @@last_x3d[id]? != packed
            @@last_x3d[id] = packed
            x3d_changed = packed
          end
        end

        x2d_changed : X2D? = nil
        if xf2 = ent[Garnet::Scene::Components::Transform]?
          packed2 = pack_x2d(xf2)
          if @@last_x2d[id]? != packed2
            @@last_x2d[id] = packed2
            x2d_changed = packed2
          end
        end

        vis_changed : Bool? = nil
        if vis = ent[Garnet::Scene::Components::Visibility]?
          if @@last_vis[id]? != vis.visible?
            @@last_vis[id] = vis.visible?
            vis_changed = vis.visible?
          end
        end

        dyn_changed : Hash(String, String?)? = nil
        prev_dyn = @@last_dyn[id]?
        @@comp_getters.each do |cid, getter_fn|
          encoded = getter_fn.call(ent)
          old_encoded = prev_dyn.try(&.[cid]?)
          if encoded != old_encoded
            cache = (@@last_dyn[id] ||= {} of String => String)
            if encoded
              cache[cid] = encoded
            else
              cache.delete(cid)
            end
            (dyn_changed ||= {} of String => String?)[cid] = encoded
          end
        end

        return if x3d_changed.nil? && x2d_changed.nil? && vis_changed.nil? && dyn_changed.nil?

        j.object do
          j.field("id", id)
          if p = x3d_changed
            j.field("x3d") { write_x3d_array(j, p) }
          end
          if p2 = x2d_changed
            j.field("x2d") { write_x2d_array(j, p2) }
          end
          if !vis_changed.nil?
            j.field("vis", vis_changed)
          end
          if dc = dyn_changed
            j.field("dyn") do
              j.object do
                dc.each do |cid, json_str|
                  if json_str
                    j.field(cid) { j.raw(json_str) }
                  else
                    j.field(cid, nil)
                  end
                end
              end
            end
          end
        end
      end

      private def self.handle_snapshot : String
        JSON.build do |j|
          j.object do
            j.field("event", "snapshot")
            j.field("running", !@@world.nil?)
            j.field("entities") do
              j.array do
                @@id_to_entity.each do |id, ent|
                  next if ent.dead?
                  write_full_entity_json(j, id, ent)
                end
              end
            end
          end
        end
      end
    end
    CR

  record TypeSig,
    full_name : String,
    kind : String,
    superclass : String,
    includes_reflect : Bool,
    includes_plugin : Bool,
    ivars : Hash(String, String)

  record FileSig,
    types : Hash(String, TypeSig),
    enums : Hash(String, String),
    aliases : Hash(String, String)

  record RunnerError,
    path : String,
    line : Int32?,
    column : Int32?,
    message : String

  class SignatureExtractor
    def self.parse(source : String, filename : String) : FileSig
      parser = Crystal::Parser.new(source)
      parser.filename = filename
      node = parser.parse
      ex = new
      ex.visit(node, [] of String) if node
      FileSig.new(ex.types, ex.enums, ex.aliases)
    end

    getter types = {} of String => TypeSig
    getter enums = {} of String => String
    getter aliases = {} of String => String

    def visit(node : Crystal::ASTNode, ns : Array(String)) : Nil
      case node
      when Crystal::Expressions
        node.expressions.each { |e| visit(e, ns) }
      when Crystal::ModuleDef
        child_ns = push_ns(ns, node.name)
        visit(node.body, child_ns) unless node.body.is_a?(Crystal::Nop)
      when Crystal::ClassDef
        child_ns = push_ns(ns, node.name)
        full_name = child_ns.join("::")
        kind = node.struct? ? "struct" : "class"
        superclass = node.superclass.try(&.to_s) || ""
        inc_reflect = false
        inc_plugin = false
        ivars = {} of String => String

        unless node.body.is_a?(Crystal::Nop)
          inc_reflect, inc_plugin = collect_body(node.body, child_ns, ivars)
        end

        @types[full_name] = TypeSig.new(full_name, kind, superclass, inc_reflect, inc_plugin, ivars)
      when Crystal::EnumDef
        @enums[push_ns(ns, node.name).join("::")] = node.to_s
      when Crystal::Alias
        @aliases[push_ns(ns, node.name).join("::")] = node.value.to_s
      end
    end

    private def matches_include?(names : Array(String), namespace : String, name : String) : Bool
      names.last? == name && (names.includes?(namespace) || names.size == 1)
    end

    private def collect_body(body : Crystal::ASTNode, ns : Array(String), ivars : Hash(String, String)) : {Bool, Bool}
      inc_reflect = false
      inc_plugin = false
      exprs = body.is_a?(Crystal::Expressions) ? body.expressions : [body] of Crystal::ASTNode
      exprs.each do |expr|
        case expr
        when Crystal::Include
          if expr.name.is_a?(Crystal::Path)
            names = expr.name.as(Crystal::Path).names
            inc_reflect = true if matches_include?(names, "Reflect", "Object")
            inc_plugin = true if matches_include?(names, "Garnet", "Plugin")
          end
        when Crystal::TypeDeclaration
          ivars[expr.var.to_s.lchop('@')] = "#{expr.declared_type}=#{expr.value}"
        when Crystal::Call
          collect_accessors(expr, ivars)
        when Crystal::ModuleDef, Crystal::ClassDef, Crystal::EnumDef, Crystal::Alias
          visit(expr, ns)
        end
      end
      {inc_reflect, inc_plugin}
    end

    private def collect_accessors(expr : Crystal::Call, ivars : Hash(String, String)) : Nil
      if expr.obj.nil? && {"getter", "property", "setter", "getter?", "property?"}.includes?(expr.name)
        expr.args.each do |arg|
          if arg.is_a?(Crystal::TypeDeclaration)
            ivars[arg.var.to_s.lchop('@')] = "#{arg.declared_type}=#{arg.value}"
          elsif arg.is_a?(Crystal::Assign)
            ivars[arg.target.to_s.lchop('@')] = "=#{arg.value}"
          end
        end
      end
    end

    private def push_ns(base : Array(String), path : Crystal::Path) : Array(String)
      path.global? ? path.names.dup : base + path.names
    end
  end

  def self.requires_tier2?(old_sig : FileSig?, new_sig : FileSig) : Bool
    return true unless old_sig
    return true if old_sig.enums != new_sig.enums
    return true if old_sig.aliases != new_sig.aliases
    return true if old_sig.types.keys.to_set != new_sig.types.keys.to_set

    old_sig.types.each do |name, old_t|
      new_t = new_sig.types[name]?
      return true unless new_t
      return true if old_t.kind != new_t.kind
      return true if old_t.superclass != new_t.superclass
      return true if old_t.includes_reflect != new_t.includes_reflect
      return true if old_t.includes_plugin != new_t.includes_plugin
      return true if old_t.ivars != new_t.ivars
    end
    false
  end

  class Server
    @active : Crystal::Repl
    @mailbox : Pointer(UInt64)
    @dispatch_call : Crystal::Repl::CachedCall? = nil
    @loaded_any = false
    @dirty_active = false
    @component_files = {} of String => String
    @plugin_files = {} of String => String
    @signatures = {} of String => FileSig
    @out : IO

    def initialize(@out : IO)
      t0 = Time.instant
      @mailbox = Pointer(UInt64).malloc(2, 0_u64)
      @active = boot_repl
      @active.eval_source("::Garnet::PreviewRT.bind_mailbox(#{@mailbox.address.to_s(16).inspect})", "<rt-bind>", wrap_file: false)
      boot_ms = (Time.instant - t0).total_milliseconds
      emit_json do |j|
        j.object do
          j.field("event", "ready")
          j.field("boot_ms", boot_ms.round(2))
        end
      end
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
      when "load_code"
        comps = msg["components"]?.try(&.as_a?).try(&.compact_map(&.as_s?)) || [] of String
        plugs = msg["plugins"]?.try(&.as_a?).try(&.compact_map(&.as_s?)) || [] of String
        handle_load_code(comps, plugs)
      when "reload_plugin"
        path = msg["path"]?.try(&.as_s?) || ""
        handle_reload_plugin(path)
      when "start_session", "step", "set_system", "snapshot", "stop_session"
        raw_out = dispatch_rt(line)
        @out.puts(raw_out)
        @out.flush
      else
        emit_error("", nil, nil, "Unknown command: #{cmd.inspect}")
      end
    rescue ex : JSON::ParseException
      emit_error("", nil, nil, "Invalid JSON request: #{ex.message}")
    rescue ex : Exception
      emit_error("", nil, nil, "Preview runner error: #{ex.message}")
    end

    private def dispatch_rt(payload : String) : String
      @mailbox[0] = payload.to_unsafe.address
      @mailbox[1] = payload.bytesize.to_u64
      call = @dispatch_call ||= @active.compile_cached_call("::Garnet::PreviewRT.dispatch_mailbox")
      val = @active.run_cached_call(call)
      val.value.as?(String) || %({"event":"error","message":"Empty RT response"})
    rescue ex : Crystal::CodeError
      err = code_error("<rt>", ex)
      JSON.build do |j|
        j.object do
          j.field("event", "error")
          j.field("path", err.path)
          j.field("line", err.line) if err.line
          j.field("message", err.message)
        end
      end
    rescue ex : Crystal::Repl::EscapingException
      JSON.build do |j|
        j.object do
          j.field("event", "error")
          j.field("message", ex.to_s.strip.presence || "Runtime exception")
        end
      end
    end

    private def parse_files(paths : Array(String), batch : Array({String, String}), parsed : Hash(String, FileSig), errors : Array(RunnerError)) : Nil
      all_paths = paths.map { |file| File.expand_path(file) }.uniq!.sort!
      all_paths.each do |path|
        unless File.file?(path)
          errors << RunnerError.new(path, nil, nil, "File does not exist")
          next
        end
        source = File.read(path)
        sig = begin
          SignatureExtractor.parse(source, path)
        rescue ex : Crystal::SyntaxException
          errors << syntax_error(path, ex)
          next
        end
        batch << {path, source}
        parsed[path] = sig
      end
    end

    private def handle_load_code(comp_paths : Array(String), plug_paths : Array(String)) : Nil
      if @loaded_any || @dirty_active
        emit_need_fresh_repl("reload_code", include_snapshot: true)
        return
      end

      t0 = Time.instant
      @loaded_any = true
      @component_files.clear
      @plugin_files.clear
      @signatures.clear

      errors = [] of RunnerError
      batch = [] of {String, String}
      parsed = {} of String => FileSig
      plug_set = plug_paths.map { |file| File.expand_path(file) }.to_set

      parse_files(comp_paths + plug_paths, batch, parsed, errors)

      unless batch.empty?
        begin
          @active.eval_batch(batch)
          batch.each do |path, source|
            if plug_set.includes?(path)
              @plugin_files[path] = source
            else
              @component_files[path] = source
            end
            @signatures[path] = parsed[path]
          end
        rescue ex : Crystal::CodeError
          @dirty_active = true
          err = code_error(batch.first[0], ex)
          if batch.size > 1
            emit_batch_error(err)
            return
          end
          errors << err
        rescue ex : Crystal::Repl::EscapingException
          @dirty_active = true
          err = RunnerError.new(batch.first[0], nil, nil, "Runtime exception while loading: #{ex.to_s.strip}")
          if batch.size > 1
            emit_batch_error(err)
            return
          end
          errors << err
        rescue ex : Exception
          @dirty_active = true
          err = RunnerError.new(batch.first[0], nil, nil, ex.message || ex.class.name)
          if batch.size > 1
            emit_batch_error(err)
            return
          end
          errors << err
        end
      end

      comp_names, plug_names, reg_errors = register_all_discovered
      @dispatch_call = nil
      errors.concat(reg_errors)
      elapsed_ms = (Time.instant - t0).total_milliseconds

      emit_json do |j|
        j.object do
          j.field("event", "loaded")
          j.field("elapsed_ms", elapsed_ms.round(2))
          j.field("components", comp_names)
          j.field("plugins", plug_names)
          j.field("errors") { write_errors(j, errors) }
        end
      end
    end

    private def clear_plugin_cache(plugin_names : Array(String)) : Nil
      # Clear cached CompiledDefs for World#add_plugin and reloaded plugin types
      # so re-attaching invokes the newly evaluated `build` method body.
      @active.context.defs.reject! do |a_def, _|
        a_def.name == "add_plugin" || a_def.name == "require_plugin" ||
          plugin_names.includes?(a_def.owner.to_s)
      end
      @active.context.multidispatchs.clear
    end

    private def detach_plugins(plugin_names : Array(String)) : Nil
      # 1. Detach old plugin instances (unregisters systems while preserving live world entities!)
      unless plugin_names.empty?
        detach_code = plugin_names.map { |plugin| "::Garnet::PreviewRT.detach_plugin(#{plugin.inspect})" }.join("\n")
        @active.eval_source(detach_code, "<rt-detach>", wrap_file: false) rescue nil
      end
    end

    private def handle_reload_plugin(raw_path : String) : Nil
      t0 = Time.instant
      path = File.expand_path(raw_path)
      unless File.file?(path)
        emit_need_fresh_repl("file_removed", include_snapshot: true)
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
      if @dirty_active || PreviewRunner.requires_tier2?(old_sig, new_sig)
        emit_need_fresh_repl("signature_changed", include_snapshot: true)
        return
      end

      # Tier 1 live in-place plugin hot-swap!
      plugin_names = new_sig.types.values.select(&.includes_plugin).map(&.full_name)

      detach_plugins(plugin_names)

      # 2. Re-evaluate updated plugin methods in-place
      begin
        @active.eval_source(source, path)
      rescue ex : Crystal::CodeError
        @dirty_active = true
        # Re-attach previous plugin if possible so Preview doesn't go dead
        unless plugin_names.empty?
          reattach = plugin_names.map { |plugin| "::Garnet::PreviewRT.attach_plugin(#{plugin.inspect})" }.join("\n")
          @active.eval_source(reattach, "<rt-reattach>", wrap_file: false) rescue nil
        end
        err = code_error(path, ex)
        emit_error(err.path, err.line, err.column, err.message)
        return
      rescue ex : Exception
        @dirty_active = true
        emit_error(path, nil, nil, ex.message || ex.class.name)
        return
      end

      @plugin_files[path] = source
      @signatures[path] = new_sig
      @dispatch_call = nil
      clear_plugin_cache(plugin_names)

      attach_errors = reattach_plugins(path, plugin_names)

      sys_res = @active.eval_source(%(::JSON.build { |j| ::Garnet::PreviewRT.systems_json(j) }), "<rt-sys>", wrap_file: false)
      sys_json = sys_res.value.try(&.value).as?(String) || "[]"
      elapsed_ms = (Time.instant - t0).total_milliseconds

      emit_json do |j|
        j.object do
          j.field("event", "reloaded")
          j.field("tier", 1)
          j.field("elapsed_ms", elapsed_ms.round(2))
          j.field("plugins", plugin_names)
          j.field("systems") { j.raw(sys_json) }
          j.field("errors") { write_errors(j, attach_errors) }
        end
      end
    end

    private def reattach_plugins(path : String, plugin_names : Array(String)) : Array(RunnerError)
      # 3. Re-register and re-attach updated plugin instances to the running world
      #    using freshly compiled calls so Crystal::Repl binds to the new `build` body.
      attach_errors = [] of RunnerError
      unless plugin_names.empty?
        attach_snippet = String.build do |io|
          io << "::String.build do |__io|\n"
          io << "  __io << '['\n"
          io << "  __first = true\n"
          plugin_names.each do |pname|
            io << "  ::Garnet::PreviewRT.register_plugin(\n"
            io << "    #{pname.inspect},\n"
            io << "    ->(w : ::Garnet::World) { p = ::#{pname}.new; w.__garnet_install_plugin(p) { |ww| p.build(ww) }; nil },\n"
            io << "    ->(w : ::Garnet::World) { w.remove_plugin(::#{pname}); nil },\n"
            io << "  )\n"
            io << "  if __w = ::Garnet::PreviewRT.world\n"
            io << "    begin\n"
            io << "      __p = ::#{pname}.new\n"
            io << "      __w.__garnet_install_plugin(__p) { |ww| __p.build(ww) }\n"
            io << "    rescue __ex\n"
            io << "      __io << ',' unless __first\n"
            io << "      __first = false\n"
            io << "      __io << \"Plugin #{pname} build failed: \#{__ex.message || __ex.class.name}\".to_json\n"
            io << "    end\n"
            io << "  end\n"
          end
          io << "  __io << ']'\n"
          io << "end\n"
        end
        res = @active.eval_source(attach_snippet, "<rt-attach>", wrap_file: false)
        raw_errs = res.value.try(&.value).as?(String) || "[]"
        JSON.parse(raw_errs).as_a.each do |e|
          attach_errors << RunnerError.new(path, nil, nil, e.as_s)
        end
      end

      attach_errors
    end

    private def register_all_discovered : {Array(String), Array(String), Array(RunnerError)}
      comp_candidates = [] of String
      plug_candidates = [] of String
      @signatures.keys.sort!.each do |path|
        @signatures[path].types.each do |full_name, sig|
          comp_candidates << full_name if sig.includes_reflect
          plug_candidates << full_name if sig.includes_plugin
        end
      end
      comp_candidates.uniq!
      plug_candidates.uniq!

      snippet = String.build do |io|
        io << "begin\n"
        io << "  ::Garnet::PreviewRT.clear_registrations\n"
        io << "  __comps = [] of ::String\n"
        io << "  __plugs = [] of ::String\n"

        comp_candidates.each do |name|
          io << "  {% if ::#{name} < ::Garnet::Reflect::Object && ::#{name} < ::Garnet::Component %}\n"
          io << "    __cid = ::#{name}.reflect_type_info.id\n"
          io << "    __comps << __cid\n"
          io << "    ::Garnet::PreviewRT.register_component(\n"
          io << "      __cid,\n"
          io << "      ->(ent : ::Garnet::Entity, val : ::JSON::Any) {\n"
          io << "        ent << ::#{name}.reflect_read_json(::JSON::PullParser.new(val.to_json))\n"
          io << "        nil\n"
          io << "      },\n"
          io << "      ->(ent : ::Garnet::Entity) : ::String? {\n"
          io << "        if c = ent[::#{name}]?\n"
          io << "          ::JSON.build { |jb| c.reflect_write_json(jb) }\n"
          io << "        end\n"
          io << "      },\n"
          io << "      ->(ent : ::Garnet::Entity) {\n"
          io << "        ent.delete(::#{name})\n"
          io << "        nil\n"
          io << "      },\n"
          io << "    )\n"
          io << "  {% end %}\n"
        end

        plug_candidates.each do |name|
          io << "  {% if ::#{name} < ::Garnet::Plugin %}\n"
          io << "    __plugs << #{name.inspect}\n"
          io << "    ::Garnet::PreviewRT.register_plugin(\n"
          io << "      #{name.inspect},\n"
          io << "      ->(w : ::Garnet::World) { p = ::#{name}.new; w.__garnet_install_plugin(p) { |ww| p.build(ww) }; nil },\n"
          io << "      ->(w : ::Garnet::World) { w.remove_plugin(::#{name}); nil },\n"
          io << "    )\n"
          io << "  {% end %}\n"
        end

        io << "  \"OK:\" + {\"c\" => __comps, \"p\" => __plugs}.to_json\n"
        io << "rescue __ex\n"
        io << "  \"ERR:\#{__ex.class}: \#{__ex.message}\"\n"
        io << "end\n"
      end

      res = @active.eval_source(snippet, "<rt-register>", wrap_file: false)
      raw = res.value.try(&.value).as?(String) || "OK:{\"c\":[],\"p\":[]}"
      if raw.starts_with?("ERR:")
        return {[] of String, [] of String, [RunnerError.new("<register>", nil, nil, raw.lchop("ERR:"))]}
      end
      parsed = JSON.parse(raw.lchop("OK:"))
      comps = parsed["c"].as_a.map(&.as_s)
      plugs = parsed["p"].as_a.map(&.as_s)
      {comps, plugs, [] of RunnerError}
    rescue ex : Crystal::CodeError
      {[] of String, [] of String, [code_error("<register>", ex)]}
    rescue ex : Exception
      {[] of String, [] of String, [RunnerError.new("<register>", nil, nil, ex.message || ex.class.name)]}
    end

    private def emit_need_fresh_repl(reason : String, *, include_snapshot : Bool) : Nil
      snap_json : String? = nil
      if include_snapshot
        snap_raw = dispatch_rt(%({"cmd":"snapshot"}))
        snap_parsed = JSON.parse(snap_raw) rescue nil
        if snap_parsed && snap_parsed["running"]?.try(&.as_bool?) == true
          snap_json = snap_parsed["entities"]?.try(&.to_json)
        end
      end
      emit_json do |j|
        j.object do
          j.field("event", "need_fresh_repl")
          j.field("reason", reason)
          if sj = snap_json
            j.field("snapshot") { j.raw(sj) }
          end
        end
      end
    end

    private def emit_batch_error(err : RunnerError) : Nil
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

    private def syntax_error(path : String, ex : Crystal::SyntaxException) : RunnerError
      RunnerError.new(path, ex.line_number, ex.column_number, (ex.message || "Syntax error").strip)
    end

    private def code_error(default_path : String, ex : Crystal::CodeError) : RunnerError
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
      RunnerError.new(path, line, column, msg.strip)
    end

    private def write_errors(j : JSON::Builder, errors : Array(RunnerError)) : Nil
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
  lib GarnetPreviewPosix
    fun dup(oldfd : LibC::Int) : LibC::Int
  end
{% end %}

def open_protocol_out : IO
  {% if flag?(:unix) %}
    protocol_fd = GarnetPreviewPosix.dup(STDOUT.fd)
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

server = Garnet::PreviewRunner::Server.new(open_protocol_out)
server.run(STDIN)
