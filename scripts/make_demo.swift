// Renders the demo clip used in the README: first light on a mountain range that does not exist.
// Everything is computed here on the GPU, so the clip carries no third-party material.
//
//   swiftc -O scripts/make_demo.swift -o .build/make_demo
//   .build/make_demo still 3.0 still.png              one frame, tone-mapped to sRGB
//   .build/make_demo clip 10 "First Light.mkv"        4K HDR10 with 5.1 sound (needs ffmpeg)
//
// Options: --size 3840x2160
import AppKit
import Metal

let shader = """
#include <metal_stdlib>
using namespace metal;

struct Params { float time; float exposure; uint hdr; uint pad; };

static float hash(float2 p) { p = 50.0 * fract(p * 0.3183099 + float2(0.71, 0.113)); return fract(p.x * p.y * (p.x + p.y)); }
static float hash3(float3 p) { p = fract(p * 0.1031); p += dot(p, p.zyx + 31.32); return fract((p.x + p.y) * p.z); }

// Value noise with its analytic derivative.
static float3 noised(float2 x) {
    float2 p = floor(x), w = fract(x);
    float2 u = w * w * w * (w * (w * 6.0 - 15.0) + 10.0);
    float2 du = 30.0 * w * w * (w * (w - 2.0) + 1.0);
    float a = hash(p), b = hash(p + float2(1, 0)), c = hash(p + float2(0, 1)), d = hash(p + float2(1, 1));
    return float3(a + (b - a) * u.x + (c - a) * u.y + (a - b - c + d) * u.x * u.y,
                  du * (float2(b - a, c - a) + (a - b - c + d) * u.yx));
}
static float fbm(float2 p) {
    float f = 0.0, a = 0.5;
    for (int i = 0; i < 6; i++) { f += a * noised(p).x; p = float2x2(1.6, 1.2, -1.2, 1.6) * p; a *= 0.5; }
    return f;
}
// Octaves are damped where the slope is already steep, which carves ridges and valleys.
static float carved(float2 p, int octaves) {
    float a = 0.0, b = 1.0; float2 d = 0.0;
    for (int i = 0; i < octaves; i++) {
        float3 n = noised(p);
        d += n.yz;
        a += b * n.x / (1.0 + dot(d, d));
        b *= 0.5;
        p = float2x2(1.6, 1.2, -1.2, 1.6) * p;
    }
    return a;
}

constant float kWorld = 64.0;        // side of the height map, in kilometres
constant float kWater = 0.0;

kernel void bake(texture2d<float, access::write> out [[texture(0)]], uint2 id [[thread_position_in_grid]]) {
    float2 p = (float2(id) + 0.5) / float(out.get_width()) * kWorld - kWorld * 0.5;
    float h = carved(p * 0.115 + float2(3.7, 1.3), 13);
    // A lake in front, a massif behind it, lower ground to the sides.
    float range = smoothstep(4.0, 17.0, p.y) * (1.0 - 0.45 * smoothstep(20.0, 32.0, p.y));
    float massif = exp(-pow((p.x - 2.2) / 7.5, 2.0) - pow((p.y - 17.5) / 6.0, 2.0));
    float shore = smoothstep(2.5, 9.0, p.y + 1.6 * fbm(p * 0.55) - 0.10 * abs(p.x));
    float z = shore * (0.10 + range * h * 3.0 + massif * (1.7 + 2.9 * h)) - 0.12 * (1.0 - shore);
    out.write(float4(z, 0, 0, 0), id);
}

struct Scene {
    texture2d<float> map; sampler s;
    float height(float2 p) const { return map.sample(s, p / kWorld + 0.5, level(0)).x; }
    float3 normal(float2 p, float e) const {
        return normalize(float3(height(p - float2(e, 0)) - height(p + float2(e, 0)), 2.0 * e,
                                height(p - float2(0, e)) - height(p + float2(0, e))));
    }
    float march(float3 ro, float3 rd, float tmax) const {
        float t = 0.02, prev = 0.0;
        for (int i = 0; i < 420; i++) {
            float3 p = ro + rd * t;
            if (p.y > 6.5 && rd.y > 0.0) return -1.0;
            float d = p.y - height(p.xz);
            if (d < 0.0004 * t) {
                float a = prev, b = t;
                for (int k = 0; k < 7; k++) { float m = 0.5 * (a + b); float3 q = ro + rd * m; if (q.y < height(q.xz)) b = m; else a = m; }
                return 0.5 * (a + b);
            }
            prev = t;
            t += max(0.30 * d, 0.0025 * t + 0.004);
            if (t > tmax) break;
        }
        return -1.0;
    }
    float shadow(float3 p, float3 l) const {
        float k = 1.0, t = 0.03;
        for (int i = 0; i < 90; i++) {
            float3 q = p + l * t;
            if (q.y > 6.0) break;
            float d = q.y - height(q.xz);
            k = min(k, 26.0 * d / t + 0.35);
            if (k < 0.0) return 0.0;
            t += clamp(d * 0.55, 0.03, 0.6);
        }
        return smoothstep(0.0, 1.0, k);
    }
};

constant float3 kSun = float3(-0.840, 0.092, -0.330);   // low, from behind the left shoulder

// Scene light is linear BT.709; 1.0 is diffuse white.
static float3 sky(float3 rd, float time, bool stars) {
    float3 l = normalize(kSun);
    float y = max(rd.y, 0.0);
    float3 zenith = float3(0.012, 0.030, 0.095), mid = float3(0.085, 0.125, 0.270), low = float3(0.62, 0.33, 0.30);
    float3 c = mix(mid, zenith, smoothstep(0.10, 0.62, y));
    c = mix(low, c, smoothstep(-0.02, 0.26, y));
    // The belt of Venus: pink above the blue shadow of the Earth, opposite the sun.
    c += float3(0.20, 0.06, 0.07) * exp(-pow((y - 0.13) / 0.06, 2.0));
    c = mix(c, float3(0.115, 0.135, 0.245), 0.65 * exp(-y * 26.0));
    // High cirrus, lit from below.
    if (rd.y > 0.02) {
        float2 q = rd.xz / (rd.y + 0.10);
        q += float2(time * 0.006, 0.0);
        float wisps = fbm(float2(q.x * 0.9 + 0.5 * fbm(q * 1.4), q.y * 3.2));
        float veil = smoothstep(0.50, 0.86, wisps) * smoothstep(0.05, 0.20, rd.y) * (1.0 - smoothstep(0.40, 0.75, rd.y));
        c = mix(c, float3(1.10, 0.42, 0.33), 0.55 * veil);
    }
    if (stars && rd.y > 0.12) {
        float3 g = rd * 210.0; float3 cell = floor(g);
        float h = hash3(cell);
        if (h > 0.9940) {
            float3 o = fract(g) - 0.5 - 0.3 * (float3(hash3(cell + 7.1), hash3(cell + 3.3), hash3(cell + 9.7)) - 0.5);
            float mag = pow((h - 0.9940) / 0.0060, 5.0);
            float tw = 0.85 + 0.15 * sin(time * 3.0 + h * 900.0);
            c += (0.10 + 2.6 * mag) * tw * exp(-dot(o, o) * 260.0) * smoothstep(0.16, 0.42, rd.y) * float3(0.86, 0.93, 1.10);
        }
    }
    return c;
}

// `t` is the distance along this ray; `far` the whole way to the eye, which is longer in a reflection.
static float3 ground(thread const Scene &sc, float3 ro, float3 rd, float t, float far, float time) {
    float3 p = ro + rd * t, l = normalize(kSun);
    float3 n = sc.normal(p.xz, max(0.006, 0.0009 * far));
    float3 fine = float3(noised(p.xz * 46.0).yz, noised(p.xz * 115.0).y).xzy * 0.055;
    float3 nr = normalize(n + float3(fine.x, 0.0, fine.z) * smoothstep(30.0, 8.0, far));
    float grain = fbm(p.xz * 9.0);
    float3 rock = mix(float3(0.105, 0.088, 0.080), float3(0.205, 0.175, 0.160), grain);
    rock *= 0.72 + 0.45 * noised(float2(p.y * 26.0, p.x * 1.5)).x;                       // strata
    float3 low = mix(float3(0.030, 0.038, 0.022), float3(0.070, 0.066, 0.036), grain);
    float3 base = mix(low, rock, smoothstep(0.30, 0.95, p.y + 0.6 * (1.0 - n.y)));
    float snow = smoothstep(0.75, 1.55, p.y + 0.75 * (grain - 0.5)) * smoothstep(0.50, 0.72, nr.y + 0.10 * (grain - 0.5) + 0.05 * p.y);
    base = mix(base, float3(0.80, 0.84, 0.90), snow);
    float direct = saturate(dot(nr, l));
    if (direct > 0.0) direct *= sc.shadow(p + n * 0.012, l);
    float up = 0.5 + 0.5 * nr.y;
    float3 c = base * direct * float3(4.7, 1.62, 0.62);                                    // alpenglow
    c += base * up * float3(0.120, 0.180, 0.365);
    c += base * saturate(dot(nr, normalize(float3(-l.x, 0.1, -l.z)))) * float3(0.085, 0.055, 0.060);
    // Air: thin and blue at height, a mist lying on the lake.
    float air = 1.0 - exp(-0.0125 * far);
    float3 haze = mix(float3(0.150, 0.180, 0.320), float3(0.46, 0.27, 0.27), pow(saturate(dot(rd, l) * 0.5 + 0.5), 2.0));
    c = mix(c, haze, air);
    float drift = 0.55 + 0.9 * fbm(p.xz * 0.35 + float2(time * 0.03, 0.0));
    float mist = saturate((1.0 - exp(-0.10 * far)) * exp(-p.y * 5.2) * drift);
    return mix(c, float3(0.225, 0.225, 0.345), 0.72 * mist);
}

static float3 trace(thread const Scene &sc, float3 ro, float3 rd, float time) {
    float tw = rd.y < 0.0 ? (kWater - ro.y) / rd.y : -1.0;
    float t = sc.march(ro, rd, 46.0);
    if (tw > 0.0 && (t < 0.0 || tw < t)) {
        float3 p = ro + rd * tw;
        float2 q = p.xz;
        float calm = 0.0036 / (1.0 + 0.16 * tw);
        float2 r = noised(float2(q.x * 7.0, q.y * 26.0 - time * 0.55)).yz + 0.5 * noised(float2(q.x * 17.0 + 4.0, q.y * 61.0 + time * 0.8)).yz;
        float gust = smoothstep(0.45, 0.75, fbm(q * float2(0.20, 0.75) + float2(time * 0.02, 3.0)));
        float3 n = normalize(float3(r.x * calm, 1.0, r.y * calm * (1.0 + 5.0 * gust)));
        float3 rr = reflect(rd, n); rr.y = max(rr.y, 0.002); rr = normalize(rr);
        float t2 = sc.march(p + float3(0, 0.002, 0), rr, 46.0);
        float3 c = t2 > 0.0 ? ground(sc, p, rr, t2, t2 + tw, time) : sky(rr, time, false);
        float f = 0.02 + 0.98 * pow(1.0 - saturate(dot(n, -rd)), 5.0);
        c = mix(float3(0.006, 0.013, 0.024), c, 0.16 + 0.80 * f);
        float mist = (1.0 - exp(-0.040 * tw)) * (0.5 + 0.8 * fbm(q * 0.35 + float2(time * 0.03, 0.0)));
        return mix(c, float3(0.225, 0.225, 0.345), saturate(0.42 * mist));
    }
    return t > 0.0 ? ground(sc, ro, rd, t, t, time) : sky(rd, time, true);
}

static float3 pq(float3 nits) {
    float3 y = pow(max(nits, 0.0) / 10000.0, 0.1593017578125);
    return pow((0.8359375 + 18.8515625 * y) / (1.0 + 18.6875 * y), 78.84375);
}

kernel void render(texture2d<float, access::write> out [[texture(0)]], texture2d<float> map [[texture(1)]],
                   constant Params &u [[buffer(0)]], uint2 id [[thread_position_in_grid]]) {
    constexpr sampler smp(filter::linear, address::clamp_to_edge);
    Scene sc{map, smp};
    float2 res = float2(out.get_width(), out.get_height());
    float3 ro = float3(-0.35 + 0.035 * u.time, 0.105, -3.6 + 0.10 * u.time), at = float3(1.75, 1.95, 17.0);
    float3 f = normalize(at - ro), r = normalize(cross(float3(0, 1, 0), f)), up = cross(f, r);
    float3 c = 0.0;
    const int aa = 2;
    for (int j = 0; j < aa; j++) for (int i = 0; i < aa; i++) {
        float2 o = (float2(i, j) + 0.5) / float(aa);
        float2 p = (2.0 * (float2(id) + o) - res) / res.y; p.y = -p.y;
        c += min(trace(sc, ro, normalize(p.x * r + p.y * up + 2.30 * f), u.time), 9.0);
    }
    c *= u.exposure / float(aa * aa);
    float2 v = float2(id) / res - 0.5; c *= 1.0 - 0.42 * dot(v, v);
    float n = (hash3(float3(float2(id), u.time * 24.0)) - 0.5);
    if (u.hdr) {
        float3x3 to2020 = float3x3(float3(0.6274, 0.0691, 0.0164), float3(0.3293, 0.9195, 0.0880), float3(0.0433, 0.0114, 0.8956));
        float3 e = pq(to2020 * c * 203.0) + n / 1023.0;
        out.write(float4(saturate(e), 1.0), id);
    } else {
        c = c * (1.0 + c / 9.0) / (1.0 + c);                       // highlights roll off instead of clipping
        c *= 1.55;
        float3 s = select(1.055 * pow(max(c, 0.0), 1.0 / 2.4) - 0.055, 12.92 * c, c < 0.0031308);
        out.write(float4(saturate(s + n / 255.0), 1.0), id);
    }
}
"""

struct Params { var time: Float; var exposure: Float; var hdr: UInt32; var pad: UInt32 = 0 }

func fail(_ s: String) -> Never { FileHandle.standardError.write((s + "\n").data(using: .utf8)!); exit(1) }

var args = Array(CommandLine.arguments.dropFirst())
var width = 3840, height = 2160
if let i = args.firstIndex(of: "--size"), i + 1 < args.count {
    let wh = args[i + 1].split(separator: "x").compactMap { Int($0) }
    if wh.count == 2 { width = wh[0]; height = wh[1] }
    args.removeSubrange(i...(i + 1))
}
guard args.count >= 3, let number = Double(args[1]) else { fail("usage: make_demo still <time> <out.png> | clip <seconds> <out.mkv>  [--size WxH]") }
guard let device = MTLCreateSystemDefaultDevice(), device.supports32BitFloatFiltering, let queue = device.makeCommandQueue() else {
    fail("needs a GPU that filters 32-bit float textures (M3 or later)")
}
let library: MTLLibrary
do { library = try device.makeLibrary(source: shader, options: nil) } catch { fail("\(error)") }
let bake = try! device.makeComputePipelineState(function: library.makeFunction(name: "bake")!)
let render = try! device.makeComputePipelineState(function: library.makeFunction(name: "render")!)

func texture(_ format: MTLPixelFormat, _ w: Int, _ h: Int, shared: Bool) -> MTLTexture {
    let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: w, height: h, mipmapped: false)
    d.usage = [.shaderRead, .shaderWrite]
    d.storageMode = shared ? .shared : .private
    return device.makeTexture(descriptor: d)!
}
func dispatch(_ p: MTLComputePipelineState, _ w: Int, _ h: Int, _ setup: (MTLComputeCommandEncoder) -> Void) {
    let cb = queue.makeCommandBuffer()!, e = cb.makeComputeCommandEncoder()!
    e.setComputePipelineState(p)
    setup(e)
    e.dispatchThreads(MTLSize(width: w, height: h, depth: 1), threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
    e.endEncoding()
    cb.commit()
    cb.waitUntilCompleted()
    if let err = cb.error { fail("GPU: \(err)") }
}

let map = texture(.r32Float, 4096, 4096, shared: false)
dispatch(bake, 4096, 4096) { $0.setTexture(map, index: 0) }

let still = args[0] == "still"
let target = texture(still ? .rgba8Unorm : .rgba16Unorm, width, height, shared: true)
let stride = width * (still ? 4 : 8)
var pixels = Data(count: stride * height)
func frame(_ t: Double) {
    var p = Params(time: Float(t), exposure: 1.0, hdr: still ? 0 : 1)
    dispatch(render, width, height) {
        $0.setTexture(target, index: 0)
        $0.setTexture(map, index: 1)
        $0.setBytes(&p, length: MemoryLayout<Params>.stride, index: 0)
    }
    pixels.withUnsafeMutableBytes {
        target.getBytes($0.baseAddress!, bytesPerRow: stride, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
    }
}

if still {
    frame(number)
    let provider = CGDataProvider(data: pixels as CFData)!
    let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: stride,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                        provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
    try! NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: args[2]))
} else {
    let fps = 24, frames = Int(number * Double(fps))
    let ff = Process()
    ff.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
    // Sound: wind, six slightly different streams of filtered noise, so the track is real 5.1.
    let wind = (0..<6).map { "anoisesrc=color=brown:amplitude=0.25:sample_rate=48000:duration=\(number):seed=\($0 + 11),lowpass=f=\($0 == 3 ? 90 : 520 + 60 * $0),tremolo=f=0.\(12 + $0):d=0.6[a\($0)]" }
    let graph = wind.joined(separator: ";") + ";[a0][a1][a2][a3][a4][a5]amerge=inputs=6,pan=5.1|c0=c0|c1=c1|c2=0.5*c2|c3=c3|c4=c4|c5=c5[a];"
        + "[0:v]scale=out_color_matrix=bt2020nc:out_range=tv,format=p010le,setparams=color_primaries=bt2020:color_trc=smpte2084:colorspace=bt2020nc:range=tv[v]"
    ff.arguments = ["-hide_banner", "-loglevel", "error", "-y",
                    "-f", "rawvideo", "-pix_fmt", "rgba64le", "-s", "\(width)x\(height)", "-r", "\(fps)", "-i", "-",
                    "-filter_complex", graph, "-map", "[v]", "-map", "[a]",
                    "-c:v", "hevc_videotoolbox", "-profile:v", "main10", "-b:v", "45M", "-g", "48", "-tag:v", "hvc1",
                    "-c:a", "eac3", "-b:a", "448k", args[2]]
    let pipe = Pipe()
    ff.standardInput = pipe
    do { try ff.run() } catch { fail("ffmpeg: \(error)") }
    for i in 0..<frames {
        frame(Double(i) / Double(fps))
        pipe.fileHandleForWriting.write(pixels)
    }
    try? pipe.fileHandleForWriting.close()
    ff.waitUntilExit()
    if ff.terminationStatus != 0 { fail("ffmpeg exited with \(ff.terminationStatus)") }
}
