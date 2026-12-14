import AVFoundation
import CryptoKit
import CoreImage

protocol PixelReference {
    var width: Int { get }
    var height: Int { get }
    func expected(_ x: Int, _ y: Int, _ frame: Int) -> UInt32
}

extension Source: PixelReference {}

struct PixelFidelity {
    private var squared: Int64 = 0
    private var worst: Double = 0
    private var peak = 0
    private var peakLocation: Message?
    private var channels: Int64 = 0
    private var varied = 0
    private var incorrect = 0
    private var edgeSquared: Int64 = 0
    private var edgeChannels: Int64 = 0

    mutating func measure<T: PixelReference>(_ buffer: CVPixelBuffer, source: T, index: Int,
                                             rendered: CVPixelBuffer? = nil) throws {
        guard CVPixelBufferGetWidth(buffer) == source.width * 8,
            CVPixelBufferGetHeight(buffer) == source.height * 8,
            CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA
        else { throw Failure.encoding }
        var sum: Int64 = 0
        var point: (x: Int, y: Int, channel: Int, expected: Int, delta: Int)?
        try withBytes(buffer, .readOnly) { base, stride in
            for y in 0..<source.height {
                let first = base.advanced(by: y * 8 * stride)
                for x in 0..<source.width {
                    let expected = source.expected(x, y, index)
                    let origin = first.load(fromByteOffset: x * 32, as: UInt32.self)
                    let edge = (x > 0 && expected != source.expected(x - 1, y, index))
                        || (y > 0 && expected != source.expected(x, y - 1, index))
                    var block = 0
                    for line in 0..<8 {
                        let row = first.advanced(by: line * stride + x * 32).assumingMemoryBound(to: UInt32.self)
                        for i in 0..<8 {
                            let pixel = row[i]
                            if pixel != origin { varied += 1 }
                            if pixel == expected { continue }
                            incorrect += 1
                            for shift in [0, 8, 16] {
                                let d = Int((pixel >> shift) & 255) - Int((expected >> shift) & 255)
                                block += d * d
                                if abs(d) > peak {
                                    peak = abs(d)
                                    point = (x*8+i, y*8+line, shift/8, Int((expected >> shift) & 255), d)
                                }
                            }
                        }
                    }
                    sum += Int64(block)
                    if edge {
                        edgeSquared += Int64(block)
                        edgeChannels += 192
                    }
                }
            }
        }
        if let point {
            peakLocation = ["frame": index, "x": point.x, "y": point.y,
                            "channel": ["B", "G", "R"][point.channel], "delta": point.delta]
            if let rendered {
                guard CVPixelBufferGetWidth(rendered) == source.width * 8,
                      CVPixelBufferGetHeight(rendered) == source.height * 8,
                      CVPixelBufferGetPixelFormatType(rendered) == kCVPixelFormatType_32BGRA else { throw Failure.encoding }
                // Attribute the peak at the same pixel and channel, never by subtracting two maxima.
                try withBytes(rendered, .readOnly) { base, stride in
                    let offset = point.y * stride + point.x * 4 + point.channel
                    let delta = Int(base.load(fromByteOffset: offset, as: UInt8.self)) - point.expected
                    peakLocation?["renderDelta"] = delta
                    peakLocation?["decodeDelta"] = point.delta - delta
                }
            }
        }
        let count = Int64(source.width * source.height * 192)
        worst = max(worst, Double(sum) / Double(count))
        squared += sum
        channels += count
    }

    // Merge raw counts so a sparse scene and a long one contribute in proportion to their samples.
    mutating func include(_ frame: PixelFidelity) {
        squared += frame.squared
        channels += frame.channels
        edgeSquared += frame.edgeSquared
        edgeChannels += frame.edgeChannels
        varied += frame.varied
        incorrect += frame.incorrect
        worst = max(worst, frame.worst)
        if frame.peak > peak {
            peak = frame.peak
            peakLocation = frame.peakLocation
        }
    }

    var report: Message {
        let mse = Double(squared) / Double(channels)
        var result: Message = ["rgbRMSE": sqrt(mse), "worstFrameRMSE": sqrt(worst),
                               "maxChannelError": peak, "differentPixels": incorrect, "nonuniformPixels": varied]
        if let peakLocation { result["peakLocation"] = peakLocation }
        if mse > 0 { result["psnrDb"] = 10 * log10(65025 / mse) }
        if edgeChannels > 0 { result["edgeRMSE"] = sqrt(Double(edgeSquared) / Double(edgeChannels)) }
        return result
    }

    // Compare one pixel per block with a separate native-size conversion.
    // measure() checks every other pixel of the block against that first one.
    private static func checkConverted(_ frame: VideoFrame, _ output: CVPixelBuffer) throws {
        let width = CVPixelBufferGetWidth(output) / 8
        let height = CVPixelBufferGetHeight(output) / 8
        let reference = try surface(width, height)
        try PixelScaler(rec709: true).draw(frame.image, using: CIContext(), into: reference)
        try withBytes(reference, .readOnly) { input, inputStride in
            try withBytes(output, .readOnly) { dest, outputStride in
                for y in 0..<height {
                    for x in 0..<width {
                        let original = input.load(fromByteOffset: y * inputStride + x * 4, as: UInt32.self)
                        let actual = dest.load(fromByteOffset: y * 8 * outputStride + x * 32, as: UInt32.self)
                        guard actual == original else {
                            throw Failure("PIXEL_MISMATCH", "Expanded pixel differs from native conversion.")
                        }
                    }
                }
            }
        }
    }

    // Out of band, so full-frame inspection never stalls the recording worker.
    static func verify(_ renderer: MovieRenderer, source: Source) throws -> Message {
        let output = try surface(source.width * 8, source.height * 8)
        var fidelity = PixelFidelity(), hash = SHA256()
        let bytes = source.width * 32
        try withBytes(output, []) { base, stride in
            guard stride > bytes else { throw Failure.encoding }
            memset(base, 0xa5, stride * source.height * 8)
        }
        for index in [0, 17] {
            let frame = try source.make(index, hash: &hash)
            try renderer.render(frame, into: output)
            try fidelity.measure(output, source: source, index: index)
            if renderer is PixelScaler && source.yuv { try checkConverted(frame, output) }
        }
        try (renderer as? AccelerateRenderer)?.requireConversions(2)
        if renderer is PixelScaler || renderer is AccelerateRenderer {
            guard fidelity.varied == 0, source.yuv || fidelity.incorrect == 0 else {
                throw Failure("PIXEL_MISMATCH", "Integer replication changed source pixels.")
            }
            try withBytes(output, .readOnly) { base, stride in
                for row in 0..<(source.height * 8) {
                    let padding = UnsafeRawBufferPointer(start: base + row * stride + bytes, count: stride - bytes)
                    guard padding.allSatisfy({ $0 == 0xa5 }) else { throw Failure.encoding }
                }
            }
        }
        return fidelity.report
    }
}
