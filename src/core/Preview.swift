import AVFoundation
import CoreImage

struct VideoFrame {
    let image: CIImage
    let time: CMTime
    let received: Double
    let subtype: UInt32
    var rates: [[String: Double]] = []
    var minimum: Double?
    var maximum: Double?
}

// The control queue owns the published frame. A lease keeps the file alive across
// replacement, including when a disconnected session can no longer publish.
final class PublishedFrame {
    let image: CGImage
    let url: URL
    private(set) var info: Message

    init(_ sample: VideoFrame, image: CGImage, files: SessionFiles, connection: String,
         frameID: Int, sequence: Int, started: Double) throws {
        self.image = image
        var metadata: Message
        var finished = started
        (url, metadata) = try files.image(image, png: false) { finished = uptime() }
        metadata["connectionId"] = connection
        metadata["frameId"] = frameID
        metadata["previewSequence"] = sequence
        metadata["sourcePTS"] = sample.time.seconds
        metadata["timing"] = ["clock": "system-uptime", "callbackReceivedAtMs": sample.received,
                              "encodeStartedAtMs": started, "encodeFinishedAtMs": finished] as Message
        info = metadata
    }

    func publish() {
        var timing = info["timing"] as? Message ?? [:]
        timing["publishedAtMs"] = uptime()
        info["timing"] = timing
    }

    deinit { try? FileManager.default.removeItem(at: url) }
}

// The producer never waits for JPEG encoding, IPC, or a leased read. At most one
// encode and one newer sample can be outstanding, including a queued publication.
final class Preview {
    private let worker = DispatchQueue(label: "capture.preview", qos: .userInteractive)
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let lock = NSLock()
    private let files: SessionFiles
    private let connection = uuid()
    private let interval: Double
    private var queued: (VideoFrame, Int)?
    private var busy = false
    private var nextStart = 0.0
    private var stopped = false
    private var total = 0, replaced = 0, dropped = 0
    private var first: Double?, last: Double?
    private var published = 0
    private(set) var latest: PublishedFrame?
    private(set) var format: Message?
    var onFirst: (() -> Void)?
    var onFailure: ((Failure) -> Void)?

    init(files: SessionFiles, fps: Int) {
        self.files = files
        interval = 1000 / Double(fps)
    }

    func offer(_ sample: VideoFrame) {
        lock.lock()
        defer { lock.unlock() }
        guard !stopped else { return }
        total += 1
        first = first ?? sample.time.seconds
        last = sample.time.seconds
        if queued != nil { replaced += 1 }
        queued = (sample, total)
        if !busy {
            busy = true
            schedule()
        }
    }

    func drop() {
        lock.lock()
        dropped += 1
        lock.unlock()
    }

    private func schedule() {
        let delay = max(0, nextStart - uptime())
        worker.asyncAfter(deadline: .now() + delay / 1000) { self.encode() }
    }

    private func encode() {
        lock.lock()
        guard !stopped, let (sample, id) = queued else {
            busy = false
            lock.unlock()
            return
        }
        queued = nil
        let start = uptime()
        nextStart = start + interval
        lock.unlock()
        let result = Result { () throws -> PublishedFrame in
            guard let image = context.createCGImage(sample.image, from: sample.image.extent) else {
                throw Failure.encoding
            }
            return try PublishedFrame(sample, image: image, files: files, connection: connection,
                                      frameID: id, sequence: published + 1, started: start)
        }
        DispatchQueue.main.async {
            guard !self.stopped else { return }
            switch result {
            case .success(let frame):
                self.published += 1
                frame.publish()
                self.latest = frame
                self.format = ["width": frame.image.width, "height": frame.image.height,
                               "mediaSubType": sample.subtype, "observedAtUptimeMs": sample.received,
                               "minimumFrameDurationSeconds": sample.minimum as Any,
                               "maximumFrameDurationSeconds": sample.maximum as Any,
                               "supportedFrameRateRanges": sample.rates]
                if self.published == 1 { self.onFirst?() }
            case .failure:
                self.onFailure?(.encoding)
            }
            self.lock.lock()
            defer { self.lock.unlock() }
            if self.queued == nil || self.stopped {
                self.busy = false
            } else {
                self.schedule()
            }
        }
    }

    func describe(_ status: inout Message, audioCount: Int) {
        lock.lock()
        defer { lock.unlock() }
        status["latestFrame"] = latest?.info as Any
        status["previewStats"] = ["encodedFrames": published, "replacedSamples": replaced,
                                  "nativeDroppedVideoSamples": dropped]
        if let latest {
            status["videoFormat"] = format
            status["source"] = ["width": latest.image.width, "height": latest.image.height,
                                "firstPTS": first as Any, "lastPTS": last as Any,
                                "videoSamples": total, "audioSamples": audioCount] as Message
        }
    }

    func stop(_ drained: @escaping () -> Void) {
        lock.lock()
        stopped = true
        queued = nil
        lock.unlock()
        latest = nil
        worker.async { DispatchQueue.main.async { drained() } }
    }
}
