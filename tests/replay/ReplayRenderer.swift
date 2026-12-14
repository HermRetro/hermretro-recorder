import AVFoundation
import CryptoKit
import VideoToolbox

// Only the offline executable accepts a trial profile. Ordinary matched replay
// passes the writer settings through unchanged.
struct ReplayProfile {
    let codec: AVVideoCodecType
    let interval: Int
    let bitrate: Int
    let hardware: Bool
    let variant: String
    var high: Bool { variant == "high" || variant == "high-nv12" }
    var nv12: Bool { variant == "nv12" || variant == "high-nv12" }

    init(codec: AVVideoCodecType, bitrate: Int) {
        self.codec = codec
        self.bitrate = bitrate
        interval = 60
        hardware = false
        variant = "default"
    }

    init(_ args: [String]) throws {
        codec = .h264
        variant = args.count == 4 ? args[3] : "default"
        guard (3...4).contains(args.count), ["default", "high", "nv12", "high-nv12"].contains(variant),
              let interval = Int(args[0]), [30, 60, 120].contains(interval),
              let bitrate = Int(args[1]), (1_000_000...8_000_000).contains(bitrate),
              ["auto", "hardware"].contains(args[2]) else { throw Failure.invalid }
        self.interval = interval
        self.bitrate = bitrate
        hardware = args[2] == "hardware"
    }

    func verify(_ settings: Message?) throws {
        let compression = settings?[AVVideoCompressionPropertiesKey] as? Message
        let spec = settings?[AVVideoEncoderSpecificationKey] as? Message
        let required = spec?[kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder as String] as? Bool
        guard settings?[AVVideoCodecKey] as? AVVideoCodecType == codec,
              compression?[AVVideoAllowFrameReorderingKey] as? Bool == false,
              compression?[AVVideoMaxKeyFrameIntervalKey] as? Int == interval,
              compression?[AVVideoAverageBitRateKey] as? Int == bitrate, (required ?? false) == hardware
        else { throw Failure("REPLAY_PROFILE", "Writer settings differ from the requested trial.") }
    }

    func apply(to settings: inout Message) throws {
        guard var compression = settings[AVVideoCompressionPropertiesKey] as? Message else { throw Failure.invalid }
        settings[AVVideoCodecKey] = codec
        compression[AVVideoMaxKeyFrameIntervalKey] = interval
        compression[AVVideoAverageBitRateKey] = bitrate
        if high { compression[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel }
        settings[AVVideoCompressionPropertiesKey] = compression
        if hardware {
            settings[AVVideoEncoderSpecificationKey] = [
                kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder as String: true
            ]
        }
    }
}

// The writer owns each surface after append. Keep only a digest of sampled
// active rows so the later pixel inspection can prove it reproduced that input.
final class ReplayRenderer: MovieRenderer {
    let base: MovieRenderer
    let profile: ReplayProfile?
    let indices: Set<Int>
    let boundaries: Set<Int>
    let conversion: NV12Trial?
    var rec709: Bool { base.rec709 }
    private var index = 0
    private(set) var digests = [Int: SHA256.Digest]()

    init(_ base: MovieRenderer, _ profile: ReplayProfile?, _ indices: Set<Int>, count: Int) throws {
        conversion = profile?.nv12 == true ? try NV12Trial() : nil
        // Include adjacent pictures at the extra sync positions of 60 vs 120.
        boundaries = profile == nil ? [] : Set(stride(from: 60, to: count, by: 120)
            .flatMap { [$0-1, $0, $0+1] }.filter { $0 < count })
        self.base = base
        self.profile = profile
        self.indices = indices
    }

    static func digest(_ buffer: CVPixelBuffer) throws -> SHA256.Digest {
        var hash = SHA256()
        let bytes = CVPixelBufferGetWidth(buffer) * 4
        try withBytes(buffer, .readOnly) { base, stride in
            for y in 0..<CVPixelBufferGetHeight(buffer) {
                hash.update(bufferPointer: UnsafeRawBufferPointer(start: base + stride * y, count: bytes))
            }
        }
        return hash.finalize()
    }

    func render(_ frame: VideoFrame, into output: CVPixelBuffer) throws {
        let rgb = conversion?.rgb ?? output
        let sample = indices.contains(index) || boundaries.contains(index)
        try base.render(frame, into: rgb)
        if sample { digests[index] = try Self.digest(rgb) }
        try conversion?.write(output, verify: sample)
        index += 1
    }
}
