#include <metal_stdlib>
using namespace metal;

// Mirrors `ColorParams` in Renderer.swift.
struct ColorParams {
    float4 uvRect;        // xy = origin, zw = size of the sampled source region (Fill crops)
    float4 range;         // x = luma offset, y = luma scale, z = chroma scale
    float4 coefficients;  // x = Kr, y = Kb
};

struct VertexOut {
    float4 position [[position]];
    float2 uv;
};

constexpr sampler linearClamp(filter::linear, address::clamp_to_edge);

// One oversized triangle covering the viewport; uv (0,0) is the top-left of the image.
vertex VertexOut fullscreenVertex(uint vid [[vertex_id]]) {
    float2 uv = float2((vid << 1) & 2, vid & 2);
    VertexOut out;
    out.position = float4(uv * float2(2.0, -2.0) + float2(-1.0, 1.0), 0.0, 1.0);
    out.uv = uv;
    return out;
}

static float3 ycbcrToRGB(float y, float cb, float cr, constant ColorParams &p) {
    float luma = (y - p.range.x) * p.range.y;
    float u = (cb - 128.0 / 255.0) * p.range.z;
    float v = (cr - 128.0 / 255.0) * p.range.z;
    float kr = p.coefficients.x;
    float kb = p.coefficients.y;
    float r = luma + 2.0 * (1.0 - kr) * v;
    float b = luma + 2.0 * (1.0 - kb) * u;
    float g = (luma - kr * r - kb * b) / (1.0 - kr - kb);
    return saturate(float3(r, g, b));
}

// 420v / 420f: plane 0 = Y' (r8), plane 1 = CbCr (rg8).
fragment float4 biplanarFragment(VertexOut in [[stage_in]],
                                 texture2d<float> lumaTex [[texture(0)]],
                                 texture2d<float> chromaTex [[texture(1)]],
                                 constant ColorParams &p [[buffer(0)]]) {
    float2 uv = p.uvRect.xy + in.uv * p.uvRect.zw;
    float y = lumaTex.sample(linearClamp, uv).r;
    float2 c = chromaTex.sample(linearClamp, uv).rg;
    return float4(ycbcrToRGB(y, c.x, c.y, p), 1.0);
}

// YUY2 (gbgr422) / UYVY (bgrg422): the GPU unpacks 4:2:2 so g = Y', b = Cb, r = Cr.
fragment float4 packed422Fragment(VertexOut in [[stage_in]],
                                  texture2d<float> tex [[texture(0)]],
                                  constant ColorParams &p [[buffer(0)]]) {
    float2 uv = p.uvRect.xy + in.uv * p.uvRect.zw;
    float4 t = tex.sample(linearClamp, uv);
    return float4(ycbcrToRGB(t.g, t.b, t.r, p), 1.0);
}

// MARK: - Upscaling

constexpr sampler nearestClamp(filter::nearest, address::clamp_to_edge);

static float lanczos3(float x) {
    x = abs(x);
    if (x < 1e-5) return 1.0;
    if (x >= 3.0) return 0.0;
    float px = M_PI_F * x;
    return 3.0 * sin(px) * sin(px / 3.0) / (px * px);
}

// Separable Lanczos-3, horizontal half: source → (output width × source height).
// Each result is clamped to its two nearest source pixels so edges don't ring (no halos on HUD text).
fragment float4 lanczosHorizontal(VertexOut in [[stage_in]], texture2d<float> src [[texture(0)]]) {
    int w = src.get_width();
    int h = src.get_height();
    int row = clamp(int(in.uv.y * h), 0, h - 1);
    float x = in.uv.x * w - 0.5;
    float fx = floor(x);
    int base = int(fx);
    float f = x - fx;

    float4 sum = 0.0, lo = 0.0, hi = 0.0;
    float weights = 0.0;
    for (int i = -2; i <= 3; i++) {
        float wgt = lanczos3(float(i) - f);
        float4 c = src.read(uint2(clamp(base + i, 0, w - 1), row));
        sum += c * wgt;
        weights += wgt;
        if (i == 0) lo = hi = c;
        if (i == 1) { lo = min(lo, c); hi = max(hi, c); }
    }
    return clamp(sum / weights, lo, hi);
}

// Vertical half: (output width × source height) → the video area of the drawable.
fragment float4 lanczosVertical(VertexOut in [[stage_in]], texture2d<float> src [[texture(0)]]) {
    int w = src.get_width();
    int h = src.get_height();
    int col = clamp(int(in.uv.x * w), 0, w - 1);
    float y = in.uv.y * h - 0.5;
    float fy = floor(y);
    int base = int(fy);
    float f = y - fy;

    float4 sum = 0.0, lo = 0.0, hi = 0.0;
    float weights = 0.0;
    for (int i = -2; i <= 3; i++) {
        float wgt = lanczos3(float(i) - f);
        float4 c = src.read(uint2(col, clamp(base + i, 0, h - 1)));
        sum += c * wgt;
        weights += wgt;
        if (i == 0) lo = hi = c;
        if (i == 1) { lo = min(lo, c); hi = max(hi, c); }
    }
    return float4(clamp(sum / weights, lo, hi).rgb, 1.0);
}

// 1:1 copy of an already-scaled texture into the video area.
fragment float4 copyFragment(VertexOut in [[stage_in]], texture2d<float> src [[texture(0)]]) {
    return float4(src.sample(nearestClamp, in.uv).rgb, 1.0);
}

// MARK: - Frame generation input

// The interpolator only takes 420v, so 4:2:2 captures are repacked on the GPU first.
// Values stay in video range; no colour conversion happens here.
fragment float4 packedToLuma(VertexOut in [[stage_in]], texture2d<float> tex [[texture(0)]]) {
    return float4(tex.sample(linearClamp, in.uv).g);
}

fragment float4 packedToChroma(VertexOut in [[stage_in]], texture2d<float> tex [[texture(0)]]) {
    float4 t = tex.sample(linearClamp, in.uv);
    return float4(t.b, t.r, 0.0, 0.0);
}

// Scales one 420v plane (Y' as r8 or CbCr as rg8) into a smaller interpolator buffer.
fragment float4 resampleFragment(VertexOut in [[stage_in]], texture2d<float> tex [[texture(0)]]) {
    return tex.sample(linearClamp, in.uv);
}

// MARK: - Frame generation: still-pixel lock

struct StillParams {
    float tolerance;  // largest luma change that still counts as "didn't move"
    float step;       // 1 / real frames a pixel must hold still before it is locked
};

// How long each pixel has held still: counts up while the two newest real frames agree, and
// starts again from zero the moment they don't.
fragment float4 stillnessFragment(VertexOut in [[stage_in]],
                                  texture2d<float> current [[texture(0)]],
                                  texture2d<float> previous [[texture(1)]],
                                  texture2d<float> history [[texture(2)]],
                                  constant StillParams &p [[buffer(0)]]) {
    float change = abs(current.sample(nearestClamp, in.uv).r - previous.sample(nearestClamp, in.uv).r);
    float held = history.sample(nearestClamp, in.uv).r;
    return float4(change <= p.tolerance ? min(held + p.step, 1.0) : 0.0);
}

struct StillEdgeParams {
    float2 texel;    // one pixel of the picture
    float contrast;  // luma difference that makes an edge
    float reach;     // pixels either side within which a thin line's surroundings are looked for
};

constexpr sampler coarseClamp(filter::linear, mip_filter::nearest, address::clamp_to_edge);

// Which still pixels are worth taking from the real frame. Holding still isn't enough: a flat sky or
// a dark background holds still while the camera pans, and a thin thing crossing it (a post, a power
// line) is somewhere in between in the generated frame, on pixels that were sky in both real frames.
// Taking those from the real frame punched the post full of holes and cut the lines into dashes.
// r: the pixel is beside an edge whose other side is still too (text, an icon, a frame at rest).
//    Read through `coarseClamp` a few levels down, this reaches the flat inside of such things.
// g: the pixel is on a thin still line with moving picture on both sides (a plain crosshair bar).
fragment float4 stillEdgeFragment(VertexOut in [[stage_in]],
                                  texture2d<float> luma [[texture(0)]],
                                  texture2d<float> stillness [[texture(1)]],
                                  constant StillEdgeParams &p [[buffer(0)]]) {
    if (stillness.sample(nearestClamp, in.uv).r <= 0.99) { return float4(0.0); }
    float value = luma.sample(nearestClamp, in.uv).r;
    for (int y = -1; y <= 1; y++) {
        for (int x = -1; x <= 1; x++) {
            float2 uv = in.uv + float2(x, y) * p.texel;
            if (stillness.sample(nearestClamp, uv).r > 0.99 && abs(luma.sample(nearestClamp, uv).r - value) >= p.contrast) {
                return float4(1.0, 0.0, 0.0, 0.0);
            }
        }
    }
    const float2 directions[4] = { float2(-1.0, 0.0), float2(1.0, 0.0), float2(0.0, -1.0), float2(0.0, 1.0) };
    bool moving[4] = { false, false, false, false };
    for (int i = 1; i <= int(p.reach); i++) {
        for (int d = 0; d < 4; d++) {
            float2 uv = in.uv + directions[d] * float(i) * p.texel;
            if (stillness.sample(nearestClamp, uv).r <= 0.99 && abs(luma.sample(nearestClamp, uv).r - value) >= p.contrast) {
                moving[d] = true;
            }
        }
    }
    bool thin = (moving[0] && moving[1]) || (moving[2] && moving[3]);
    return float4(0.0, thin ? 1.0 : 0.0, 0.0, 0.0);
}

struct HoleParams {
    float2 band;    // how far in from the picture's edge holes are looked for, 0…1 each way
    float2 reach;   // how far round a pixel the real frames are asked what colours there are
    float ceiling;  // Cb + Cr above this is never a hole
    float margin;   // how far below the real frames' lowest Cb + Cr a hole is
};

// Where the generated frame has a hole: motion brings in picture from past the edge, which neither
// real frame has, and the interpolator leaves it part empty. Empty is zero in Y, Cb and Cr, which is
// green, so Cb + Cr falls below anything the real frames have round there. (Six drawn motions of a
// Forza picture, 1080p: real frames never below 216 of 510, holes down to 9, all within 130 px of
// the edge.) Drawn at the chroma plane's size.
fragment float4 holeFragment(VertexOut in [[stage_in]],
                             texture2d<float> generated [[texture(0)]],
                             texture2d<float> current [[texture(1)]],
                             texture2d<float> previous [[texture(2)]],
                             constant HoleParams &p [[buffer(0)]]) {
    float2 edge = min(in.uv, 1.0 - in.uv);
    if (all(edge >= p.band)) { return float4(0.0); }
    float2 made = generated.sample(linearClamp, in.uv).rg;
    float sum = made.r + made.g;
    if (sum >= p.ceiling) { return float4(0.0); }
    float lowest = 2.0;
    for (int y = -1; y <= 1; y++) {
        for (int x = -1; x <= 1; x++) {
            float2 uv = in.uv + float2(x, y) * p.reach;
            float2 a = current.sample(nearestClamp, uv).rg, b = previous.sample(nearestClamp, uv).rg;
            lowest = min(lowest, min(a.r + a.g, b.r + b.g));
        }
    }
    return float4(sum < lowest - p.margin ? 1.0 : 0.0);
}

// One plane of the in-between frame: pixels that have held still and are worth it (above: HUD, text,
// a fixed camera's detail) come straight from the real frame; everything else from the generated
// one, scaled up if it is smaller.
// For the half-size chroma plane the linear sample only passes when all four luma pixels are still.
// `valid` is the part of the generated frame, 0…1 each way, that the interpolator fills properly.
// It works in blocks of 16 and leaves what is past the last whole block half empty, which shows
// as green (1080 rows: the bottom 8, flickering in every generated frame while the camera moves).
// That strip comes from the real frame too, and so do the holes at the picture's edges (`holes`,
// above), with one chroma pixel round them.
fragment float4 lockStillFragment(VertexOut in [[stage_in]],
                                  texture2d<float> generated [[texture(0)]],
                                  texture2d<float> real [[texture(1)]],
                                  texture2d<float> stillness [[texture(2)]],
                                  texture2d<float> crosshair [[texture(3)]],
                                  texture2d<float> edges [[texture(4)]],
                                  texture2d<float> holes [[texture(5)]],
                                  constant float2 &valid [[buffer(0)]],
                                  constant float4 &zone [[buffer(1)]]) {
    float held = stillness.sample(linearClamp, in.uv).r;
    bool worth = edges.sample(nearestClamp, in.uv).g > 0.5
        || edges.sample(coarseClamp, in.uv, level(3.0)).r > 1.0 / 255.0;
    bool locked = (held > 0.99 && worth) || in.uv.x >= valid.x || in.uv.y >= valid.y;
    float2 rim = 0.5 / float2(holes.get_width(), holes.get_height());
    locked = locked || holes.sample(linearClamp, in.uv + rim).r + holes.sample(linearClamp, in.uv - rim).r
        + holes.sample(linearClamp, in.uv + float2(rim.x, -rim.y)).r
        + holes.sample(linearClamp, in.uv + float2(-rim.x, rim.y)).r > 0.0;
    // The crosshair hold's pixels (see below) too: a crosshair's edge is part crosshair, part moving
    // picture, and never counts as still by itself. No hold: the zone is empty.
    float2 inZone = (in.uv - zone.xy) / max(zone.zw, 1e-6);
    if (zone.z > 0.0 && all(inZone >= 0.0) && all(inZone <= 1.0)) {
        locked = locked || crosshair.sample(nearestClamp, inZone).r > 0.5;
    }
    return locked ? real.sample(nearestClamp, in.uv) : generated.sample(linearClamp, in.uv);
}

// MARK: - Frame generation: crosshair hold

// A crosshair stands still while the picture behind it moves. The interpolator gives every place
// one motion, the picture's, so it drags the crosshair along: each in-between frame has faint
// copies of it half the motion to either side, on moving pixels the still-pixel lock leaves alone.
// So the crosshair is painted out of what the interpolator is given, and the lock lays it back.

struct CrosshairParams {
    float4 zone;      // xy = origin, zw = size of the square round the centre, 0…1 of the picture
    float2 texel;     // one pixel of the full-size picture
    float reach;      // how far, in pixels, a bar's pixel may be from the picture either side of the bar
    float grow;       // pixels the mask grows by, to take in the crosshair's edge
    float span;       // how far it may be from the bar's ends
    float contrast;   // how much a crosshair's pixel stands out from what is round it
    float tolerance;  // how far a pixel may be from the value it settled at and still be "the same"
    float sameStep;   // 1 / real frames a pixel must stay the same before it can be a crosshair's
    float strong;     // a pixel that stands out by this much needs only `early` of that count
    float early;
    float2 unused;
};

// Over the zone only, for each pixel: the value it has settled at (r) and how long it has stayed
// within `tolerance` of that (g). One frame away from it costs two frames of the count; with the
// count at zero the pixel settles again where it is now.
// Not the stillness map, on two counts. The tolerance is far wider: a game's crosshair isn't quite
// constant by the time it gets here (some of the picture shows through it, and the card's scaler
// mixes its edge with what is behind), so on a bright wall its pixels stopped counting as still and
// the bars dropped out of in-between frames for as long as the camera kept turning (GTA, MS2130,
// Full: a bar missing from about one generated frame in ten during a fast turn). And it compares
// with the settled value, which follows the pixel slowly, not with the frame before.
fragment float4 crosshairSameFragment(VertexOut in [[stage_in]],
                                      texture2d<float> current [[texture(0)]],
                                      texture2d<float> history [[texture(1)]],
                                      constant CrosshairParams &p [[buffer(0)]]) {
    float value = current.sample(nearestClamp, p.zone.xy + in.uv * p.zone.zw).r;
    float2 settled = history.sample(nearestClamp, in.uv).rg;
    if (abs(value - settled.r) <= p.tolerance) {
        return float4(mix(settled.r, value, 0.125), min(settled.g + p.sameStep, 1.0), 0.0, 0.0);
    }
    float count = settled.g - 2.0 * p.sameStep;
    return count > 0.0 ? float4(settled.r, count, 0.0, 0.0) : float4(value, 0.0, 0.0, 0.0);
}

// Over the zone only: 1 where the pixel is a crosshair's. That is a pixel which
// - has stayed the same for a while (above), as nothing in a moving picture does (a short while
//   will do when it stands out by `strong`), and
// - stands out, brighter or darker by `contrast`, from the picture within `reach` on both sides
//   one way (left and right, or above and below) and within `span` on both sides the other way:
//   a short thin bar, a small dot, a ring.
// Standing out is what the first version of this didn't ask for. It asked for the picture round
// the pixel to be moving, which a few changing pixels in a dark, even picture satisfy: on real
// frames from a recording a tenth to a quarter of the zone was marked, bushes and all.
// With the camera at rest every thin line of the scenery passes too. They are taken from the real
// frame then, which is what they look like anyway, and let go the moment they move.
fragment float4 crosshairThinFragment(VertexOut in [[stage_in]],
                                      texture2d<float> current [[texture(0)]],
                                      texture2d<float> same [[texture(1)]],
                                      constant CrosshairParams &p [[buffer(0)]]) {
    float2 uv = p.zone.xy + in.uv * p.zone.zw;
    float value = current.sample(nearestClamp, uv).r;
    // Settled, and there now: the count survives one odd frame (so that doesn't cost a crosshair a
    // quarter of a second), but what is passing over the pixel in that frame isn't the crosshair.
    float2 settled = same.sample(nearestClamp, in.uv).rg;
    if (settled.g < p.early || abs(value - settled.r) > p.tolerance) { return float4(0.0); }
    // The full count, bar one frame away. Short of it only a pixel that stands out strongly passes.
    bool full = settled.g >= 1.0 - 2.5 * p.sameStep;
    // Brighter than (x) or darker than (y) something within reach / within span: left, right, up, down.
    bool2 near[4] = { bool2(false), bool2(false), bool2(false), bool2(false) };
    bool2 far[4] = { bool2(false), bool2(false), bool2(false), bool2(false) };
    bool2 strong[4] = { bool2(false), bool2(false), bool2(false), bool2(false) };
    const float2 directions[4] = { float2(-1.0, 0.0), float2(1.0, 0.0), float2(0.0, -1.0), float2(0.0, 1.0) };
    for (int i = 1; i <= int(p.span); i++) {
        for (int d = 0; d < 4; d++) {
            float other = current.sample(nearestClamp, uv + directions[d] * float(i) * p.texel).r;
            far[d] = far[d] || bool2(value - other > p.contrast, other - value > p.contrast);
            if (i <= int(p.reach)) { strong[d] = strong[d] || bool2(value - other > p.strong, other - value > p.strong); }
        }
        if (i == int(p.reach)) { for (int d = 0; d < 4; d++) { near[d] = far[d]; } }
    }
    bool ends[2] = { any(far[2]) && any(far[3]), any(far[0]) && any(far[1]) };  // of an upright bar, of a level one
    bool thin = (any(near[0] && near[1]) && ends[0]) || (any(near[2] && near[3]) && ends[1]);
    bool bold = (any(strong[0] && strong[1]) && ends[0]) || (any(strong[2] && strong[3]) && ends[1]);
    return float4((full && thin) || bold ? 1.0 : 0.0);
}

// The crosshair's pixels and the ones within `grow` of them: the crosshair with its edge.
fragment float4 crosshairGrowFragment(VertexOut in [[stage_in]],
                                      texture2d<float> thin [[texture(0)]],
                                      constant CrosshairParams &p [[buffer(0)]]) {
    float2 pixel = 1.0 / float2(thin.get_width(), thin.get_height());
    int grow = int(p.grow);
    float found = 0.0;
    for (int y = -grow; y <= grow; y++) {
        for (int x = -grow; x <= grow; x++) {
            float2 uv = in.uv + float2(x, y) * pixel;
            if (all(uv >= 0.0) && all(uv <= 1.0)) { found = max(found, thin.sample(nearestClamp, uv).r); }
        }
    }
    return float4(found);
}

// One plane of the interpolator's input, drawn over the zone only: a masked pixel becomes the mix
// of the nearest unmasked pixels left, right, above and below it, the nearer the stronger.
// Everything else is the plain sample, as the usual copy gives.
fragment float4 crosshairFillFragment(VertexOut in [[stage_in]],
                                      texture2d<float> source [[texture(0)]],
                                      texture2d<float> mask [[texture(1)]],
                                      constant CrosshairParams &p [[buffer(0)]]) {
    float4 plain = source.sample(linearClamp, in.uv);
    float2 inZone = (in.uv - p.zone.xy) / p.zone.zw;
    if (any(inZone < 0.0) || any(inZone > 1.0) || mask.sample(nearestClamp, inZone).r < 0.5) { return plain; }
    const float2 directions[4] = { float2(-1.0, 0.0), float2(1.0, 0.0), float2(0.0, -1.0), float2(0.0, 1.0) };
    float4 sum = float4(0.0);
    float weight = 0.0;
    for (int d = 0; d < 4; d++) {
        for (int i = 1; i <= int(p.reach) + 2 * int(p.grow) + 2; i++) {
            float2 uv = in.uv + directions[d] * float(i) * p.texel;
            float2 z = (uv - p.zone.xy) / p.zone.zw;
            bool masked = all(z >= 0.0) && all(z <= 1.0) && mask.sample(nearestClamp, z).r >= 0.5;
            if (!masked) {
                sum += source.sample(nearestClamp, uv) / float(i);
                weight += 1.0 / float(i);
                break;
            }
        }
    }
    return weight > 0.0 ? sum / weight : plain;
}

// MARK: - Latency test marker

fragment float4 solidFragment(VertexOut in [[stage_in]], constant float4 &color [[buffer(0)]]) {
    return color;
}
