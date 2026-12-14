import AVFoundation
import CoreImage

// Only the recording worker writes samples. Both tracks share the video
// origin on the capture session clock, even if their callbacks arrive apart.
final class Movie {
    let url: URL
    private let writer: AVAssetWriter
    private let video: AVAssetWriterInput
    private let pixels: AVAssetWriterInputPixelBufferAdaptor
    private let audio: AVAssetWriterInput?
    private let sound: AudioFormat?
    private let size: CGSize
    private let renderer: MovieRenderer
    private var origin: CMTime?
    private var discontinuous = false
    private var firstVideo: CMTime?
    private var lastVideo: CMTime?
    private var lastAudio: CMTime?
    private var firstAudio: CMTime?
    private var audioEnd: CMTime?
    private var pendingAudio: [CMSampleBuffer] = []
    private(set) var skippedAudio = 0
    private var interval = CMTime(value: 1, timescale: 60)
    private(set) var videoSamples = 0
    private(set) var audioSamples = 0
    private let duration: CMTime

    init(url: URL, width: Int, height: Int, sound: AudioFormat?, durationMs: Int,
         renderer: MovieRenderer) throws {
        self.renderer = renderer
        guard ChromaticFormat.supports(width, height) else { throw Failure.encoding }
        self.url = url
        self.sound = sound
        size = CGSize(width: width, height: height)
        duration = CMTime(value: Int64(durationMs), timescale: 1000)
        writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        // Reserve ten percent for container overhead and bitrate variation.
        let budget = Int(Double(Limits.recording) * 7200 / Double(durationMs))
        let audioRate = sound == nil ? 0 : 128000
        var settings: Message = [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width * 8, AVVideoHeightKey: height * 8,
            AVVideoCompressionPropertiesKey: [AVVideoAllowFrameReorderingKey: false,
                                             AVVideoAverageBitRateKey: min(8_000_000, budget - audioRate)] as Message,
        ]
        if renderer.rec709 {
            settings[AVVideoColorPropertiesKey] = [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ]
        }
        #if ACCELERATED_CAPTURE
        guard var compression = settings[AVVideoCompressionPropertiesKey] as? Message else { throw Failure.encoding }
        compression[AVVideoMaxKeyFrameIntervalKey] = 60
        settings[AVVideoCompressionPropertiesKey] = compression
        #endif
        var pixelFormat = kCVPixelFormatType_32BGRA
        #if OFFLINE_REPLAY
        let profile = (renderer as? ReplayRenderer)?.profile
        try profile?.apply(to: &settings)
        if profile?.nv12 == true { pixelFormat = NV12Trial.format }
        #endif
        video = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        #if OFFLINE_REPLAY
        try profile?.verify(video.outputSettings)
        video.expectsMediaDataInRealTime = false
        #else
        video.expectsMediaDataInRealTime = true
        #endif
        pixels = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: pixelFormat,
            kCVPixelBufferWidthKey as String: width * 8, kCVPixelBufferHeightKey as String: height * 8,
        ])
        guard writer.canAdd(video) else { throw Failure.encoding }
        writer.add(video)
        if let sound {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVNumberOfChannelsKey: sound.channels,
                AVSampleRateKey: sound.rate, AVEncoderBitRateKey: audioRate,
            ])
            input.expectsMediaDataInRealTime = true
            guard writer.canAdd(input) else { throw Failure.encoding }
            writer.add(input)
            audio = input
        } else { audio = nil }
        guard writer.startWriting() else { throw Failure.encoding }
    }

    #if RECORD_REPLAY
    private let archive = FrameArchive()
    #elseif OFFLINE_REPLAY
    var readyForReplay: Bool { video.isReadyForMoreMediaData }
    func whenReady(_ block: @escaping @Sendable () -> Void) {
        video.requestMediaDataWhenReady(on: DispatchQueue(label: "capture.replay"), using: block)
    }
    #endif

    #if ACCELERATED_CAPTURE
    func checkConversions() throws {
        guard let accelerated = renderer as? AccelerateRenderer else { throw Failure.encoding }
        try accelerated.requireConversions(videoSamples)
    }
    #endif

    #if SYNTHETIC_CAPTURE
    // The first video starts the session. Beyond the trim point, neither
    // track needs writer capacity and preview must keep running.
    var readyForGeneratedPair: Bool {
        origin == nil || elapsed >= duration ||
            (video.isReadyForMoreMediaData && (audio?.isReadyForMoreMediaData ?? true))
    }
    #endif

    var elapsed: CMTime {
        guard let origin, let lastVideo else { return .zero }
        return CMTimeMinimum(lastVideo - origin + interval, duration)
    }

    func append(_ frame: VideoFrame) throws -> Bool {
        guard writer.status == .writing, frame.image.extent.size == size else { throw Failure.encoding }
        let pts = frame.time
        if origin == nil {
            writer.startSession(atSourceTime: pts)
            origin = pts
            for sample in pendingAudio {
                if try !append(sample) { skippedAudio += 1 }
            }
            pendingAudio.removeAll()
        }
        guard let origin, pts - origin < duration else { return true }
        guard video.isReadyForMoreMediaData, lastVideo.map({ pts > $0 }) ?? true else { return false }
        var buffer: CVPixelBuffer?
        guard let pool = pixels.pixelBufferPool,
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess, let buffer
        else { throw Failure.encoding }
        try renderer.render(frame, into: buffer)
        if renderer.rec709 {
            CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
            CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
        }
        guard pixels.append(buffer, withPresentationTime: pts) else { throw Failure.encoding }
        if let lastVideo {
            let delta = pts - lastVideo
            if delta.seconds > 0.1 { discontinuous = true }
            interval = CMTimeMinimum(delta, CMTime(value: 1, timescale: 10))
        }
        firstVideo = firstVideo ?? pts
        lastVideo = pts
        videoSamples += 1
        #if RECORD_REPLAY
        try archive.append(frame)
        #endif
        return true
    }

    func append(_ sample: CMSampleBuffer) throws -> Bool {
        guard let audio, AudioFormat(sample) == sound, writer.status == .writing else { throw Failure.encoding }
        guard let origin else {
            if pendingAudio.count == 12 {
                pendingAudio.removeFirst()
                skippedAudio += 1
            }
            pendingAudio.append(sample)
            return true
        }
        let stamp = sample.presentationTimeStamp
        guard stamp - origin < duration else { return true }
        // Preserve the in-range part of a packet that straddles the video origin.
        let packet: CMSampleBuffer
        if stamp < origin {
            guard let sound else { throw Failure.encoding }
            let offset = ceil((origin - stamp).seconds * sound.rate)
            guard offset < Double(sample.numSamples) else { return true }
            let start = Int(offset)
            let range = CFRange(location: start, length: sample.numSamples - start)
            var trimmed: CMSampleBuffer?
            guard CMSampleBufferCopySampleBufferForRange(allocator: nil, sampleBuffer: sample,
                sampleRange: range, sampleBufferOut: &trimmed) == noErr, let trimmed else { throw Failure.encoding }
            packet = trimmed
        } else {
            packet = sample
        }
        let pts = packet.presentationTimeStamp
        guard audio.isReadyForMoreMediaData, lastAudio.map({ pts > $0 }) ?? true else { return false }
        guard audio.append(packet) else { throw Failure.encoding }
        if let audioEnd, (pts - audioEnd).seconds > 0.1 { discontinuous = true }
        firstAudio = firstAudio ?? pts
        lastAudio = pts
        audioEnd = pts + packet.duration
        audioSamples += 1
        return true
    }

    var videoEnd: CMTime? { origin.map { $0 + elapsed } }

    // The worker snapshots this endpoint when video admission closes.
    var trailingAudioEnd: CMTime? {
        guard audio != nil, let end = videoEnd else { return nil }
        if let audioEnd, audioEnd >= end { return nil }
        return end
    }

    // A size stop can be triggered by either track. Check both directions
    // so that audio continuing after stalled video cannot qualify the clip.
    var tracksAligned: Bool {
        guard audio != nil else { return true }
        guard let origin, let audioEnd else { return false }
        return abs((audioEnd - origin - elapsed).seconds) <= Self.tolerance
    }

    private static let tolerance = 0.075

    // Allow a few callback intervals at the boundaries, never a stalled track.
    func covers(_ seconds: Double) -> Bool {
        let tolerance = Self.tolerance
        guard let origin, let firstVideo, !discontinuous, (firstVideo - origin).seconds <= tolerance,
            elapsed.seconds >= seconds - tolerance else { return false }
        guard audio != nil else { return true }
        guard let firstAudio, let audioEnd else { return false }
        return (firstAudio - origin).seconds <= tolerance && (audioEnd - origin).seconds >= seconds - tolerance
    }

    func finish(_ completed: @escaping (Bool) -> Void) {
        guard writer.status == .writing, let origin, videoSamples > 0 else {
            if writer.status == .writing { writer.cancelWriting() }
            return completed(false)
        }
        writer.endSession(atSourceTime: origin + elapsed)
        video.markAsFinished()
        audio?.markAsFinished()
        writer.finishWriting { completed(self.writer.status == .completed) }
    }
}
