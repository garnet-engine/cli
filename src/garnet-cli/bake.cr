require "json"
require "file_utils"

module Garnet::CLI
  # Headless CPU lightmap and L2 spherical-harmonics probe volume baker
  # (`garnet bake lightmap`). Produces deterministic `garnet-lightmap-v1`
  # and `garnet-probe-volume-v1` JSON artifacts with zero external dependencies.
  module LightmapBakerCLI
    LIGHTMAP_SCHEMA = "garnet-lightmap-v1"
    PROBE_SCHEMA    = "garnet-probe-volume-v1"

    record Vec3, x : Float64, y : Float64, z : Float64 do
      def +(other : Vec3) : Vec3
        Vec3.new(@x + other.x, @y + other.y, @z + other.z)
      end

      def -(other : Vec3) : Vec3
        Vec3.new(@x - other.x, @y - other.y, @z - other.z)
      end

      def *(other : Float64) : Vec3
        Vec3.new(@x * other, @y * other, @z * other)
      end

      def dot(other : Vec3) : Float64
        @x * other.x + @y * other.y + @z * other.z
      end

      def cross(other : Vec3) : Vec3
        Vec3.new(
          @y * other.z - @z * other.y,
          @z * other.x - @x * other.z,
          @x * other.y - @y * other.x
        )
      end

      def length : Float64
        ::Math.sqrt(@x * @x + @y * @y + @z * @z)
      end

      def normalized : Vec3
        len = length
        len > 1e-12 ? self * (1.0 / len) : Vec3.new(0.0, 1.0, 0.0)
      end
    end

    record Light, kind : String, vector : Vec3, color : Tuple(Float64, Float64, Float64),
      intensity : Float64, range : Float64

    record Triangle, v0 : Vec3, v1 : Vec3, v2 : Vec3,
      uv0 : Tuple(Float64, Float64), uv1 : Tuple(Float64, Float64), uv2 : Tuple(Float64, Float64),
      normal : Vec3, albedo : Tuple(Float64, Float64, Float64)

    record ProbeGrid, min : Vec3, max : Vec3, resolution : Tuple(Int32, Int32, Int32)

    record SceneInput,
      ambient : Tuple(Float64, Float64, Float64),
      lights : Array(Light),
      triangles : Array(Triangle),
      probe_grid : ProbeGrid?

    record BakeOptions,
      width : Int32 = 32,
      height : Int32 = 32,
      samples : Int32 = 16,
      bounces : Int32 = 1,
      dilation : Int32 = 2,
      seed : UInt64 = 0x517cc1b727220a95_u64

    record BakeSummary,
      width : Int32,
      height : Int32,
      lit_texels : Int32,
      probe_count : Int32,
      mean_luminance : Float64,
      output_path : String,
      probes_path : String?

    private class Rng
      def initialize(@state : UInt64)
      end

      def next_f64 : Float64
        @state &+= 0x9e3779b97f4a7c15_u64
        val = @state
        val = (val ^ (val >> 30)) &* 0xbf58476d1ce4e5b9_u64
        val = (val ^ (val >> 27)) &* 0x94d049bb133111eb_u64
        val = val ^ (val >> 31)
        (val >> 11).to_f64 / (1_u64 << 53).to_f64
      end
    end

    def self.load_scene(path : String) : SceneInput
      raise Error.new("Bake scene file not found: #{path}") unless File.exists?(path)
      raw = begin
        JSON.parse(File.read(path))
      rescue ex : JSON::ParseException
        raise Error.new("Invalid JSON in #{path}: #{ex.message}")
      end
      root = raw.as_h? || raise Error.new("Bake scene root must be a JSON object")
      ambient = parse_rgb(root["ambient"]?, {0.05, 0.05, 0.08})
      lights = parse_lights(root["lights"]?)
      triangles = parse_triangles(root["triangles"]?)
      probe_grid = parse_probe_grid(root["probe_grid"]?)
      SceneInput.new(ambient, lights, triangles, probe_grid)
    end

    def self.bake(scene : SceneInput, options : BakeOptions, output_path : String,
                  probes_path : String? = nil) : BakeSummary
      raise Error.new("Lightmap dimensions must be positive") unless options.width > 0 && options.height > 0
      total = options.width * options.height
      texels = Array(Float64).new(total * 3, 0.0)
      occupied = Array(Bool).new(total, false)

      rasterize_and_shade(scene, options, texels, occupied)
      dilate(texels, occupied, options.width, options.height, options.dilation)

      lit_count = occupied.count(true)
      lum_sum = 0.0
      total.times do |idx|
        next unless occupied[idx]
        lum_sum += 0.2126 * texels[idx * 3] + 0.7152 * texels[idx * 3 + 1] + 0.0722 * texels[idx * 3 + 2]
      end
      mean_lum = lit_count > 0 ? lum_sum / lit_count : 0.0

      write_lightmap(output_path, options, texels, lit_count, mean_lum)

      probe_count = 0
      if ppath = probes_path
        grid = scene.probe_grid || default_probe_grid(scene.triangles)
        probe_count = bake_and_write_probes(scene, grid, options, ppath)
      end

      BakeSummary.new(options.width, options.height, lit_count, probe_count, mean_lum, output_path, probes_path)
    end

    private def self.rasterize_and_shade(scene : SceneInput, options : BakeOptions,
                                         texels : Array(Float64), occupied : Array(Bool)) : Nil
      rng = Rng.new(options.seed)
      w = options.width
      h = options.height
      scene.triangles.each do |tri|
        min_u = {tri.uv0[0], tri.uv1[0], tri.uv2[0]}.min
        max_u = {tri.uv0[0], tri.uv1[0], tri.uv2[0]}.max
        min_v = {tri.uv0[1], tri.uv1[1], tri.uv2[1]}.min
        max_v = {tri.uv0[1], tri.uv1[1], tri.uv2[1]}.max
        x0 = (min_u * w).floor.to_i.clamp(0, w - 1)
        x1 = (max_u * w).ceil.to_i.clamp(0, w - 1)
        y0 = (min_v * h).floor.to_i.clamp(0, h - 1)
        y1 = (max_v * h).ceil.to_i.clamp(0, h - 1)
        (y0..y1).each do |row|
          v = (row + 0.5) / h
          (x0..x1).each do |col|
            u = (col + 0.5) / w
            bary = barycentric_2d(u, v, tri.uv0, tri.uv1, tri.uv2)
            next unless bary
            b0, b1, b2 = bary
            pos = tri.v0 * b0 + tri.v1 * b1 + tri.v2 * b2
            r, g, b = shade_point(scene, pos, tri.normal, options.samples, options.bounces, rng)
            idx = row * w + col
            occupied[idx] = true
            texels[idx * 3] = r
            texels[idx * 3 + 1] = g
            texels[idx * 3 + 2] = b
          end
        end
      end
    end

    private def self.shade_point(scene : SceneInput, pos : Vec3, normal : Vec3,
                                 samples : Int32, bounces : Int32, rng : Rng) : Tuple(Float64, Float64, Float64)
      r, g, b = direct_irradiance(scene, pos, normal)
      if bounces > 0 && samples > 0
        ir, ig, ib = indirect_irradiance(scene, pos, normal, samples, bounces, rng)
        r += ir
        g += ig
        b += ib
      else
        r += scene.ambient[0]
        g += scene.ambient[1]
        b += scene.ambient[2]
      end
      {r, g, b}
    end

    private def self.direct_irradiance(scene : SceneInput, pos : Vec3, normal : Vec3) : Tuple(Float64, Float64, Float64)
      r = 0.0
      g = 0.0
      b = 0.0
      origin = pos + normal * 1e-4
      scene.lights.each do |light|
        if light.kind == "directional"
          dir = light.vector.normalized
          ndl = normal.dot(dir)
          next if ndl <= 0.0
          next if occluded?(scene.triangles, origin, dir, 1e6)
          scale = light.intensity * ndl
          r += light.color[0] * scale
          g += light.color[1] * scale
          b += light.color[2] * scale
        else
          delta = light.vector - pos
          dist = delta.length
          next if dist <= 1e-6 || (light.range > 0.0 && dist > light.range)
          dir = delta * (1.0 / dist)
          ndl = normal.dot(dir)
          next if ndl <= 0.0
          next if occluded?(scene.triangles, origin, dir, dist - 2e-4)
          atten = light.range > 0.0 ? (1.0 - dist / light.range) ** 2 : 1.0 / (1.0 + dist * dist)
          scale = light.intensity * atten * ndl
          r += light.color[0] * scale
          g += light.color[1] * scale
          b += light.color[2] * scale
        end
      end
      {r, g, b}
    end

    private def self.indirect_irradiance(scene : SceneInput, pos : Vec3, normal : Vec3,
                                         samples : Int32, bounces : Int32, rng : Rng) : Tuple(Float64, Float64, Float64)
      origin = pos + normal * 1e-4
      ir = 0.0
      ig = 0.0
      ib = 0.0
      samples.times do
        dir = cosine_hemisphere(normal, rng)
        hit = trace(scene.triangles, origin, dir, 1e6)
        if hit
          tri, dist = hit
          hit_pos = origin + dir * dist
          dr, dg, db = direct_irradiance(scene, hit_pos, tri.normal)
          if bounces > 1
            br, bg, bb = indirect_irradiance(scene, hit_pos, tri.normal, {samples // 4, 2}.max, bounces - 1, rng)
            dr += br
            dg += bg
            db += bb
          else
            dr += scene.ambient[0]
            dg += scene.ambient[1]
            db += scene.ambient[2]
          end
          ir += dr * tri.albedo[0]
          ig += dg * tri.albedo[1]
          ib += db * tri.albedo[2]
        else
          ir += scene.ambient[0]
          ig += scene.ambient[1]
          ib += scene.ambient[2]
        end
      end
      inv = 1.0 / samples
      {ir * inv, ig * inv, ib * inv}
    end

    private def self.cosine_hemisphere(normal : Vec3, rng : Rng) : Vec3
      u1 = rng.next_f64
      u2 = rng.next_f64
      r = ::Math.sqrt(u1)
      phi = 2.0 * ::Math::PI * u2
      lx = r * ::Math.cos(phi)
      ly = r * ::Math.sin(phi)
      lz = ::Math.sqrt({0.0, 1.0 - u1}.max)
      up = normal.y.abs < 0.99 ? Vec3.new(0.0, 1.0, 0.0) : Vec3.new(1.0, 0.0, 0.0)
      tangent = up.cross(normal).normalized
      bitangent = normal.cross(tangent)
      (tangent * lx + bitangent * ly + normal * lz).normalized
    end

    private def self.occluded?(triangles : Array(Triangle), origin : Vec3, dir : Vec3, max_t : Float64) : Bool
      triangles.any? { |tri| hit_triangle(tri, origin, dir, max_t) != nil }
    end

    private def self.trace(triangles : Array(Triangle), origin : Vec3, dir : Vec3,
                           max_t : Float64) : Tuple(Triangle, Float64)?
      best_t = max_t
      best_tri : Triangle? = nil
      triangles.each do |tri|
        if dist = hit_triangle(tri, origin, dir, best_t)
          best_t = dist
          best_tri = tri
        end
      end
      best_tri.try { |tri| {tri, best_t} }
    end

    private def self.hit_triangle(tri : Triangle, origin : Vec3, dir : Vec3, max_t : Float64) : Float64?
      e1 = tri.v1 - tri.v0
      e2 = tri.v2 - tri.v0
      pvec = dir.cross(e2)
      det = e1.dot(pvec)
      return if det.abs < 1e-8
      inv_det = 1.0 / det
      tvec = origin - tri.v0
      u = tvec.dot(pvec) * inv_det
      return if u < 0.0 || u > 1.0
      qvec = tvec.cross(e1)
      v = dir.dot(qvec) * inv_det
      return if v < 0.0 || u + v > 1.0
      dist = e2.dot(qvec) * inv_det
      dist > 1e-5 && dist < max_t ? dist : nil
    end

    private def self.barycentric_2d(u : Float64, v : Float64,
                                    a : Tuple(Float64, Float64),
                                    b : Tuple(Float64, Float64),
                                    c : Tuple(Float64, Float64)) : Tuple(Float64, Float64, Float64)?
      v0x = b[0] - a[0]
      v0y = b[1] - a[1]
      v1x = c[0] - a[0]
      v1y = c[1] - a[1]
      v2x = u - a[0]
      v2y = v - a[1]
      denom = v0x * v1y - v1x * v0y
      return if denom.abs < 1e-10
      inv = 1.0 / denom
      w1 = (v2x * v1y - v1x * v2y) * inv
      w2 = (v0x * v2y - v2x * v0y) * inv
      w0 = 1.0 - w1 - w2
      return if w0 < -1e-4 || w1 < -1e-4 || w2 < -1e-4
      {w0, w1, w2}
    end

    private def self.dilate(texels : Array(Float64), occupied : Array(Bool),
                            width : Int32, height : Int32, passes : Int32) : Nil
      passes.times do
        next_occ = occupied.dup
        next_tex = texels.dup
        height.times do |row|
          width.times do |col|
            idx = row * width + col
            next if occupied[idx]
            sr = 0.0
            sg = 0.0
            sb = 0.0
            count = 0
            {-1, 0, 1}.each do |off_y|
              {-1, 0, 1}.each do |off_x|
                next if off_x == 0 && off_y == 0
                nx = col + off_x
                ny = row + off_y
                next if nx < 0 || nx >= width || ny < 0 || ny >= height
                nidx = ny * width + nx
                next unless occupied[nidx]
                sr += texels[nidx * 3]
                sg += texels[nidx * 3 + 1]
                sb += texels[nidx * 3 + 2]
                count += 1
              end
            end
            if count > 0
              next_occ[idx] = true
              next_tex[idx * 3] = sr / count
              next_tex[idx * 3 + 1] = sg / count
              next_tex[idx * 3 + 2] = sb / count
            end
          end
        end
        occupied.replace(next_occ)
        texels.replace(next_tex)
      end
    end

    private def self.bake_and_write_probes(scene : SceneInput, grid : ProbeGrid,
                                           options : BakeOptions, path : String) : Int32
      nx, ny, nz = grid.resolution
      rng = Rng.new(options.seed ^ 0x243f6a8885a308d3_u64)
      probes = [] of Array(Float64)
      sky_occ = [] of Float64
      sample_count = {options.samples, 8}.max
      nz.times do |grid_z|
        fz = nz > 1 ? grid_z.to_f64 / (nz - 1) : 0.5
        ny.times do |grid_y|
          fy = ny > 1 ? grid_y.to_f64 / (ny - 1) : 0.5
          nx.times do |grid_x|
            fx = nx > 1 ? grid_x.to_f64 / (nx - 1) : 0.5
            pos = Vec3.new(
              grid.min.x + (grid.max.x - grid.min.x) * fx,
              grid.min.y + (grid.max.y - grid.min.y) * fy,
              grid.min.z + (grid.max.z - grid.min.z) * fz
            )
            sh, sky = bake_probe_sh(scene, pos, sample_count, rng)
            probes << sh
            sky_occ << sky
          end
        end
      end
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, JSON.build(indent: 2) do |json|
        json.object do
          json.field "schema", PROBE_SCHEMA
          json.field "min", [grid.min.x, grid.min.y, grid.min.z]
          json.field "max", [grid.max.x, grid.max.y, grid.max.z]
          json.field "resolution", [nx, ny, nz]
          json.field "probes", probes
          json.field "sky_occlusion", sky_occ
        end
      end)
      probes.size
    end

    private def self.bake_probe_sh(scene : SceneInput, pos : Vec3, samples : Int32,
                                   rng : Rng) : Tuple(Array(Float64), Float64)
      coeffs = Array(Float64).new(27, 0.0)
      sky_hits = 0
      weight = (4.0 * ::Math::PI) / samples
      samples.times do
        z = 1.0 - 2.0 * rng.next_f64
        phi = 2.0 * ::Math::PI * rng.next_f64
        rad = ::Math.sqrt({0.0, 1.0 - z * z}.max)
        dir = Vec3.new(rad * ::Math.cos(phi), z, rad * ::Math.sin(phi))
        if hit = trace(scene.triangles, pos, dir, 1e6)
          tri, dist = hit
          hit_pos = pos + dir * dist
          dr, dg, db = direct_irradiance(scene, hit_pos, tri.normal)
          r = (dr + scene.ambient[0]) * tri.albedo[0]
          g = (dg + scene.ambient[1]) * tri.albedo[1]
          b = (db + scene.ambient[2]) * tri.albedo[2]
        else
          sky_hits += 1
          r, g, b = scene.ambient
        end
        basis = sh_irradiance_basis(dir)
        9.times do |band|
          bw = basis[band] * weight
          coeffs[band * 3] += r * bw
          coeffs[band * 3 + 1] += g * bw
          coeffs[band * 3 + 2] += b * bw
        end
      end
      {coeffs, sky_hits.to_f64 / samples}
    end

    private def self.sh_irradiance_basis(dir : Vec3) : StaticArray(Float64, 9)
      a0 = ::Math::PI
      a1 = (2.0 * ::Math::PI) / 3.0
      a2 = ::Math::PI / 4.0
      x, y, z = dir.x, dir.y, dir.z
      StaticArray[
        0.28209479 * a0,
        0.48860251 * y * a1,
        0.48860251 * z * a1,
        0.48860251 * x * a1,
        1.09254843 * x * y * a2,
        1.09254843 * y * z * a2,
        0.31539157 * (3.0 * z * z - 1.0) * a2,
        1.09254843 * x * z * a2,
        0.54627422 * (x * x - y * y) * a2,
      ]
    end

    private def self.write_lightmap(path : String, options : BakeOptions, texels : Array(Float64),
                                    lit_texels : Int32, mean_luminance : Float64) : Nil
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, JSON.build(indent: 2) do |json|
        json.object do
          json.field "schema", LIGHTMAP_SCHEMA
          json.field "width", options.width
          json.field "height", options.height
          json.field "samples", options.samples
          json.field "bounces", options.bounces
          json.field "lit_texels", lit_texels
          json.field "mean_luminance", mean_luminance
          json.field "texels", texels
        end
      end)
    end

    private def self.default_probe_grid(triangles : Array(Triangle)) : ProbeGrid
      return ProbeGrid.new(Vec3.new(-1.0, 0.0, -1.0), Vec3.new(1.0, 2.0, 1.0), {2, 2, 2}) if triangles.empty?
      min_x = min_y = min_z = Float64::INFINITY
      max_x = max_y = max_z = -Float64::INFINITY
      triangles.each do |tri|
        {tri.v0, tri.v1, tri.v2}.each do |vert|
          min_x = {min_x, vert.x}.min
          min_y = {min_y, vert.y}.min
          min_z = {min_z, vert.z}.min
          max_x = {max_x, vert.x}.max
          max_y = {max_y, vert.y}.max
          max_z = {max_z, vert.z}.max
        end
      end
      ProbeGrid.new(Vec3.new(min_x, min_y, min_z), Vec3.new(max_x, max_y + 1.0, max_z), {2, 2, 2})
    end

    private def self.parse_rgb(node : JSON::Any?, default : Tuple(Float64, Float64, Float64)) : Tuple(Float64, Float64, Float64)
      arr = node.try(&.as_a?)
      return default unless arr && arr.size >= 3
      {num(arr[0]), num(arr[1]), num(arr[2])}
    end

    private def self.parse_vec3(node : JSON::Any?, default : Vec3 = Vec3.new(0.0, 0.0, 0.0)) : Vec3
      arr = node.try(&.as_a?)
      return default unless arr && arr.size >= 3
      Vec3.new(num(arr[0]), num(arr[1]), num(arr[2]))
    end

    private def self.parse_vec2(node : JSON::Any?) : Tuple(Float64, Float64)
      arr = node.try(&.as_a?) || raise Error.new("Expected 2-element UV array")
      raise Error.new("Expected 2-element UV array") if arr.size < 2
      {num(arr[0]), num(arr[1])}
    end

    private def self.parse_lights(node : JSON::Any?) : Array(Light)
      arr = node.try(&.as_a?) || return [] of Light
      arr.compact_map do |item|
        h = item.as_h? || next
        kind = h["kind"]?.try(&.as_s?) || "directional"
        vec = kind == "directional" ? parse_vec3(h["direction"]?, Vec3.new(0.0, 1.0, 0.0)) : parse_vec3(h["position"]?)
        color = parse_rgb(h["color"]?, {1.0, 1.0, 1.0})
        intensity = h["intensity"]?.try { |val| num(val) } || 1.0
        range = h["range"]?.try { |val| num(val) } || 0.0
        Light.new(kind, vec, color, intensity, range)
      end
    end

    private def self.parse_triangles(node : JSON::Any?) : Array(Triangle)
      arr = node.try(&.as_a?) || return [] of Triangle
      arr.compact_map do |item|
        h = item.as_h? || next
        v0 = parse_vec3(h["v0"]?)
        v1 = parse_vec3(h["v1"]?)
        v2 = parse_vec3(h["v2"]?)
        uv0 = parse_vec2(h["uv0"]?)
        uv1 = parse_vec2(h["uv1"]?)
        uv2 = parse_vec2(h["uv2"]?)
        normal = h["normal"]? ? parse_vec3(h["normal"]?).normalized : (v1 - v0).cross(v2 - v0).normalized
        albedo = parse_rgb(h["albedo"]?, {0.8, 0.8, 0.8})
        Triangle.new(v0, v1, v2, uv0, uv1, uv2, normal, albedo)
      end
    end

    private def self.parse_probe_grid(node : JSON::Any?) : ProbeGrid?
      h = node.try(&.as_h?) || return
      min = parse_vec3(h["min"]?)
      max = parse_vec3(h["max"]?, Vec3.new(1.0, 1.0, 1.0))
      res_arr = h["resolution"]?.try(&.as_a?)
      res = if res_arr && res_arr.size >= 3
              {res_arr[0].as_i, res_arr[1].as_i, res_arr[2].as_i}
            else
              {2, 2, 2}
            end
      ProbeGrid.new(min, max, res)
    end

    private def self.num(any : JSON::Any) : Float64
      any.as_f? || any.as_i?.try(&.to_f64) || any.as_i64?.try(&.to_f64) || 0.0
    end
  end
end
