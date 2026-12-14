import AVFoundation

// Capture Lab flashes the middle 8 × 8 pixels with a 1024 Hz pulse on one channel.
// Video is decoded first. Keep only the onset times and one pending audio burst.
struct LabSync {
    // Read the complete opaque 8 × 8 Capture Lab marker.
    // Reject ambiguous luminance, bad framing and inconsistent redundant rows.
    static func scene(_ luma: (Int, Int) -> UInt8) -> String {
        let names = ["color", "precision", "scroll", "objects", "text", "game", "stress", "sync"]
        var rows = [Int]()
        for y in 0..<8 {
            var code = 0
            for x in 0..<8 {
                let value = luma(x, y)
                if (80...175).contains(value) { return "unknown" }
                code = code * 2 + (value < 80 ? 1 : 0)
            }
            rows.append(code)
        }
        let id = (rows[1] >> 4) & 7
        let marker = 128 | (id << 4) | ((7-id) << 1)
        return rows == [150] + Array(repeating: marker, count: 6) + [105] ? names[id] : "unknown"
    }

    private var dark: Double?
    private var flashes = [Double]()
    private var pulse: Pulse?
    private var audioEnd: Double?
    private var quietSince: Double?
    private var offsets = [Double?]()
    private var next = 0

    mutating func video(_ buffer: CVPixelBuffer, at time: Double) {
        let scale = CVPixelBufferGetWidth(buffer) / 160
        guard scale > 0, CVPixelBufferGetWidth(buffer) == 160 * scale,
              CVPixelBufferGetHeight(buffer) == 144 * scale,
              CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess
        else { dark = nil; return }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { dark = nil; return }
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        // The marker and the flash are monochrome. Sample the center of each logical pixel.
        observe(at: time) { x, y in
            let offset = (y * scale + scale/2) * stride + (x * scale + scale/2) * 4
            return base.load(fromByteOffset: offset + 1, as: UInt8.self)
        }
    }

    mutating func observe(at time: Double, luma: (Int, Int) -> UInt8) {
        guard Self.scene(luma) == "sync" else { dark = nil; return }
        var sum = 0
        for y in 68..<76 {
            for x in 76..<84 { sum += Int(luma(x, y)) }
        }
        // Never use the first flash on entry, or infer an onset across a gap.
        if let dark, time - dark <= 0.025, sum > 80 * 64, flashes.count < 96 {
            flashes.append(time)
            offsets.append(nil)
        }
        dark = sum < 40 * 64 ? time : nil
    }

    private struct Pulse {
        let start: Double
        let side: Int
        var last: Double
        var positive: Bool
        var firstRise: Double?
        var lastRise = 0.0
        var cycles = 0
        var mixed = false

        var valid: Bool {
            // AAC ringing can extend the envelope. Measure frequency between rising edges.
            guard !mixed, (0.065...0.105).contains(last - start), let firstRise,
                  lastRise - firstRise >= 0.060 else { return false }
            return (1000...1050).contains(Double(cycles - 1) / (lastRise - firstRise))
        }
    }

    mutating func audio(_ pcm: [Int16], at time: Double, rate: Double) {
        guard next < flashes.count, pcm.count.isMultiple(of: 2) else { return }
        if let audioEnd, abs(time - audioEnd) > 1.5 / rate {
            pulse = nil
            quietSince = nil
        }
        audioEnd = time + Double(pcm.count / 2) / rate
        // Two milliseconds of observed quiet on each side distinguish a complete
        // pulse from a clipped one, even when the recording ends soon after it.
        let quiet = 0.002
        for i in stride(from: 0, to: pcm.count, by: 2) {
            let t = time + Double(i / 2) / rate
            let side = abs(Int(pcm[i])) > abs(Int(pcm[i+1])) ? 0 : 1
            let value = Int(pcm[i+side])
            if abs(value) <= 350 {
                quietSince = quietSince ?? t
                if let burst = pulse, t - burst.last >= quiet {
                    pulse = nil
                    if burst.valid { match(burst.start) }
                    if next == flashes.count { return }
                }
                continue
            }
            let ready = quietSince.map { t - $0 >= quiet } ?? false
            quietSince = nil
            guard pulse != nil || ready else { continue }
            var current = pulse ?? Pulse(start: t, side: side, last: t, positive: value > 0)
            if current.side != side || abs(Int(pcm[i+1-side])) > 350 { current.mixed = true }
            if value > 0 && !current.positive {
                current.firstRise = current.firstRise ?? t
                current.lastRise = t
                current.cycles += 1
            }
            current.positive = value > 0
            current.last = t
            pulse = current
        }
    }

    private mutating func match(_ start: Double) {
        while next < flashes.count && flashes[next] < start - 0.15 { next += 1 }
        if next < flashes.count && abs(start - flashes[next]) <= 0.15 {
            offsets[next] = (start - flashes[next]) * 1000
            next += 1
        }
    }

    var report: [String: Any]? {
        guard !flashes.isEmpty else { return nil }
        var result: [String: Any] = ["flashSeconds": flashes, "audioMinusVideoMs": offsets]
        let sorted = offsets.compactMap { $0 }.sorted()
        if !sorted.isEmpty {
            result["medianMs"] = (sorted[(sorted.count-1)/2] + sorted[sorted.count/2]) / 2
        }
        return result
    }
}
