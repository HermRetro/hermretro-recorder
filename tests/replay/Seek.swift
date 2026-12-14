import AVFoundation

extension TrackReader {
    // Rotate within disjoint windows so a 120-frame window does not always
    // select its 60th picture. Choose targets before looking at actual keyframes.
    static func seekTargets(_ frames: Int) -> [Int] {
        let count = min(11, frames)
        return (0..<count).map { i in
            let start = i * frames / count
            let width = (i + 1) * frames / count - start
            return start + (i * 7 % count) * width / count
        }
    }

    // Warm-file random access, including reader creation, up to the first image.
    // Use the movie's own timestamps after validating the entire decoded timeline.
    func seeks(_ track: AVAssetTrack, settings: Message, times: [CMTime]) throws -> Message {
        let targets = Self.seekTargets(times.count)
        let delays = try targets.map { index in
            try autoreleasepool { () throws -> Double in
                let start = uptime()
                let reader = try AVAssetReader(asset: asset)
                let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
                output.alwaysCopiesSampleData = false
                guard reader.canAdd(output) else { throw Failure.encoding }
                reader.add(output)
                reader.timeRange = CMTimeRange(start: times[index], duration: .positiveInfinity)
                guard reader.startReading() else { throw Failure.encoding }
                defer { reader.cancelReading() }
                while let packet = output.copyNextSampleBuffer() {
                    if packet.numSamples == 0 { continue }
                    guard packet.numSamples == 1, packet.imageBuffer != nil,
                          packet.presentationTimeStamp == times[index] else { throw Failure.encoding }
                    return uptime() - start
                }
                throw Failure("REPLAY_SEEK", "Missing image at frame \(index).")
            }
        }
        return ["indices": targets, "delaysMs": delays, "latencyMs": percentiles(delays)]
    }
}
