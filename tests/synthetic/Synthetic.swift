import AVFoundation
import CoreImage
import CryptoKit

// Only the test target supplies an entry point and a source. No device or permission APIs.
@main
enum Synthetic {
    static let width = 160, height = 144, fps = 60
    static let video = "synthetic-video", audio = "synthetic-audio", label = "Chromatic - Player 01"
    static let maxDurationMs = 5000
    static let scenario = CommandLine.arguments.last
    static let stalled = scenario == "--stall"

    static let limited = scenario == "--limit" || scenario == "--limit-gap"
    static let stopAt = limited ? 1024 : RecordingLimit.threshold

    static func main() throws {
        let args = Array(CommandLine.arguments.dropFirst())
        let scenes = ["--stdio", "--fallback", "--interrupt", "--pending", "--stall", "--gap", "--video-gap", "--limit", "--limit-gap"]
        guard args.count == 1, scenes.contains(args[0]) else { exit(2) }
        umask(0o077)
        try InventoryChecks.run()
        if limited { try checkRecordingLimit() }
        let transport = Transport()
        let fixtures = FixtureDevices()
        transport.run(try Session(transport, devices: fixtures, maxDurationMs: maxDurationMs,
                                  stream: { GeneratedStream() }))
    }

    static func time(_ index: Int) -> CMTime {
        CMTime(value: Int64(index), timescale: Int32(fps))
    }

    static func frame(_ index: Int) throws -> CGImage {
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { throw Failure.encoding }
        context.setFillColor(gray: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: (index % 10) * 16, y: 0, width: 16, height: height))
        // Force the writer to flush data during a short trial, preserving
        // the top stripe row for the independent decoder.
        if limited, let data = context.data {
            let pixels = data.assumingMemoryBound(to: UInt32.self)
            var seed = UInt32(truncatingIfNeeded: index)
            for i in width * 8..<width * height {
                seed = 1664525 &* seed &+ 1013904223
                pixels[i] = seed
            }
        }
        guard let image = context.makeImage() else { throw Failure.encoding }
        return image
    }
}

// Advance on input timestamps, independently of what the encoder accepts.
// Both packets of a generated pair carry the same timestamp.
struct GeneratedClock {
    private var origin: CMTime?
    private(set) var elapsedMs = 0.0

    mutating func advance(_ sample: Sample) {
        let time: CMTime
        switch sample {
        case .video(let frame): time = frame.time
        case .audio(let packet): time = packet.presentationTimeStamp
        }
        if let origin {
            elapsedMs = (time - origin).seconds * 1000
        } else {
            origin = time
        }
    }
}

final class FixtureDevices: DeviceProvider {
    var permissions = ["video": "authorized", "audio": "authorized"]
    private var changed: ((String) -> Void)?

    func request(_ media: String, completed: @escaping () -> Void) {
        if Synthetic.scenario == "--pending" { return }
        if Synthetic.scenario == "--interrupt" { changed?(Synthetic.video) }
        completed()
    }

    func observe(_ changed: @escaping (String) -> Void) { self.changed = changed }

    func discover() -> [Device] {
        let video = Input(id: Synthetic.video, label: Synthetic.label, player: "01")
        let audio = Input(id: Synthetic.audio, label: Synthetic.label, player: "01")
        return [Device(video: video, audio: audio, instance: 1, formats: [
            ["width": Synthetic.width, "height": Synthetic.height, "minFps": Synthetic.fps, "maxFps": Synthetic.fps]
        ])]
    }
}

final class GeneratedStream: Stream {
    private let timer = DispatchSource.makeTimerSource(queue: .main)
    private var index = 0
    private var recordingTick = 0

    private func video(_ time: CMTime) throws -> VideoFrame {
        #if ACCELERATED_CAPTURE
        if Synthetic.scenario != "--fallback" {
            var digest = SHA256()
            return try Source(scene: .scroll, width: 160, yuv: true).make(index, hash: &digest)
        }
        #endif
        return try VideoFrame(image: CIImage(cgImage: Synthetic.frame(index)), time: time,
                              received: uptime(), subtype: kCVPixelFormatType_32BGRA)
    }

    func start(selection: Selection, feed: Feed, failed: @escaping (Failure) -> Void) {
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            // A stall stops the source even after the recording ends. Only the
            // real-time connection watchdog can release this fixture.
            if Synthetic.stalled && self.recordingTick > 0 { return }
            if let clip = feed.generatedRecording {
                guard clip.readyForGeneratedPair else { return }
                self.recordingTick += 1
            } else {
                self.recordingTick = 0
            }
            self.index += 1
            do {
                let pts = Synthetic.time(self.index)
                if !Synthetic.stalled { feed.generatedTime = pts.seconds * 1000 }
                // Inject gaps at fixed input positions, independent of IPC latency.
                let tick = self.recordingTick
                let missingAudio = (Synthetic.scenario == "--gap" && (2...25).contains(tick))
                    || (Synthetic.scenario == "--limit-gap" && (1...24).contains(tick))
                let missingVideo = Synthetic.scenario == "--video-gap" && (13...24).contains(tick)
                // Exercise both callback orders, including a video cutoff
                // with its matching audio still in flight.
                let paired = selection.audio != nil && !missingAudio
                if paired && !Synthetic.limited { feed.audio(try Tone.packet(self.index)) }
                if !missingVideo {
                    feed.video(try self.video(pts))
                }
                if paired && Synthetic.limited { feed.audio(try Tone.packet(self.index)) }
            } catch { failed(.encoding) }
        }
        // A busy tick consumes neither a 60 Hz timestamp nor a gap packet.
        timer.schedule(deadline: .now(), repeating: .milliseconds(15))
        timer.activate()
    }

    func stop(_ released: @escaping () -> Void) {
        timer.cancel()
        released()
    }
}
