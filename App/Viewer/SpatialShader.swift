/// Metal source of the spatial scene, compiled on the iPhone the first time a scene is shown (the build machine needs
/// no Metal toolchain for it). `scripts/check-spatial` compiles the part between the marks as C++ and renders with it.
enum SpatialShader {
    static let source = """
    #include <metal_stdlib>
    using namespace metal;

    struct Scene {
        float2 camera;    // where the eye is, -1 ... 1
        float strength;   // way of the farthest and nearest points, share of the width
        float pivot;      // depth that stands still
        float aspect;     // width / height
        float zoom;       // hides the edges that move in
        float sweep;      // the light that wakes the scene, 0 ... 1 across the photo
        float glow;       // how bright it is
    };
    struct Varying { float4 position [[position]]; float2 uv; };

    vertex Varying spatial_vertex(uint id [[vertex_id]]) {
        float2 p = float2(float((id << 1) & 2), float(id & 2));
        Varying o;
        o.position = float4(p.x * 2.0 - 1.0, 1.0 - p.y * 2.0, 0.0, 1.0);
        o.uv = p;
        return o;
    }

    // BEGIN SHARED
    constexpr sampler smp(filter::linear, address::clamp_to_edge);

    // Where a ray through p meets a layer. From near to far, so what is nearer covers what is behind it.
    static float2 spatial_hit(float2 p, float2 move, float pivot, texture2d<float> depth) {
        const int steps = 14;
        float z = 1.0;
        float2 s = p - move * (z - pivot);
        float before = 0.0;
        float2 last = s;
        for (int i = 0; i <= steps; i++) {
            z = 1.0 - float(i) / float(steps);
            s = p - move * (z - pivot);
            float gap = depth.sample(smp, s).r - z;
            if (gap >= 0.0) {
                float t = i == 0 ? 1.0 : clamp(before / (before + gap + 0.00001), 0.0, 1.0);
                return mix(last, s, t);
            }
            before = -gap;
            last = s;
        }
        return s;
    }

    static float4 spatial_color(float2 uv, constant Scene &scene, texture2d<float> photo, texture2d<float> back,
                                texture2d<float> backDepth, texture2d<float> frontDepth, texture2d<float> alpha) {
        // the light runs from the top left to the bottom right; behind it the photo has depth
        float way = (uv.x + uv.y) * 0.5;
        float front = scene.sweep * 1.5 - 0.25;
        float awake = smoothstep(way - 0.12, way + 0.12, front);
        float zoom = mix(1.0, scene.zoom, awake);
        float2 p = (uv - 0.5) / zoom + 0.5;
        float2 move = float2(scene.camera.x, scene.camera.y * scene.aspect) * (scene.strength * awake);

        float2 b = spatial_hit(p, move, scene.pivot, backDepth);
        float3 color = back.sample(smp, b).rgb;

        float2 f = spatial_hit(p, move, scene.pivot, frontDepth);
        float a = alpha.sample(smp, f).r;
        color = mix(color, photo.sample(smp, f).rgb, a);

        // before the light has passed: the photo as it is
        color = mix(photo.sample(smp, uv).rgb, color, awake);

        float d = max(backDepth.sample(smp, p).r, frontDepth.sample(smp, p).r * a);
        float x = (way + (d - 0.5) * 0.10 - front) / 0.075;     // near things light up first: the wave shows the depth
        float band = exp(-x * x) * scene.glow;
        float3 tint = float3(0.75 + 0.25 * sin(way * 7.0), 0.82 + 0.18 * sin(way * 7.0 + 2.1), 1.0);
        color = color + tint * (band * (0.16 + 0.34 * d)) * (float3(1.0) - color * 0.6);
        return float4(color, 1.0);
    }
    // END SHARED

    fragment float4 spatial_fragment(Varying in [[stage_in]], constant Scene &scene [[buffer(0)]],
                                     texture2d<float> photo [[texture(0)]], texture2d<float> back [[texture(1)]],
                                     texture2d<float> backDepth [[texture(2)]], texture2d<float> frontDepth [[texture(3)]],
                                     texture2d<float> alpha [[texture(4)]]) {
        return spatial_color(in.uv, scene, photo, back, backDepth, frontDepth, alpha);
    }
    """
}
