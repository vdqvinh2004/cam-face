import Accelerate
import CoreGraphics
import Foundation
import ImageIO
@preconcurrency import Vision

// LFW bench: the app's own pipeline (Vision landmarks → FaceCamera.prepare → FaceLiVTv2-S) on Labeled Faces in the
// Wild (vis-www.cs.umass.edu/lfw, unaligned `lfw.tgz` and `pairs.txt`). Reports the standard 6000-pair accuracy
// (10-fold), false accepts and misses at fixed thresholds, and false accepts over every pair of different people
// (one image each), listing those at 0.30 or more (BENCH_CROSS_HIGH) to check by eye for LFW's label errors.
// One image against one image: the app compares 3 frames against an 11-sample gallery. Results: model/MODEL.md.
// Run: CamFace --bench-lfw <model.mlmodelc> <lfw image dir> <pairs.txt>
enum Bench {
    static let thresholds: [Float] = [0.30, 0.35, 0.40, 0.45, 0.50, 0.55, 0.60]

    static func lfw(model modelPath: String, images: String, pairs pairsPath: String) -> Bool {
        guard let model = try? FaceModel(url: URL(fileURLWithPath: modelPath)),
              let text = try? String(contentsOfFile: pairsPath, encoding: .utf8) else { print("BENCH_FAIL inputs"); return false }
        func path(_ name: String, _ n: String) -> String {
            "\(images)/\(name)/\(name)_\(String(repeating: "0", count: max(0, 4 - n.count)))\(n).jpg"
        }
        // pairs.txt: "10\t300", then 10 folds of 300 same-person ("name a b") and 300 different ("n1 a n2 b").
        var pairs: [(a: String, b: String, same: Bool, fold: Int)] = []
        for (i, line) in text.split(separator: "\n").dropFirst().enumerated() {
            let f = line.split(whereSeparator: { $0 == "\t" || $0 == " " }).map(String.init)
            if f.count == 3 { pairs.append((path(f[0], f[1]), path(f[0], f[2]), true, i/600)) }
            else if f.count == 4 { pairs.append((path(f[0], f[1]), path(f[2], f[3]), false, i/600)) }
        }
        guard pairs.count == 6000 else { print("BENCH_FAIL pairs=\(pairs.count)"); return false }
        let people = ((try? FileManager.default.contentsOfDirectory(atPath: images)) ?? []).sorted()
        let firsts = people.map { path($0, "1") }
        let files = Array(Set(pairs.flatMap { [$0.a, $0.b] } + firsts)).sorted()

        var vectors: [String: [Float]] = [:], rejected: [String: Int] = [:], visionMS: [Double] = [], modelMS: [Double] = []
        for (n, file) in files.enumerated() {
            if n % 2000 == 0 { print("BENCH_PROGRESS \(n)/\(files.count)") }
            switch embed(file, model: model, visionMS: &visionMS, modelMS: &modelMS) {
            case .success(let v): vectors[file] = v
            case .failure(let r): rejected[r.reason, default: 0] += 1
            }
        }

        // 6000 pairs. A pair with an unusable image counts as a miss or a correct reject, as in the app.
        let scored = pairs.map { p in (score: vectors[p.a].flatMap { a in vectors[p.b].map { FaceMath.cosine(a, $0) } }, same: p.same, fold: p.fold) }
        let genuine = scored.filter(\.same), impostor = scored.filter { !$0.same }
        print("BENCH_IMAGES embedded=\(vectors.count)/\(files.count) rejected=\(rejected.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" }.joined(separator: ","))")
        print(String(format: "BENCH_SPEED vision_p50=%.1fms model_p50=%.1fms", FaceMath.median(visionMS), FaceMath.median(modelMS)))
        print("BENCH_PAIRS genuine_unusable=\(genuine.filter { $0.score == nil }.count) impostor_unusable=\(impostor.filter { $0.score == nil }.count)")
        let impostorScores = impostor.compactMap(\.score).sorted(), genuineScores = genuine.compactMap(\.score).sorted()
        print(String(format: "BENCH_SCORES impostor_max=%.3f impostor_p99.9=%.3f genuine_min=%.3f genuine_p1=%.3f",
                     impostorScores.last ?? .nan, impostorScores[Int(Double(impostorScores.count - 1)*0.999)],
                     genuineScores.first ?? .nan, genuineScores[Int(Double(genuineScores.count - 1)*0.01)]))

        // Standard LFW accuracy: per fold, the threshold that is best on the other nine.
        var correct = 0
        for fold in 0..<10 {
            let train = scored.filter { $0.fold != fold }, test = scored.filter { $0.fold == fold }
            func accuracy(_ set: [(score: Float?, same: Bool, fold: Int)], _ t: Float) -> Int {
                set.filter { (($0.score ?? -1) >= t) == $0.same }.count
            }
            let best = stride(from: Float(0), through: 1, by: 0.005).max { accuracy(train, $0) < accuracy(train, $1) } ?? 0.45
            correct += accuracy(test, best)
        }
        print(String(format: "BENCH_LFW_ACCURACY %.2f%% (10-fold)", Double(correct)/60))

        // Every pair of different people, one image each.
        let named = firsts.compactMap { f in vectors[f].map { (name: f, vector: $0) } }
        let (cross, counts, maximum, high) = crossImpostors(named.map(\.vector))
        // The highest cross pairs, to check by eye: LFW files some photos under two names.
        for (i, j, s) in high.sorted(by: { $0.2 > $1.2 }) {
            print(String(format: "BENCH_CROSS_HIGH %.3f %@ %@", s, (named[i].name as NSString).lastPathComponent, (named[j].name as NSString).lastPathComponent))
        }
        for (i, t) in thresholds.enumerated() {
            let fa = impostor.filter { ($0.score ?? -1) >= t }.count, miss = genuine.filter { ($0.score ?? -1) < t }.count
            print(String(format: "BENCH_THRESHOLD %.2f false_accept=%d/3000 miss=%d/3000 (%.2f%%) cross_false_accept=%d/%d (%.5f%%)",
                         t, fa, miss, Double(miss)/30, counts[i], cross, 100*Double(counts[i])/Double(max(cross, 1))))
        }
        print(String(format: "BENCH_CROSS people=%d pairs=%d max=%.3f", named.count, cross, maximum))
        return true
    }

    private static func embed(_ file: String, model: FaceModel, visionMS: inout [Double], modelMS: inout [Double])
        -> Result<[Float], FaceCamera.Rejection> {
        guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: file) as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return .failure(.init(reason: "unreadable")) }
        let width = image.width, height = image.height, rowBytes = width*4
        var pixels = [UInt8](repeating: 0, count: rowBytes*height)
        // BGRA in memory, like the camera's kCVPixelFormatType_32BGRA frames.
        let drawn = pixels.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: rowBytes,
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
            else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return .failure(.init(reason: "unreadable")) }
        let start = Date()
        let request = VNDetectFaceLandmarksRequest()
        request.revision = VNDetectFaceLandmarksRequestRevision3
        guard (try? VNImageRequestHandler(cgImage: image, orientation: .up).perform([request])) != nil,
              let face = (request.results ?? []).min(by: { FaceCamera.key($0) < FaceCamera.key($1) }) else {
            return .failure(.init(reason: "no_face"))
        }
        visionMS.append(Date().timeIntervalSince(start)*1000)
        let prepared = pixels.withUnsafeBytes { FaceCamera.prepare(face, bgra: $0, width: width, height: height, rowBytes: rowBytes) }
        switch prepared {
        case .failure(let r): return .failure(r)
        case .success(let p):
            let t = Date()
            guard let vector = (try? model.embed(p.aligned.tensor)) ?? nil else { return .failure(.init(reason: "model")) }
            modelMS.append(Date().timeIntervalSince(t)*1000)
            return .success(vector)
        }
    }

    /// Cosine of every pair (i < j) of unit vectors, by blocks of a matrix product; counts at each threshold.
    private static func crossImpostors(_ v: [[Float]]) -> (pairs: Int, counts: [Int], maximum: Float, high: [(Int, Int, Float)]) {
        let n = v.count, d = 512, block = 256
        guard n > 1 else { return (0, thresholds.map { _ in 0 }, .nan, []) }
        var transposed = [Float](repeating: 0, count: d*n)
        for (i, row) in v.enumerated() { for k in 0..<d { transposed[k*n + i] = row[k] } }
        var counts = thresholds.map { _ in 0 }, maximum = -Float.infinity, high: [(Int, Int, Float)] = []
        for start in stride(from: 0, to: n, by: block) {
            let rows = min(block, n - start)
            let a = Array(v[start..<(start + rows)].joined())
            var c = [Float](repeating: 0, count: rows*n)
            vDSP_mmul(a, 1, transposed, 1, &c, 1, vDSP_Length(rows), vDSP_Length(n), vDSP_Length(d))
            for r in 0..<rows {
                for j in (start + r + 1)..<n {
                    let s = c[r*n + j]
                    maximum = max(maximum, s)
                    if s >= thresholds[0] { high.append((start + r, j, s)) }
                    for (i, t) in thresholds.enumerated() where s >= t { counts[i] += 1 }
                }
            }
        }
        return (n*(n - 1)/2, counts, maximum, high)
    }
}
