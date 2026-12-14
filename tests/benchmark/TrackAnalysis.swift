import AVFoundation

struct TrackAnalysis {
    let asset: AVAsset
    let source: Source
    let seconds: Int

    private var reader: TrackReader { TrackReader(asset: asset) }

    private func packets(_ track: AVAssetTrack) throws -> Message {
        let (sizes, sync, longest) = try reader.videoPackets(track, expected: seconds * 60)
        let bytes = sizes.reduce(0, +)
        return ["videoBytes": bytes, "videoKbps": Double(bytes) * 0.008 / Double(seconds),
                "frameBytes": sizes, "keyframes": sync, "maxKeyframeGap": longest]
    }

    private func tone(_ track: AVAssetTrack, format: CMFormatDescription) throws -> Message {
        guard let desc = CMAudioFormatDescriptionGetStreamBasicDescription(format),
            desc.pointee.mSampleRate == 48000, desc.pointee.mChannelsPerFrame == 1
        else { throw Failure.encoding }
        var crossings = 0
        var previous: Int16 = 0
        let pcm: Message = [AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 16,
                            AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false]
        let count = try reader.read(track, settings: pcm) { sample, index in
            guard abs(sample.presentationTimeStamp.seconds * 48000 - Double(index)) < 1,
                let block = sample.dataBuffer, sample.numSamples > 0, sample.numSamples <= 65536
            else { throw Failure.encoding }
            var values = [Int16](repeating: 0, count: sample.numSamples)
            guard CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: values.count * 2, destination: &values) == noErr
            else { throw Failure.encoding }
            for value in values {
                if previous <= 0 && value > 0 { crossings += 1 }
                previous = value
            }
        }
        let frequency = Double(crossings) * 48000 / Double(count)
        guard abs(count - seconds * 48000) <= 1, abs(frequency - 1000) < 10 else { throw Failure.encoding }
        return ["pcmFrames": count, "toneHz": frequency, "audioEndOffsetMs": Double(count - seconds * 48000) / 48]
    }

    func analyze() async throws -> Message {
        let tracks = try await asset.load(.tracks)
        guard tracks.count == 2, let video = tracks.first(where: { $0.mediaType == .video }),
            let audio = tracks.first(where: { $0.mediaType == .audio }),
            try await video.load(.formatDescriptions).first?.mediaSubType.rawValue == kCMVideoCodecType_H264,
            let format = try await audio.load(.formatDescriptions).first,
            format.mediaSubType.rawValue == kAudioFormatMPEG4AAC
        else { throw Failure.encoding }
        if source.yuv {
            for format in try await video.load(.formatDescriptions) { try CaptureColor.verifyOutput(format) }
        }
        var report = try packets(video)
        var audioBytes = 0
        _ = try reader.read(audio, settings: nil) { sample, _ in audioBytes += sample.totalSampleSize }
        report["audioKbps"] = Double(audioBytes) * 0.008 / Double(seconds)
        report["audio"] = try tone(audio, format: format)
        var fidelity = PixelFidelity()
        let output = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        let count = try reader.read(video, settings: output) { sample, index in
            guard sample.numSamples == 1, let buffer = sample.imageBuffer,
                abs(sample.presentationTimeStamp.seconds * 60 - Double(index)) < 0.001
            else { throw Failure.encoding }
            try fidelity.measure(buffer, source: source, index: index)
        }
        let range = try await video.load(.timeRange)
        guard count == seconds * 60, range.start == .zero, abs(range.end.seconds - Double(seconds)) < 0.0001
        else { throw Failure.encoding }
        report["decodedFrames"] = count
        report["decoded"] = fidelity.report
        return report
    }
}
