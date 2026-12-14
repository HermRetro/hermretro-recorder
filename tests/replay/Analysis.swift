import AVFoundation

private struct Metrics {
    var frames = 0, bytes = 0, sampled = 0
    var decoded = PixelFidelity(), rendered = PixelFidelity()

    mutating func include(_ output: PixelFidelity, _ input: PixelFidelity) {
        decoded.include(output)
        rendered.include(input)
        sampled += 1
    }

    var report: Message {
        var value: Message = ["frames": frames, "videoBytes": bytes, "sampled": sampled]
        if sampled > 0 {
            value["decoded"] = decoded.report
            value["rendered"] = rendered.report
        }
        return value
    }
}

struct Analysis {
    let input: ReplayInput
    let asset: AVAsset
    let expectedDuration: Double

    // Move through all 30 offsets instead of always sampling the GOP boundary.
    // Source labels alone determine the extra samples, even for very short scenes.
    static func samples(_ scenes: [String]) -> Set<Int> {
        var seen = Set<String>(), indices = Set<Int>()
        for (i, scene) in scenes.enumerated() {
            if seen.insert(scene).inserted || i == scenes.count - 1 || i % 30 == (i / 30 * 7) % 30 {
                indices.insert(i)
            }
        }
        return indices
    }

    // Read profile_idc from the SPS rather than trusting the requested profile.
    private static func h264Profile(_ format: CMFormatDescription) throws -> Int {
        var bytes: UnsafePointer<UInt8>?
        var size = 0
        guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: 0,
              parameterSetPointerOut: &bytes, parameterSetSizeOut: &size, parameterSetCountOut: nil,
              nalUnitHeaderLengthOut: nil) == noErr, let bytes, size >= 4, bytes[0] & 31 == 7 else { throw Failure.encoding }
        return Int(bytes[1])
    }

    func read(_ writer: ReplayRenderer, inspector: MovieRenderer) async throws -> Message {
        let hevc = writer.profile?.codec == .hevc
        let tracks = try await asset.loadTracks(withMediaType: .video)
        guard tracks.count == 1, let track = tracks.first else { throw Failure.encoding }
        let formats = try await track.load(.formatDescriptions)
        guard formats.count == 1, let format = formats.first,
              format.mediaSubType.rawValue == (hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264),
              CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_FullRangeVideo)
                as? Bool != true,
              format.dimensions.width == 2560, format.dimensions.height == 2304 else { throw Failure.encoding }
        try CaptureColor.verifyOutput(format)
        var scenes = [String: Metrics]()
        var classes = ["sync": Metrics(), "nonSync": Metrics()]
        let reader = TrackReader(asset: asset)
        let (sizes, keyframes, longest) = try reader.videoPackets(track, expected: input.times.count, ordered: true)
        let profileID = hevc ? nil : try Self.h264Profile(format)
        if let profile = writer.profile {
            guard longest <= profile.interval, !profile.high || profileID == 100 else {
                throw Failure("REPLAY_PROFILE", "Unexpected encoder profile or keyframe interval.")
            }
        }
        let sync = Set(keyframes)
        var boundaries = PixelFidelity()
        var total = Metrics(), maxDelta = 0.0, last = -1.0
        let scale = try await track.load(.naturalTimeScale)
        guard scale > 0 else { throw Failure.encoding }
        let settings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        let scaled = try surface(2560, 2304)
        var times = [CMTime]()
        let decoded = try reader.read(track, settings: settings) { sample, i in
            guard i < input.times.count, sample.numSamples == 1 else { throw Failure.encoding }
            let time = sample.presentationTimeStamp.seconds
            let delta = abs(time - (input.times[i] - input.times[0]).seconds)
            guard time > last, delta <= min(0.002, 1 / Double(scale)) + 1e-7,
                  let buffer = sample.imageBuffer else { throw Failure("REPLAY_TIMING", "Frame \(i) is out of sequence.") }
            last = time
            times.append(sample.presentationTimeStamp)
            maxDelta = max(maxDelta, delta)
            let scene = input.scenes[i], kind = sync.contains(i) ? "sync" : "nonSync"
            scenes[scene, default: Metrics()].frames += 1
            scenes[scene]?.bytes += sizes[i]
            classes[kind]?.frames += 1
            classes[kind]?.bytes += sizes[i]
            if writer.indices.contains(i) || writer.boundaries.contains(i) {
                let reference = ReferencePixels(input, i)
                try inspector.render(input.frame(i), into: scaled)
                guard try ReplayRenderer.digest(scaled) == writer.digests[i] else {
                    throw Failure("REPLAY_RENDER", "Writer input differed at frame \(i).")
                }
                var frame = PixelFidelity(), rendered = PixelFidelity()
                try frame.measure(buffer, source: reference, index: i, rendered: scaled)
                try rendered.measure(scaled, source: reference, index: i)
                if writer.boundaries.contains(i) { boundaries.include(frame) }
                if writer.indices.contains(i) {
                    total.include(frame, rendered)
                    scenes[scene]?.include(frame, rendered)
                    classes[kind]?.include(frame, rendered)
                }
            }
        }
        guard decoded == input.times.count, total.sampled == writer.indices.count else { throw Failure.encoding }
        try (inspector as? AccelerateRenderer)?.requireConversions(writer.indices.union(writer.boundaries).count)
        let bytes = sizes.reduce(0,+)
        var result: Message = ["frameBytes": sizes, "keyframes": keyframes, "videoBytes": bytes,
                               "maxTimestampErrorMs": maxDelta*1000, "sampled": total.sampled,
                               "sampleIndices": writer.indices.sorted(), "frameClasses": classes.mapValues { $0.report },
                               "decoded": total.decoded.report, "rendered": total.rendered.report,
                               "scenes": scenes.mapValues { $0.report }]
        result["nv12CheckedFrames"] = writer.conversion?.checkedFrames ?? 0
        let duration = try await track.load(.timeRange).duration.seconds
        guard duration.isFinite, duration > last, abs(duration - expectedDuration) <= 0.002 else {
            throw Failure("REPLAY_TIMING", "Video duration differs from the input timeline.")
        }
        result["durationSeconds"] = duration
        result["videoBitrate"] = Double(bytes) * 8 / duration
        result["codec"] = hevc ? "hevc" : "h264"
        if let profileID { result["profileIdc"] = profileID }
        result["maxKeyframeGap"] = longest
        if !writer.boundaries.isEmpty {
            result["boundaryIndices"] = writer.boundaries.sorted()
            result["boundaryDecoded"] = boundaries.report
        }
        if writer.profile != nil {
            result["seek"] = try reader.seeks(track, settings: settings, times: times)
        }
        return result
    }
}
