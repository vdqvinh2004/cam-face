import Accelerate
import AVFoundation
import CoreML
import CoreVideo
import Foundation
@preconcurrency import Vision

// CamFace recognition:
// Apple Vision face + landmark detection → five-point similarity alignment → FaceLiVTv2-S FP32
// Core ML (model/MODEL.md, CC BY-SA 4.0) → 512-D embedding. Enrollment builds a Face ID-style ring gallery.
// Unlock comparison considers only the face nearest the centre and also needs a basic liveness cue
// (a blink, or a head turn whose landmarks move like a 3D face, not a flat photo or screen) and no sign of a screen or a device
// (SpoofCues). Thresholds are uncalibrated; this stops a still photo and an obvious phone or tablet, not a
// good video or a mask.

struct FacePoint: Sendable, Equatable { var x: Double, y: Double }

enum FaceMath {
    /// 112×112 five-point template (image left eye, right eye, nose tip, left and right mouth corner).
    static let template: [FacePoint] = [
        .init(x: 38.2946, y: 51.6963), .init(x: 73.5318, y: 51.5014), .init(x: 56.0252, y: 71.7366),
        .init(x: 41.5493, y: 92.3655), .init(x: 70.7299, y: 92.2041)
    ]

    /// x' = a·x − b·y + tx, y' = b·x + a·y + ty (source image → crop).
    struct Similarity: Sendable {
        var a, b, tx, ty: Double
        func apply(_ p: FacePoint) -> FacePoint { .init(x: a*p.x - b*p.y + tx, y: b*p.x + a*p.y + ty) }
        func inverse(_ p: FacePoint) -> FacePoint {
            let x = p.x - tx, y = p.y - ty, d = a*a + b*b
            return .init(x: (a*x + b*y)/d, y: (-b*x + a*y)/d)
        }
    }

    static func fit(_ source: [FacePoint], to target: [FacePoint] = template) -> Similarity? {
        guard source.count == target.count, source.count >= 2,
              (source + target).allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else { return nil }
        let n = Double(source.count)
        let sx = source.map(\.x).reduce(0, +)/n, sy = source.map(\.y).reduce(0, +)/n
        let dx = target.map(\.x).reduce(0, +)/n, dy = target.map(\.y).reduce(0, +)/n
        var den = 0.0, dot = 0.0, cross = 0.0
        for (s, d) in zip(source, target) {
            let x = s.x - sx, y = s.y - sy, u = d.x - dx, v = d.y - dy
            den += x*x + y*y; dot += x*u + y*v; cross += x*v - y*u
        }
        guard den > 1e-6 else { return nil }
        let a = dot/den, b = cross/den
        guard a.isFinite, b.isFinite, a*a + b*b > 1e-10 else { return nil }
        return .init(a: a, b: b, tx: dx - a*sx + b*sy, ty: dy - b*sx - a*sy)
    }

    static func normalized(_ v: [Float]) -> [Float]? {
        let sum = v.reduce(0.0) { $0 + Double($1)*Double($1) }
        guard !v.isEmpty, sum.isFinite, sum > 1e-12 else { return nil }
        let length = Float(sqrt(sum))
        return v.map { $0/length }
    }

    /// Both inputs normalized.
    static func cosine(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count else { return -1 }
        return zip(a, b).reduce(0) { $0 + $1.0*$1.1 }
    }

    static func best(_ v: [Float], gallery: [[Float]]) -> Float {
        gallery.lazy.map { cosine(v, $0) }.max() ?? -1
    }

    /// Head turn from landmarks, in eye distances: h = nose offset from the eye midpoint along x
    /// (image coordinates), v = nose drop below the eye line.
    static func pose(_ p: [FacePoint]) -> (h: Double, v: Double) {
        let mid = FacePoint(x: (p[0].x + p[1].x)/2, y: (p[0].y + p[1].y)/2)
        let eye = max(hypot(p[1].x - p[0].x, p[1].y - p[0].y), 1e-6)
        return ((p[2].x - mid.x)/eye, (p[2].y - mid.y)/eye)
    }

    /// The homography (a flat plane seen from another angle) that best maps `a` onto `b`, as a function. Least
    /// squares on normalized points, then twice reweighted (Tukey) so a few moving points (lips) count less.
    /// nil for fewer than 6 points or a degenerate fit.
    static func homography(_ a: [FacePoint], _ b: [FacePoint]) -> ((FacePoint) -> FacePoint)? {
        guard a.count == b.count, a.count >= 6 else { return nil }
        func norm(_ p: [FacePoint]) -> (cx: Double, cy: Double, s: Double)? {
            let n = Double(p.count), cx = p.map(\.x).reduce(0, +)/n, cy = p.map(\.y).reduce(0, +)/n
            let spread = p.map { hypot($0.x - cx, $0.y - cy) }.reduce(0, +)/n
            return spread > 1e-9 ? (cx, cy, spread) : nil
        }
        guard let ta = norm(a), let tb = norm(b) else { return nil }
        let na = a.map { FacePoint(x: ($0.x - ta.cx)/ta.s, y: ($0.y - ta.cy)/ta.s) }
        let nb = b.map { FacePoint(x: ($0.x - tb.cx)/tb.s, y: ($0.y - tb.cy)/tb.s) }
        func solve(_ weights: [Double]) -> [Double]? {
            // Normal equations for h11…h32 (h33 = 1), augmented, then Gauss–Jordan with pivoting.
            var m = [Double](repeating: 0, count: 8*9)
            for ((p, q), w) in zip(zip(na, nb), weights) where w > 0 {
                for r in [[p.x, p.y, 1, 0, 0, 0, -p.x*q.x, -p.y*q.x, q.x], [0, 0, 0, p.x, p.y, 1, -p.x*q.y, -p.y*q.y, q.y]] {
                    for i in 0..<8 where r[i] != 0 {
                        let factor = w*r[i]
                        for j in 0..<9 { m[i*9+j] += factor*r[j] }
                    }
                }
            }
            for c in 0..<8 {
                guard let pivot = (c..<8).max(by: { abs(m[$0*9+c]) < abs(m[$1*9+c]) }), abs(m[pivot*9+c]) > 1e-12 else { return nil }
                if pivot != c { for j in 0..<9 { m.swapAt(c*9+j, pivot*9+j) } }
                for r in 0..<8 where r != c {
                    let f = m[r*9+c]/m[c*9+c]
                    for j in c..<9 { m[r*9+j] -= f*m[c*9+j] }
                }
            }
            return (0..<8).map { m[$0*9+8]/m[$0*9+$0] }
        }
        func apply(_ h: [Double], _ p: FacePoint) -> FacePoint {
            let w = h[6]*p.x + h[7]*p.y + 1
            return .init(x: (h[0]*p.x + h[1]*p.y + h[2])/w, y: (h[3]*p.x + h[4]*p.y + h[5])/w)
        }
        guard var h = solve(Array(repeating: 1, count: na.count)) else { return nil }
        for _ in 0..<2 {
            let residuals = zip(na, nb).map { hypot(apply(h, $0).x - $1.x, apply(h, $0).y - $1.y) }
            let cutoff = 4.685*1.4826*max(median(residuals), 1e-4)
            var weights = residuals.map { r -> Double in let u = r/cutoff; return u >= 1 ? 0 : pow(1 - u*u, 2) }
            if weights.filter({ $0 > 0 }).count < 6 { weights = Array(repeating: 1, count: na.count) }
            guard let refined = solve(weights) else { break }
            h = refined
        }
        return { [h] p in
            let q = apply(h, FacePoint(x: (p.x - ta.cx)/ta.s, y: (p.y - ta.cy)/ta.s))
            return FacePoint(x: q.x*tb.s + tb.cx, y: q.y*tb.s + tb.cy)
        }
    }

    /// Intersection over the smaller box's area: 1 when one box lies inside the other, 0 when apart.
    static func overlap(_ a: CGRect, _ b: CGRect) -> Double {
        let i = a.intersection(b), smaller = min(a.width*a.height, b.width*b.height)
        return i.isNull || smaller <= 0 ? 0 : Double(i.width*i.height/smaller)
    }

    static func median(_ v: [Double]) -> Double {
        guard !v.isEmpty else { return 0 }
        let s = v.sorted(), n = s.count
        return n % 2 == 1 ? s[n/2] : (s[n/2 - 1] + s[n/2])/2
    }

    struct Aligned { var tensor: [Float]; var meanLuma: Double; var lumaSD: Double; var outside: Double }

    /// Bilinear 112×112 planar RGB crop in [−1, 1] from a BGRA buffer; pixels outside the frame are 0.
    static func crop(bgra: UnsafeRawBufferPointer, width: Int, height: Int, rowBytes: Int, transform t: Similarity) -> Aligned {
        let side = 112, plane = side*side
        var tensor = [Float](repeating: 0, count: plane*3)
        var luma = 0.0, squared = 0.0, inside = 0, outside = 0
        for row in 0..<side {
            for column in 0..<side {
                let p = t.inverse(.init(x: Double(column), y: Double(row)))
                guard p.x >= 0, p.y >= 0, p.x < Double(width - 1), p.y < Double(height - 1) else { outside += 1; continue }
                let x = Int(p.x), y = Int(p.y), fx = p.x - Double(x), fy = p.y - Double(y)
                func at(_ px: Int, _ py: Int, _ offset: Int) -> Double { Double(bgra[py*rowBytes + px*4 + offset]) }
                func sample(_ offset: Int) -> Double {
                    (at(x, y, offset)*(1 - fx) + at(x + 1, y, offset)*fx)*(1 - fy)
                        + (at(x, y + 1, offset)*(1 - fx) + at(x + 1, y + 1, offset)*fx)*fy
                }
                let r = sample(2), g = sample(1), b = sample(0) // BGRA
                let index = row*side + column
                tensor[index] = Float(r/127.5 - 1)
                tensor[plane + index] = Float(g/127.5 - 1)
                tensor[2*plane + index] = Float(b/127.5 - 1)
                let l = 0.2126*r + 0.7152*g + 0.0722*b
                luma += l; squared += l*l; inside += 1
            }
        }
        let mean = inside > 0 ? luma/Double(inside) : 0
        let sd = inside > 0 ? sqrt(max(0, squared/Double(inside) - mean*mean)) : 0
        return .init(tensor: tensor, meanLuma: mean, lumaSD: sd, outside: Double(outside)/Double(plane))
    }
}

// MARK: - Face ID-style enrollment

/// Three straight samples set the neutral head position; then the person turns their head around a
/// circle. Each frame at a turned pose greens the ring ticks around its direction, and the first
/// sample in each of eight directions joins the RAM gallery.
struct Enrollment: Sendable {
    static let ticks = 60, sectors = 8, centerNeeded = 3
    static let sameFaceCenter: Float = 0.6, sameFaceOther: Float = 0.35
    /// Head-turn magnitude (1 = fully turned) needed to green ticks, and to keep a sample.
    static let coverTurn = 0.8, sampleTurn = 1.0, straightTurn = 0.45, completeCoverage = 0.85
    enum Step: Equatable, Sendable { case accepted, covered, lookStraight, turnMore, differentFace }

    private(set) var center: [[Float]] = []
    private(set) var sectorSamples = [[Float]?](repeating: nil, count: sectors)
    private(set) var covered = [Bool](repeating: false, count: ticks)
    private var poses: [Double] = []
    private(set) var baseline: Double?

    var centerDone: Bool { center.count >= Self.centerNeeded }
    var coverage: Double { Double(covered.filter { $0 }.count)/Double(Self.ticks) }
    var missingSectors: Int { sectorSamples.filter { $0 == nil }.count }
    var complete: Bool { centerDone && missingSectors == 0 && coverage >= Self.completeCoverage }
    var gallery: [[Float]] { center + sectorSamples.compactMap { $0 } }
    func completedGallery(reason: String) -> [[Float]]? {
        reason == "enrollment_complete" && complete ? gallery : nil
    }

    /// Screen direction in the mirrored preview: x > 0 = the person's right, y > 0 = up.
    func marker(h: Double, v: Double) -> (x: Double, y: Double) { (-h, -(v - (baseline ?? v))) }

    /// Normalized turn (1 ≈ 20° sideways or a comfortable nod) and its angle, counter-clockwise from right.
    func direction(h: Double, v: Double) -> (turn: Double, angle: Double) {
        let m = marker(h: h, v: v)
        let x = m.x/0.20, y = m.y/(m.y >= 0 ? 0.08 : 0.10)
        let angle = atan2(y, x)
        return (hypot(x, y), angle < 0 ? angle + 2*Double.pi : angle)
    }

    static func tick(_ angle: Double) -> Int { Int(angle/(2*Double.pi)*Double(ticks)) % ticks }
    static func sector(_ angle: Double) -> Int {
        Int((angle + Double.pi/Double(sectors))/(2*Double.pi/Double(sectors))) % sectors
    }

    mutating func add(_ vector: [Float], h: Double, v: Double) -> Step {
        let d = direction(h: h, v: v)
        if !centerDone {
            guard abs(marker(h: h, v: v).x)/0.20 < Self.straightTurn else { return .lookStraight }
            if let first = center.first, FaceMath.cosine(first, vector) < Self.sameFaceCenter { return .differentFace }
            center.append(vector); poses.append(v)
            if centerDone { baseline = poses.reduce(0, +)/Double(poses.count) }
            return .accepted
        }
        guard d.turn >= Self.coverTurn else { return .turnMore }
        guard let reference = FaceMath.normalized(Enrollment.sum(center)),
              FaceMath.cosine(reference, vector) >= Self.sameFaceOther else { return .differentFace }
        let t = Self.tick(d.angle)
        for k in -1...1 { covered[(t + k + Self.ticks) % Self.ticks] = true }
        let s = Self.sector(d.angle)
        guard d.turn >= Self.sampleTurn, sectorSamples[s] == nil else { return .covered }
        sectorSamples[s] = vector
        return .accepted
    }

    static func sum(_ vectors: [[Float]]) -> [Float] {
        guard let first = vectors.first else { return [] }
        var sum = [Float](repeating: 0, count: first.count)
        for v in vectors { for i in sum.indices { sum[i] += v[i] } }
        return sum
    }
}

// MARK: - Comparison decision

enum Decision: String, Sendable { case match, nomatch, unavailable }

/// Landmarks for the flat-vs-3D test, in image pixels and Vision's fixed order: `fit` lies on one
/// shallow surface (eyes first, then brows and outer lips), `probe` sticks out of it (nose, nose crest, median line).
struct FaceShape: Sendable {
    var fit: [FacePoint], probe: [FacePoint], eyeCount: Int, eyeDistance: Double
    var yaw: Double?   // Vision's own estimate, radians, when it reports one
}

/// Liveness, fed only with frames of the matched face: a blink, or a head turn that proves depth.
/// The depth test (thresholds are first estimates): over the last frames, a homography fitted to eyes, brows and
/// lips must leave the nose well
/// off the plane, compared with the eyes' own misfit (jitter), in one consistent direction; and the nose offset must
/// track Vision's yaw. A photo or screen, however it is tilted, stays on its plane. A video of a real turn still passes.
struct Liveness: Sendable {
    /// A blink: eye openness drops below 65 % of the open reference, then recovers above 85 %.
    static let closedRatio = 0.65, reopenRatio = 0.85
    /// Enough rotation to tell flat from 3D: 12° of Vision yaw, or 0.10 eye distances of nose turn without yaw.
    static let minimumYaw = 12*Double.pi/180, headRange = 0.10
    static let window = 30, framesNeeded = 2, depthLevel = 0.25, poseCorrelation = 0.6
    static let excessFloor = 1.15, excessCeiling = 2.0, coherenceFloor = 0.35, motionGate = 0.008, noiseFloor = 0.002
    private(set) var openReference = 0.0, closedSeen = false, blink = false
    /// Latest depth score (0…1) and turn, and how many frames each cue fired on, for Activity.
    private(set) var depth = 0.0, turn = 0.0, depthFrames = 0, poseFrames = 0, yawSeen = false
    private var recent: [(h: Double, shape: FaceShape)] = []

    mutating func add(eye: Double?, h: Double, shape: FaceShape? = nil) {
        if let shape { addDepth(h: h, shape: shape) }
        guard let eye, eye.isFinite, eye > 0 else { return }
        if openReference > 0 && eye < openReference*Self.closedRatio { closedSeen = true }
        else if closedSeen && eye > openReference*Self.reopenRatio { blink = true }
        openReference = max(openReference, eye)
    }
    var headTurned: Bool { depthFrames >= Self.framesNeeded && (!yawSeen || poseFrames >= Self.framesNeeded) }
    var live: Bool { blink || headTurned }
    var summary: String {
        String(format: "depth=%.2f depth_frames=%d pose_frames=%d turn=%.2f%@", depth, depthFrames, poseFrames,
               yawSeen ? turn*180/Double.pi : turn, yawSeen ? "deg" : "h")
    }

    private mutating func addDepth(h: Double, shape: FaceShape) {
        if recent.count == Self.window { recent.removeFirst() }
        recent.append((h, shape))
        let posed = recent.compactMap { r in r.shape.yaw.map { (h: r.h, yaw: $0) } }
        yawSeen = yawSeen || posed.count >= 3
        let hs = recent.map(\.h)
        if posed.count >= 3 { turn = posed.map(\.yaw).max()! - posed.map(\.yaw).min()! } else { turn = hs.max()! - hs.min()! }
        guard turn >= (posed.count >= 3 ? Self.minimumYaw : Self.headRange), recent.count >= 3 else { return }
        if let score = Self.depthScore(recent.map(\.shape)) {
            depth = score
            if score >= Self.depthLevel { depthFrames += 1 }
        }
        // Nose offset against tan(yaw); either sign, since only a flat face stays uncorrelated.
        if posed.count >= 4, let r = Self.correlation(posed.map(\.h), posed.map { tan($0.yaw) }), abs(r) >= Self.poseCorrelation {
            poseFrames += 1
        }
    }

    /// 0…1, higher is more like a real face; nil when too few frame pairs moved enough to judge.
    static func depthScore(_ shapes: [FaceShape]) -> Double? {
        let n = shapes.count
        var pairs = (0..<(n - 1)).map { ($0, $0 + 1, 1.0) }
        let half = max(n/2, 2)
        if n > 4 { pairs += (0..<(n - half)).map { ($0, $0 + half, 2.0) } }
        if n > 2 { pairs.append((0, n - 1, 3)) }
        var excess: [(Double, Double)] = [], coherence: [(Double, Double)] = []
        for (i, j, weight) in pairs {
            let a = shapes[i], b = shapes[j]
            guard a.fit.count >= 6, a.fit.count == b.fit.count, a.probe.count == b.probe.count,
                  a.probe.count >= 2, b.eyeDistance > 0 else { continue }
            let iod = b.eyeDistance
            let motion = zip(a.fit, b.fit).reduce(0.0) { $0 + hypot($1.1.x - $1.0.x, $1.1.y - $1.0.y) }/(Double(a.fit.count)*iod)
            guard motion >= motionGate, let map = FaceMath.homography(a.fit, b.fit) else { continue }
            let noise = FaceMath.median(zip(a.fit.prefix(b.eyeCount), b.fit.prefix(b.eyeCount))
                .map { hypot($1.x - map($0).x, $1.y - map($0).y)/iod })
            let vectors = zip(a.probe, b.probe).map { (($1.x - map($0).x)/iod, ($1.y - map($0).y)/iod) }
            let magnitudes = vectors.map { hypot($0.0, $0.1) }, mean = magnitudes.reduce(0, +)/Double(magnitudes.count)
            excess.append((FaceMath.median(magnitudes)/max(noise, noiseFloor), weight))
            coherence.append((mean > 1e-8 ? hypot(vectors.map(\.0).reduce(0, +), vectors.map(\.1).reduce(0, +))/Double(vectors.count)/mean : 0, weight))
        }
        guard excess.count >= 2 else { return nil }
        func weightedMedian(_ v: [(Double, Double)]) -> Double {
            let sorted = v.sorted { $0.0 < $1.0 }, total = sorted.map(\.1).reduce(0, +)
            var sum = 0.0
            for (value, weight) in sorted { sum += weight; if sum >= total/2 { return value } }
            return sorted.last!.0
        }
        let coherent = min(max((weightedMedian(coherence) - coherenceFloor)/(1 - coherenceFloor), 0), 1)
        let excessScore = min(max((weightedMedian(excess) - excessFloor)/(excessCeiling - excessFloor), 0), 1)
        return excessScore*(0.35 + 0.65*coherent)
    }

    static func correlation(_ x: [Double], _ y: [Double]) -> Double? {
        let n = Double(x.count), mx = x.reduce(0, +)/n, my = y.reduce(0, +)/n
        var c = 0.0, vx = 0.0, vy = 0.0
        for (a, b) in zip(x, y) { c += (a - mx)*(b - my); vx += (a - mx)*(a - mx); vy += (b - my)*(b - my) }
        return vx > 0 && vy > 0 ? c/(vx*vy).squareRoot() : nil
    }
}

/// Deny-only evidence of a photo or video held up to the camera: either cue on 3 frames of a scan fails it.
/// Its absence proves nothing. Thresholds are first estimates.
struct SpoofCues: Sendable {
    static let framesNeeded = 3
    /// Clipped near-white pixels (all channels ≥ 235, within 10 of each other) as a share of the sampled face,
    /// and the share of them in one clump: glass glare is one sheet, skin shine is small scattered spots.
    static let glareShare = 0.03, glareClump = 0.5
    private(set) var glareFrames = 0, deviceFrames = 0, moireValues: [Double] = []
    private(set) var cleanFrames = 0
    /// `moire` is logged only (2026-12-11), until real faces and real screens set a threshold.
    mutating func add(glare: Bool, moire: Double? = nil, device: Bool) {
        cleanFrames = glare || device ? 0 : cleanFrames + 1
        if glare { glareFrames += 1 }
        if let moire { moireValues.append(moire) }
        if device { deviceFrames += 1 }
    }
    var denied: String? {
        deviceFrames >= Self.framesNeeded ? "device" : glareFrames >= Self.framesNeeded ? "glare" : nil
    }
    /// Median and largest moiré peak of the scan, for Activity.
    var summary: String {
        moireValues.isEmpty ? "" : String(format: "moire=%.1f/%.1f", FaceMath.median(moireValues), moireValues.max() ?? 0)
    }

    // The window and bin membership depend only on the fixed 64×64 sampling grid.
    private static let hann = (0..<64).map { Float(0.5 - 0.5*cos(2*Double.pi*Double($0)/63)) }
    private static let rings: [[Int]] = {
        var bins = [[Int]](repeating: [], count: 32)
        for v in 0..<64 {
            for u in 0..<64 {
                let x = min(u, 64-u), y = min(v, 64-v)
                let ring = Int(hypot(Double(x), Double(y)))
                if ring >= 8, ring < 32, x > 1, y > 1 { bins[ring].append(v*64+u) }
            }
        }
        return bins.filter { !$0.isEmpty }
    }()

    final class Spectrum {
        let setup = vDSP_create_fftsetup(6, FFTRadix(kFFTRadix2))
        deinit { if let setup { vDSP_destroy_fftsetup(setup) } }
    }

    /// Screen moiré (Patel, Han, Jain): a screen's pixel grid beating against the camera's puts a few sharp peaks in
    /// the spectrum of the face, where skin spreads its energy. Taken from a 64-px grey square at the face centre in
    /// camera pixels (the aligned crop is resampled, which would blur it). Returns the strongest mid/high-frequency bin
    /// over the median of its own frequency ring, so the natural fall-off of image energy does not count as a peak.
    static func moire(bgra: UnsafeRawBufferPointer, width: Int, height: Int, rowBytes: Int, face: CGRect,
                      spectrum: Spectrum = Spectrum()) -> Double {
        let n = 64, log2n: vDSP_Length = 6
        let x0 = Int(Double(face.midX)*Double(width)) - n/2, y0 = Int((1 - Double(face.midY))*Double(height)) - n/2
        guard x0 >= 0, y0 >= 0, x0 + n <= width, y0 + n <= height, (y0 + n - 1)*rowBytes + (x0 + n)*4 <= bgra.count,
              let setup = spectrum.setup else { return 0 }
        var re = [Float](repeating: 0, count: n*n), im = re
        for y in 0..<n {
            for x in 0..<n {
                let o = (y0 + y)*rowBytes + (x0 + x)*4
                re[y*n + x] = 0.114*Float(bgra[o]) + 0.587*Float(bgra[o + 1]) + 0.299*Float(bgra[o + 2])
            }
        }
        let mean = re.reduce(0, +)/Float(n*n)
        for y in 0..<n { for x in 0..<n { re[y*n + x] = (re[y*n + x] - mean)*hann[x]*hann[y] } }
        re.withUnsafeMutableBufferPointer { r in
            im.withUnsafeMutableBufferPointer { i in
                var split = DSPSplitComplex(realp: r.baseAddress!, imagp: i.baseAddress!)
                vDSP_fft2d_zip(setup, &split, 1, 0, log2n, log2n, FFTDirection(kFFTDirection_Forward))
            }
        }
        var peak = 0.0
        for ring in rings {
            let bins = ring.map { hypot(Double(re[$0]), Double(im[$0])) }
            let median = FaceMath.median(bins)
            if median > 0 { peak = max(peak, (bins.max() ?? 0)/median) }
        }
        return peak
    }

    /// Sampled rows and columns of the aligned crop: lower forehead, cheeks, nose and mouth, not the eye band.
    static let sampledRows = Array(16..<38) + Array(64..<100), sampledColumns = 16..<96

    /// Screen glare on the aligned 112×112 crop (planar RGB in [−1, 1]). Samples the lower forehead and the
    /// cheeks, nose and mouth, skipping the eye band, where glasses reflect the Mac's own screen.
    static func glare(_ tensor: [Float]) -> Bool {
        let side = 112, plane = side*side
        guard tensor.count == 3*plane else { return false }
        let rows = sampledRows, columns = sampledColumns
        var mask = [Bool](repeating: false, count: plane), count = 0
        for row in rows {
            for column in columns {
                let i = row*side + column
                let r = tensor[i], g = tensor[plane + i], b = tensor[2*plane + i]
                let low = (Double(min(r, g, b)) + 1)*127.5, high = (Double(max(r, g, b)) + 1)*127.5
                if low >= 235, high - low <= 10 { mask[i] = true; count += 1 }
            }
        }
        guard Double(count) >= glareShare*Double(rows.count*columns.count) else { return false }
        // Largest 4-connected clump.
        var seen = mask.map { !$0 }, largest = 0
        for start in mask.indices where !seen[start] {
            var stack = [start], size = 0
            seen[start] = true
            while let i = stack.popLast() {
                size += 1
                let r = i/side, c = i%side
                for (dr, dc) in [(0, 1), (0, -1), (1, 0), (-1, 0)] {
                    let nr = r + dr, nc = c + dc
                    guard nr >= 0, nr < side, nc >= 0, nc < side, !seen[nr*side + nc] else { continue }
                    seen[nr*side + nc] = true; stack.append(nr*side + nc)
                }
            }
            largest = max(largest, size)
        }
        return Double(largest) >= glareClump*Double(count)
    }

    /// A device-shaped rectangle (normalized, like the face box) that holds the face and is at most 8 times its
    /// area: a phone or tablet held up, not a doorway or window behind the person.
    static func device(face: CGRect, rectangles: [CGRect]) -> Bool {
        let faceArea = face.width*face.height
        guard faceArea > 0 else { return false }
        return rectangles.contains { r in
            let inside = r.intersection(face), area = r.width*r.height
            return !inside.isNull && inside.width*inside.height >= 0.9*faceArea && area >= 1.5*faceArea && area <= 8*faceArea
        }
    }
}

struct MatchPolicy: Sendable {
    static let threshold: Float = 0.45, framesNeeded = 3, framesForNoMatch = 5
    private(set) var hits = 0, scored = 0
    private(set) var best: Float?
    var liveness = Liveness()
    var spoof = SpoofCues()

    /// Count all hits for diagnostics, but require a continuous run of clean matches to accept.
    private(set) var streak = 0
    mutating func add(_ score: Float) -> Bool {
        scored += 1
        best = max(best ?? score, score)
        if score >= Self.threshold { hits += 1 }
        if score >= Self.threshold && spoof.cleanFrames > 0 { streak += 1 } else { resetFace() }
        return matched
    }
    // A new face cannot inherit the previous face's evidence. Keep scan-wide screen denials.
    mutating func resetFace() {
        streak = 0; liveness = Liveness()
    }
    var matched: Bool { streak >= Self.framesNeeded }
    var accepted: Bool { matched && liveness.live && spoof.denied == nil && spoof.cleanFrames >= Self.framesNeeded }
    func decision(cancelled: Bool) -> Decision {
        if spoof.denied != nil { return .nomatch }
        if !cancelled && accepted { return .match }
        return !cancelled && scored >= Self.framesForNoMatch ? .nomatch : .unavailable
    }
}

// MARK: - Camera + model

struct FaceBox: Sendable, Equatable {
    var rect: CGRect // normalized, top-left origin, unmirrored camera coordinates
    var matched: Bool
}

struct FrameReport: Sendable {
    var message: String
    var imageSize = CGSize(width: 16, height: 9)
    var boxes: [FaceBox] = []
    var marker: CGPoint?            // normalized head direction (turn 1 = edge), enrollment only
    var covered: [Bool] = []        // ring ticks, enrollment only
    var centerCount = 0
    var score: Float?
}

enum CameraMode: Sendable { case enroll, compare([[Float]]) }

// Keep per-frame preview work off the Lock Screen. Publish only stable changes of guidance.
struct ScanGuidance {
    enum Hint: Sendable { case scanning, center, lighting, closer, blink }
    /// A natural blink or turn often completes liveness just after the match, so ask for one only after this long.
    /// The request still comes at least `blinkReserve` before the scan deadline (time to notice, react within about
    /// 1.4 s and be sampled a frame later), and at once when the match comes later. Guidance only: acceptance never
    /// waits for it.
    static let blinkGrace: UInt64 = 800_000_000, blinkReserve: UInt64 = 2_000_000_000
    /// Scan deadline on the same clock as `now` (CLOCK_UPTIME_RAW nanoseconds); 0 (unknown) means no grace.
    var deadline: UInt64 = 0
    private var pending = Hint.scanning, shown = Hint.scanning, count = 0
    // Set once per scan, so a face reset cannot restart the grace and postpone the request indefinitely.
    private var blinkDue: UInt64?

    /// Whether the blink request is the published hint (Test Recognition shows the same decision).
    var askingForBlink: Bool { shown == .blink }

    /// `now` is CLOCK_UPTIME_RAW nanoseconds.
    mutating func change(to requested: Hint, at now: UInt64) -> Hint? {
        var hint = requested
        if hint == .blink {
            let latest = deadline > Self.blinkReserve ? deadline - Self.blinkReserve : 0
            let due = blinkDue ?? min(now &+ Self.blinkGrace, max(now, latest))
            blinkDue = due
            if now < due { hint = .scanning }
        }
        if pending != hint { pending = hint; count = 0 }
        count += 1
        // A match replaces a stale hint at once, with "Scanning" during the grace, as the blink request did before.
        guard hint != shown, requested == .blink || count >= 4 else { return nil }
        shown = hint
        return hint
    }
}

struct CameraTiming: Sendable {
    let start: UInt64
    private var cameraMS: UInt64?, frameMS: UInt64?, hitMS: UInt64?, stopMS: UInt64?

    init(start: UInt64) { self.start = start }

    mutating func cameraReady(at now: UInt64) { cameraMS = elapsed(to: now) }
    mutating func frame(at now: UInt64) { frameMS = frameMS ?? elapsed(to: now) }
    mutating func hit(at now: UInt64) { hitMS = hitMS ?? elapsed(to: now) }
    mutating func stopped(from begin: UInt64, to now: UInt64) { stopMS = (now - begin)/1_000_000 }
    private func elapsed(to now: UInt64) -> UInt64 { (now - start)/1_000_000 }

    var summary: String {
        func value(_ ms: UInt64?) -> String { ms.map { String($0) } ?? "-" }
        return "camera_ms=\(value(cameraMS)) first_frame_ms=\(value(frameMS)) first_hit_ms=\(value(hitMS)) stop_ms=\(value(stopMS))"
    }
}

struct CameraOutcome: Sendable {
    var reason: String
    var timing = CameraTiming(start: 0)
    var gallery: [[Float]]?
    var coverage = 0.0, missingSectors = Enrollment.sectors
    var decision: Decision = .unavailable
    var best: Float?
    var hits = 0, scored = 0, blink = false, headTurned = false, depth = ""
    var denied: String?
    var rejected: [String: Int] = [:]
}

final class SessionBox: @unchecked Sendable { let session: AVCaptureSession; init(_ s: AVCaptureSession) { session = s } }

final class FaceModel {
    private let model: MLModel
    init(url: URL) throws {
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuAndNeuralEngine // FP32 matched the PyTorch reference, p50 1.8 ms
        model = try MLModel(contentsOf: url, configuration: configuration)
        guard model.modelDescription.inputDescriptionsByName["input"]?.multiArrayConstraint?.shape.map(\.intValue) == [1, 3, 112, 112],
              model.modelDescription.outputDescriptionsByName["embedding"]?.multiArrayConstraint?.shape.map(\.intValue) == [1, 512]
        else { throw CocoaError(.fileReadCorruptFile) }
    }
    func embed(_ tensor: [Float]) throws -> [Float]? {
        guard tensor.count == 3*112*112 else { return nil }
        let array = try MLMultiArray(shape: [1, 3, 112, 112], dataType: .float32)
        let pointer = array.dataPointer.bindMemory(to: Float.self, capacity: tensor.count)
        tensor.withUnsafeBufferPointer { pointer.update(from: $0.baseAddress!, count: tensor.count) }
        let result = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: ["input": MLFeatureValue(multiArray: array)]))
        guard let out = result.featureValue(for: "embedding")?.multiArrayValue, out.count == 512 else { return nil }
        guard out.dataType == .float32, out.strides.last?.intValue == 1 else { return nil }
        let values = out.withUnsafeBytes { Array($0.bindMemory(to: Float.self).prefix(512)) }
        return values.allSatisfy(\.isFinite) ? FaceMath.normalized(values) : nil
    }
}

final class FaceCamera: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    static let minimumFacePixels = 60.0
    private let queue = DispatchQueue(label: "camface.app.frames", qos: .userInitiated)
    private let modelURL: @Sendable () -> URL?
    // Everything below is confined to `queue`.
    private var model: FaceModel?
    private var session: AVCaptureSession?
    private var mode = CameraMode.enroll
    private var active = false, token = 0, lastFrame = 0.0, imageSize = CGSize(width: 16, height: 9)
    private var timing = CameraTiming(start: 0)
    private lazy var spectrum = SpoofCues.Spectrum()
    private var guidance = ScanGuidance()
    private var hint: (@Sendable (ScanGuidance.Hint) -> Void)?
    private var enrollment = Enrollment(), policy = MatchPolicy(), rejected: [String: Int] = [:], mainFace: CGRect?
    private var report: (@Sendable (FrameReport) -> Void)?, finished: (@Sendable (CameraOutcome) -> Void)?

    init(modelURL: @escaping @Sendable () -> URL?) { self.modelURL = modelURL }

    /// The optional preview callbacks are only for testing and enrollment. `finished` is called exactly once.
    func start(_ mode: CameraMode, seconds: Double, ready: (@Sendable (SessionBox) -> Void)?,
               report: (@Sendable (FrameReport) -> Void)?, hint: (@Sendable (ScanGuidance.Hint) -> Void)?,
               finished: @escaping @Sendable (CameraOutcome) -> Void) {
        let calledAt = uptime()
        queue.async { [self] in
            guard !active else { finished(.init(reason: "busy")); return }
            timing = CameraTiming(start: calledAt)
            token += 1; active = true; self.mode = mode; self.report = report; self.finished = finished
            self.hint = hint; guidance = ScanGuidance(); lastFrame = 0
            if model == nil, let url = modelURL() { model = try? FaceModel(url: url) }
            guard model != nil else { finish("model_unavailable"); return }
            guard let device = Self.camera(),
                  let input = try? AVCaptureDeviceInput(device: device) else { finish("camera_unavailable"); return }
            let session = AVCaptureSession(), output = AVCaptureVideoDataOutput()
            session.beginConfiguration()
            // VGA keeps a laptop-distance face well above minimumFacePixels for ~1/3 of 720p's pixels.
            session.sessionPreset = [.vga640x480, .hd1280x720].first(where: session.canSetSessionPreset) ?? .high
            output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
            output.alwaysDiscardsLateVideoFrames = true
            output.setSampleBufferDelegate(self, queue: queue)
            guard session.canAddInput(input), session.canAddOutput(output) else {
                session.commitConfiguration(); finish("camera_topology_unavailable"); return
            }
            session.addInput(input); session.addOutput(output)
            session.commitConfiguration()
            session.startRunning()
            timing.cameraReady(at: uptime())
            self.session = session
            ready?(SessionBox(session))
            let current = token, end = uptime() + UInt64(seconds*1_000_000_000)
            guidance.deadline = end
            queue.asyncAfter(deadline: DispatchTime(uptimeNanoseconds: end)) { [self] in
                if active && token == current { finish("deadline") }
            }
        }
    }

    func stop(_ reason: String) { queue.async { [self] in if active { finish(reason) } } }

    private func finish(_ reason: String) {
        active = false; token += 1
        if let session {
            let stoppingAt = uptime()
            session.stopRunning()
            timing.stopped(from: stoppingAt, to: uptime())
            self.session = nil
        }
        var outcome = CameraOutcome(reason: reason, timing: timing, rejected: rejected)
        switch mode {
        case .enroll:
            outcome.coverage = enrollment.coverage; outcome.missingSectors = enrollment.missingSectors
            outcome.gallery = enrollment.completedGallery(reason: reason)
        case .compare:
            outcome.decision = policy.decision(cancelled: reason != "match" && reason != "deadline")
            outcome.best = policy.best; outcome.hits = policy.hits; outcome.scored = policy.scored
            outcome.blink = policy.liveness.blink; outcome.headTurned = policy.liveness.headTurned
            outcome.depth = [policy.liveness.summary, policy.spoof.summary].filter { !$0.isEmpty }.joined(separator: " ")
            outcome.denied = policy.spoof.denied
        }
        let callback = finished
        finished = nil; report = nil; hint = nil
        mode = .enroll; enrollment = Enrollment(); policy = MatchPolicy(); mainFace = nil; rejected = [:]
        callback?(outcome)
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        let now = ProcessInfo.processInfo.systemUptime
        guard active, now - lastFrame >= 0.05, let pixel = CMSampleBufferGetImageBuffer(sampleBuffer),
              CVPixelBufferGetPixelFormatType(pixel) == kCVPixelFormatType_32BGRA else { return }
        if lastFrame == 0 { timing.frame(at: uptime()) }
        lastFrame = now
        autoreleasepool { process(pixel) }
    }

    private struct Candidate {
        var face: VNFaceObservation; var points: [FacePoint]; var vector: [Float]; var eye: Double?; var glare = false; var moire: Double?
        var shape: FaceShape?
    }

    private func process(_ pixel: CVPixelBuffer) {
        let width = CVPixelBufferGetWidth(pixel), height = CVPixelBufferGetHeight(pixel)
        imageSize = CGSize(width: width, height: height)
        let request = VNDetectFaceLandmarksRequest()
        request.revision = VNDetectFaceLandmarksRequestRevision3
        // Phone and tablet outlines, only while comparing (first estimates).
        let rectangles = VNDetectRectanglesRequest()
        rectangles.minimumConfidence = 0.6; rectangles.minimumSize = 0.15; rectangles.maximumObservations = 3
        rectangles.minimumAspectRatio = 0.35; rectangles.maximumAspectRatio = 1; rectangles.quadratureTolerance = 30
        let comparing: Bool = { if case .compare = mode { return true } else { return false } }()
        guard (try? VNImageRequestHandler(cvPixelBuffer: pixel, orientation: .up).perform(comparing ? [request, rectangles] : [request])) != nil else {
            reject("vision_failed"); return
        }
        // The face nearest the centre first (owner choice), larger faces breaking ties.
        let faces = request.results ?? []
        guard let face = faces.min(by: { Self.key($0) < Self.key($1) }) else { reject("no_face"); return }
        guard CVPixelBufferLockBaseAddress(pixel, .readOnly) == kCVReturnSuccess else { reject("image_unavailable"); return }
        defer { CVPixelBufferUnlockBaseAddress(pixel, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixel) else { reject("image_unavailable"); return }
        let rowBytes = CVPixelBufferGetBytesPerRow(pixel)
        let buffer = UnsafeRawBufferPointer(start: base, count: rowBytes*height)
        let points: [FacePoint], aligned: FaceMath.Aligned
        switch Self.prepare(face, bgra: buffer, width: width, height: height, rowBytes: rowBytes) {
        case .success(let prepared): (points, aligned) = prepared
        case .failure(let rejection): reject(rejection.reason, boxes: faces.map { box($0, matched: false) }); return
        }
        guard let vector = try? model?.embed(aligned.tensor) else { reject("model"); return }
        let candidate = Candidate(face: face, points: points, vector: vector,
                                  eye: comparing ? Self.eyeOpenness(face, width: width, height: height) : nil,
                                  glare: comparing && SpoofCues.glare(aligned.tensor),
                                  moire: comparing ? SpoofCues.moire(bgra: buffer, width: width, height: height, rowBytes: rowBytes,
                                                                     face: face.boundingBox, spectrum: spectrum) : nil,
                                  shape: comparing ? Self.shape(face, width: width, height: height, eyes: points) : nil)
        switch mode {
        case .enroll: enroll(candidate)
        case .compare(let gallery):
            compare(candidate, gallery: gallery, all: faces, devices: (rectangles.results ?? []).map(\.boundingBox))
        }
    }

    private func enroll(_ c: Candidate) {
        let pose = FaceMath.pose(c.points)
        let step = enrollment.add(c.vector, h: pose.h, v: pose.v)
        let d = enrollment.direction(h: pose.h, v: pose.v)
        let message: String
        switch step {
        case .differentFace:
            rejected["different_face", default: 0] += 1
            message = tr("This face doesn’t look like the earlier samples. Only the person enrolling should be in the centre.")
        case _ where !enrollment.centerDone:
            message = tr("Put your face in the centre of the circle and look straight ahead.")
        default:
            message = tr("Turn your head slowly to complete the circle.")
        }
        send(.init(message: message, marker: enrollment.centerDone ? CGPoint(x: cos(d.angle)*d.turn, y: sin(d.angle)*d.turn) : nil,
                   covered: enrollment.covered, centerCount: enrollment.center.count))
        if enrollment.complete { finish("enrollment_complete") }
    }

    private func compare(_ c: Candidate, gallery: [[Float]], all: [VNFaceObservation], devices: [CGRect]) {
        let score = FaceMath.best(c.vector, gallery: gallery)
        policy.spoof.add(glare: c.glare, moire: c.moire, device: SpoofCues.device(face: c.face.boundingBox, rectangles: devices))
        if let denied = policy.spoof.denied {
            send(.init(message: tr("This looks like a photo or a screen."), boxes: all.map { box($0, matched: false) }, score: score))
            finish("spoof_\(denied)"); return
        }
        // The main face is the one nearest the centre (owner choice). When it jumps to another face (the owner and a
        // phone, or two photos), liveness starts over: landmarks of two faces differ like depth (2026-12-09, owner +
        // phone passed the head turn in 5 frames).
        if let last = mainFace, FaceMath.overlap(last, c.face.boundingBox) < 0.5 {
            policy.resetFace(); rejected["face_switch", default: 0] += 1
        }
        mainFace = c.face.boundingBox
        _ = policy.add(score)
        if score >= MatchPolicy.threshold, policy.hits == 1 { timing.hit(at: uptime()) }
        if policy.streak > 0 {
            policy.liveness.add(eye: c.eye, h: FaceMath.pose(c.points).h, shape: c.shape)
        }
        if !policy.accepted { guide(policy.matched ? .blink : .scanning) }
        if report != nil {
            let message = !policy.matched ? (score >= MatchPolicy.threshold ? trf("Match (%lld/%lld frames).", policy.streak, MatchPolicy.framesNeeded) : tr("No match yet."))
                : policy.liveness.live ? tr("Match, and signs of a live person.")
                : guidance.askingForBlink ? tr("Matched. Blink or turn your head a little.")
                : tr("Scanning")
            let id = ObjectIdentifier(c.face)
            send(.init(message: message, boxes: all.map { box($0, matched: ObjectIdentifier($0) == id && score >= MatchPolicy.threshold) }, score: score))
        }
        if policy.accepted { finish("match") }
    }

    /// Mean eye height / width over both eyes (top-left pixels); drops sharply during a blink.
    static func eyeOpenness(_ face: VNFaceObservation, width: Int, height: Int) -> Double? {
        guard let l = face.landmarks, let left = l.leftEye, let right = l.rightEye,
              left.pointCount >= 6, right.pointCount >= 6 else { return nil }
        let size = CGSize(width: width, height: height)
        func ratio(_ r: VNFaceLandmarkRegion2D) -> Double? {
            let p = r.pointsInImage(imageSize: size)
            let xs = p.map(\.x), ys = p.map(\.y)
            guard let x0 = xs.min(), let x1 = xs.max(), let y0 = ys.min(), let y1 = ys.max(), x1 - x0 > 1 else { return nil }
            return Double((y1 - y0)/(x1 - x0))
        }
        guard let a = ratio(left), let b = ratio(right) else { return nil }
        return (a + b)/2
    }

    private func send(_ makeReport: @autoclosure () -> FrameReport) {
        guard let report else { return }
        var frame = makeReport(); frame.imageSize = imageSize; report(frame)
    }

    private func guide(_ next: ScanGuidance.Hint) {
        // Also runs without a HUD callback, so Test Recognition's message follows the same decision.
        if let change = guidance.change(to: next, at: uptime()), let hint { hint(change) }
    }

    private func reject(_ reason: String, boxes: @autoclosure () -> [FaceBox] = []) {
        rejected[reason, default: 0] += 1
        policy.resetFace(); mainFace = nil
        switch reason {
        case "lighting": guide(.lighting)
        case "too_small": guide(.closer)
        case "no_face", "landmarks", "out_of_frame": guide(.center)
        default: guide(.scanning)
        }
        let enrolling: Bool = { if case .enroll = mode { return true } else { return false } }()
        send(.init(message: Self.hint(reason), boxes: boxes(),
                   covered: enrolling ? enrollment.covered : [], centerCount: enrollment.center.count))
    }

    struct Rejection: Error { var reason: String }

    /// One face through the steps every scan shares: size, landmarks, alignment, framing and light. The LFW bench
    /// (Bench.swift) calls this too, so it measures the same pipeline.
    static func prepare(_ face: VNFaceObservation, bgra: UnsafeRawBufferPointer, width: Int, height: Int, rowBytes: Int)
        -> Result<(points: [FacePoint], aligned: FaceMath.Aligned), Rejection> {
        guard face.boundingBox.width*Double(width) >= minimumFacePixels else { return .failure(.init(reason: "too_small")) }
        guard let points = Self.points(face, width: width, height: height),
              let transform = FaceMath.fit(points) else { return .failure(.init(reason: "landmarks")) }
        let aligned = FaceMath.crop(bgra: bgra, width: width, height: height, rowBytes: rowBytes, transform: transform)
        guard aligned.outside <= 0.3 else { return .failure(.init(reason: "out_of_frame")) }
        guard (30...230).contains(aligned.meanLuma), aligned.lumaSD >= 8 else { return .failure(.init(reason: "lighting")) }
        return .success((points, aligned))
    }

    /// The face nearest the centre first (owner choice), larger faces breaking ties.
    static func key(_ face: VNFaceObservation) -> Double {
        let b = face.boundingBox
        return hypot(b.midX - 0.5, b.midY - 0.5) - 0.25*b.width
    }

    private func box(_ face: VNFaceObservation, matched: Bool) -> FaceBox {
        let b = face.boundingBox
        return .init(rect: CGRect(x: b.minX, y: 1 - b.maxY, width: b.width, height: b.height), matched: matched)
    }

    static func hint(_ reason: String) -> String {
        switch reason {
        case "no_face": tr("No face seen. Look at the camera.")
        case "too_small": tr("The face is too small. Come closer to the camera.")
        case "landmarks": tr("Eyes, nose and mouth aren’t clear yet.")
        case "out_of_frame": tr("Move your face to the centre of the frame.")
        case "lighting": tr("It needs more even light.")
        default: tr("This frame can’t be used yet.")
        }
    }

    /// The Mac's own camera; without one (Mac mini, lid closed), a USB camera or Continuity Camera. Never a virtual
    /// camera, which can play any video into the scan.
    static func camera() -> AVCaptureDevice? {
        let devices = AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInWideAngleCamera, .external], mediaType: .video,
                                                       position: .unspecified).devices
        let usb = Int32(bitPattern: 0x7573_6220) // 'usb '
        return devices.first { $0.deviceType == .builtInWideAngleCamera }
            ?? devices.first { $0.transportType == usb || $0.isContinuityCamera }
    }

    /// The flat-vs-3D landmarks (see FaceShape); `eyes` are the five alignment points.
    static func shape(_ face: VNFaceObservation, width: Int, height: Int, eyes: [FacePoint]) -> FaceShape? {
        guard let l = face.landmarks else { return nil }
        let size = CGSize(width: width, height: height)
        func pts(_ r: VNFaceLandmarkRegion2D?) -> [FacePoint] {
            r?.pointsInImage(imageSize: size).map { FacePoint(x: Double($0.x), y: Double(height) - Double($0.y)) } ?? []
        }
        let eyePoints = pts(l.leftEye) + pts(l.rightEye)
        let fit = eyePoints + pts(l.leftEyebrow) + pts(l.rightEyebrow) + pts(l.outerLips)
        let probe = pts(l.nose) + pts(l.noseCrest) + pts(l.medianLine)
        guard eyePoints.count >= 2, fit.count >= 6, probe.count >= 2 else { return nil }
        return FaceShape(fit: fit, probe: probe, eyeCount: eyePoints.count,
                         eyeDistance: hypot(eyes[1].x - eyes[0].x, eyes[1].y - eyes[0].y), yaw: face.yaw?.doubleValue)
    }

    /// Eye centres, nose tip and mouth corners in top-left pixel coordinates.
    static func points(_ face: VNFaceObservation, width: Int, height: Int) -> [FacePoint]? {
        guard let l = face.landmarks, let crest = l.noseCrest, let lips = l.outerLips,
              let leftEye = l.leftPupil ?? l.leftEye, let rightEye = l.rightPupil ?? l.rightEye,
              crest.pointCount >= 2, lips.pointCount >= 4, leftEye.pointCount >= 1, rightEye.pointCount >= 1 else { return nil }
        let size = CGSize(width: width, height: height)
        func pts(_ r: VNFaceLandmarkRegion2D) -> [FacePoint] {
            r.pointsInImage(imageSize: size).map { FacePoint(x: Double($0.x), y: Double(height) - Double($0.y)) }
        }
        func center(_ r: VNFaceLandmarkRegion2D) -> FacePoint {
            let p = pts(r); return .init(x: p.map(\.x).reduce(0, +)/Double(p.count), y: p.map(\.y).reduce(0, +)/Double(p.count))
        }
        let eyes = [center(leftEye), center(rightEye)].sorted { $0.x < $1.x }
        guard let nose = pts(crest).max(by: { $0.y < $1.y }) else { return nil }
        let mouth = pts(lips).sorted { $0.x < $1.x }
        let result = [eyes[0], eyes[1], nose, mouth[0], mouth[mouth.count - 1]]
        guard result.allSatisfy({ $0.x.isFinite && $0.y.isFinite }),
              hypot(eyes[1].x - eyes[0].x, eyes[1].y - eyes[0].y) >= 12 else { return nil }
        return result
    }
}
