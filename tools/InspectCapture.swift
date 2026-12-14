import AVFoundation

// Offline measurement only. Decode one track at a time without opening inputs.
@main
enum InspectCapture {
    static func main() async {
        do { try await inspect() } catch {
            FileHandle.standardError.write(Data("Cannot decode the recorded tracks. \(error)\n".utf8))
            exit(1)
        }
    }

    static func inspect() async throws {
        guard CommandLine.arguments.count == 3, ["paired", "video"].contains(CommandLine.arguments[2]) else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        let asset = AVURLAsset(url: URL(fileURLWithPath: CommandLine.arguments[1]))
        let tracks = try await asset.load(.tracks)
        let audio = CommandLine.arguments[2] == "paired"
        let kinds: [AVMediaType] = audio ? [.video, .audio] : [.video]
        guard tracks.count == kinds.count else { throw CocoaError(.fileReadCorruptFile) }
        var report: [String: Any] = [:]
        var ends: [Double] = []
        var sync = LabSync()
        for kind in kinds {
            guard let track = tracks.first(where: { $0.mediaType == kind }) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let video = kind == .video
            let descriptions = try await track.load(.formatDescriptions)
            guard let format = descriptions.first,
                format.mediaSubType.rawValue == (video ? kCMVideoCodecType_H264 : kAudioFormatMPEG4AAC)
            else { throw CocoaError(.fileReadCorruptFile) }
            if video {
                let size = format.dimensions
                report["width"] = size.width
                report["height"] = size.height
            } else if let sound = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee {
                report["sampleRate"] = sound.mSampleRate
                report["channels"] = sound.mChannelsPerFrame
            }
            let reader = try AVAssetReader(asset: asset)
            let settings: [String: Any] = video
                ? [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
                : [AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 16,
                   AVLinearPCMIsFloatKey: false, AVLinearPCMIsNonInterleaved: false]
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
            output.alwaysCopiesSampleData = false
            guard reader.canAdd(output) else { throw CocoaError(.fileReadCorruptFile) }
            reader.add(output)
            guard reader.startReading() else { throw CocoaError(.fileReadCorruptFile) }
            var start: Double?, previous: Double?
            var peak = 0
            var end = 0.0, gap = 0.0, count = 0
            while let sample = output.copyNextSampleBuffer() {
                let pts = sample.presentationTimeStamp.seconds
                guard pts.isFinite else { throw CocoaError(.fileReadCorruptFile) }
                if let previous {
                    guard pts > previous else { throw CocoaError(.fileReadCorruptFile) }
                    gap = max(gap, pts - (video ? previous : end))
                }
                start = start ?? pts
                previous = pts
                let rate = report["sampleRate"] as? Double
                if !video, let rate, rate > 0 {
                    end = pts + Double(sample.numSamples) / rate
                } else {
                    end = pts + (sample.duration.isNumeric ? sample.duration.seconds : 0)
                }
                count += sample.numSamples
                if video, audio, let buffer = sample.imageBuffer {
                    sync.video(buffer, at: pts)
                }
                if !video {
                    guard let block = sample.dataBuffer else { throw CocoaError(.fileReadCorruptFile) }
                    let length = CMBlockBufferGetDataLength(block)
                    guard length > 0, length <= 1 << 20, length.isMultiple(of: 2) else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    var pcm = [Int16](repeating: 0, count: length / 2)
                    guard CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: &pcm) == noErr
                    else { throw CocoaError(.fileReadCorruptFile) }
                    if report["channels"] as? UInt32 == 2, let rate, rate > 0 {
                        sync.audio(pcm, at: pts, rate: rate)
                    }
                    for value in pcm { peak = max(peak, abs(Int(value))) }
                }
            }
            if end == previous { end = try await track.load(.timeRange).end.seconds }
            guard reader.status == .completed, let start, end > start else { throw CocoaError(.fileReadCorruptFile) }
            if video {
                let packets = try TrackReader(asset: asset).videoPackets(track, expected: count)
                report["maxKeyframeGap"] = packets.longest
                report["videoBytes"] = packets.sizes.reduce(0, +)
                report["rec709"] = descriptions.allSatisfy { description in
                    let keys = [kCMFormatDescriptionExtension_ColorPrimaries,
                                kCMFormatDescriptionExtension_TransferFunction,
                                kCMFormatDescriptionExtension_YCbCrMatrix]
                    return keys.allSatisfy {
                        CMFormatDescriptionGetExtension(description, extensionKey: $0) as? String == "ITU_R_709_2"
                    }
                }
            } else { report["audioPeak"] = Double(peak) / 32768 }
            ends.append(end)
            report[video ? "video" : "audio"] = [
                "samples": Double(count), "startMs": start * 1000, "endMs": end * 1000,
                (video ? "maxFrameIntervalMs" : "maxGapMs"): gap * 1000, "samplesPerSecond": Double(count) / (end - start),
            ]
        }
        if audio { report["audioEndOffsetMs"] = (ends[1] - ends[0]) * 1000 }
        if let result = sync.report { report["captureLab"] = result }
        FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject: report))
    }
}
