import AVFoundation
import CryptoKit
import CoreImage

// Each trial has a fresh process, a private directory and a single paced recording.
// Only the main queue advances the source or observes preview publications.
@MainActor
final class Trial {
    let source: Source
    let seconds: Int
    let files: SessionFiles
    let renderer: TimedRenderer
    let preview: Preview
    let recording: Recording
    let feed: Feed
    private let timer = DispatchSource.makeTimerSource(queue: .main)
    private var index = 0
    private var hash = SHA256()
    private var lastPreview = 0
    private var delays: [Double] = []
    private var finishing = false
    private var failed = false

    init(source: Source, seconds: Int, renderer: MovieRenderer) throws {
        self.source = source
        self.seconds = seconds
        self.renderer = TimedRenderer(renderer)
        files = try SessionFiles()
        preview = Preview(files: files, fps: 60)
        feed = Feed(preview)
        var seed = SHA256()
        let frame = try source.make(0, hash: &seed)
        guard let image = CIContext().createCGImage(frame.image, from: frame.image.extent),
            let audio = AudioFormat(try Tone.packet(0)) else { throw Failure.encoding }
        recording = try Recording(files, uuid(), seconds * 1000, image: image, sound: audio, renderer: self.renderer)
    }

    private func tick() {
        guard !finishing, index < seconds * 60 else { return }
        do {
            try autoreleasepool {
                let tone = try Tone.packet(index)
                let frame = try source.make(index, hash: &hash)
                feed.video(frame)
                feed.audio(tone)
                index += 1
            }
            if let info = preview.latest?.info, let sequence = info["previewSequence"] as? Int,
                sequence != lastPreview, let timing = info["timing"] as? Message,
                let received = timing["callbackReceivedAtMs"] as? Double,
                let published = timing["publishedAtMs"] as? Double {
                lastPreview = sequence
                delays.append(published - received)
            }
        } catch { failed = true; timer.cancel() }
    }

    func run(_ raw: Message) async throws -> Message {
        let usage = Usage()
        var finalized = 0.0
        let receipt: Message = await withCheckedContinuation { continuation in
            self.feed.attach(self.recording)
            self.preview.onFailure = { [weak self] _ in self?.failed = true }
            self.timer.setEventHandler { self.tick() }
            self.timer.schedule(deadline: .now(), repeating: .nanoseconds(16_666_667))
            self.timer.activate()
            self.recording.start(first: {}) { reason in
                guard !self.finishing else { return }
                self.finishing = true
                self.timer.cancel()
                self.feed.attach(nil)
                let start = uptime()
                self.recording.finish(reason) { receipt in
                    finalized = uptime() - start
                    self.preview.stop { continuation.resume(returning: receipt) }
                }
            }
        }
        let resources = usage.report()
        guard !failed, index == seconds * 60, !delays.isEmpty,
            receipt["state"] as? String == "complete", receipt["reason"] as? String == "duration",
            receipt["videoSamples"] as? Int == index, receipt["audioSamples"] as? Int == index,
            receipt["droppedVideoSamples"] as? Int == 0, receipt["droppedAudioSamples"] as? Int == 0,
            let name = receipt["basename"] as? String, let bytes = receipt["bytes"] as? Int
        else { throw Failure("INCOMPLETE", "Delivered \(index) frames. Receipt \(receipt)") }
        let asset = AVURLAsset(url: files.directory.appendingPathComponent(name))
        var report = try await TrackAnalysis(asset: asset, source: source, seconds: seconds).analyze()
        report["inputSHA256"] = hash.finalize().map { String(format: "%02x", $0) }.joined()
        report["raw"] = raw
        if let accelerated = renderer.base as? AccelerateRenderer {
            try accelerated.requireConversions(index)
            report["acceleratedFrames"] = accelerated.converted
            report["fallbackFrames"] = accelerated.fallbackFrames
        }
        report["bytes"] = bytes
        report["resources"] = resources
        report["finalizeMs"] = finalized
        report["renderMs"] = percentiles(renderer.render)
        report["callbackToRenderMs"] = percentiles(renderer.queue)
        report["previewPublicationMs"] = percentiles(delays)
        report["droppedVideoSamples"] = receipt["droppedVideoSamples"]
        report["droppedAudioSamples"] = receipt["droppedAudioSamples"]
        return report
    }
}

@main
enum RecordingBenchmark {
    static func main() async {
        umask(0o077)
        let args = CommandLine.arguments
        if args == [args[0], "--verify"] {
            do {
                try await withTemporaryMovie { url in
                    try ScalerChecks.run()
                    try await ColorChecks.checkMovie(at: url)
                }
                return
            } catch {
                FileHandle.standardError.write(Data("Scaler checks failed: \(error)\n".utf8))
                exit(1)
            }
        }
        guard args.count == 6, let scene = Scene(rawValue: args[1]),
            let width = Int(args[2]), [160, 320].contains(width),
            ["bgra", "2vuy"].contains(args[3]), args[3] != "2vuy" || width == 320,
            let seconds = Int(args[4]), (1...600).contains(seconds),
            ["integer", "coreImage", "vImage"].contains(args[5]), args[5] != "vImage" || args[3] == "2vuy" else { exit(2) }
        let source = Source(scene: scene, width: width, yuv: args[3] == "2vuy")
        do {
            func makeRenderer() -> MovieRenderer {
                switch args[5] {
                case "integer": return PixelScaler(rec709: source.yuv)
                case "vImage": return AccelerateRenderer()
                default: return CoreImageRenderer(rec709: source.yuv)
                }
            }
            let raw = try PixelFidelity.verify(makeRenderer(), source: source)
            let trial = try Trial(source: source, seconds: seconds, renderer: makeRenderer())
            let report = try await trial.run(raw)
            FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject: report, options: .sortedKeys))
        } catch {
            FileHandle.standardError.write(Data("Benchmark failed: \(error)\n".utf8))
            exit(1)
        }
    }
}
