import AVFoundation

enum Sample {
    case video(VideoFrame)
    case audio(CMSampleBuffer)
}

// A bounded worker protects both the capture callbacks and the protocol queue
// from slow encoders. The lock guards admission and the public counter snapshot.
final class Recording {
    #if SYNTHETIC_CAPTURE
    private var generated = GeneratedClock()
    private let audioGraceMs = 300
    private var limit = RecordingLimit(stopAt: Synthetic.stopAt)

    // Test sources can wait without losing data. Check the writer only between
    // samples, while the admission lock keeps the worker idle.
    var readyForGeneratedPair: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !finishing && queued == 0 && movie.readyForGeneratedPair
    }
    #else
    private let audioGraceMs = 75
    private var limit = RecordingLimit()
    #endif
    private let files: SessionFiles
    private let id: String
    private let duration: Int
    private let movie: Movie
    private let started: Double
    private let timer = DispatchSource.makeTimerSource(queue: .main)
    private let deadline: Int
    private let timerMs: Int
    private let worker = DispatchQueue(label: "capture.recording", qos: .userInitiated)
    private let lock = NSLock()
    private var queued = 0, videoCount = 0, audioCount = 0
    private var drops = RecordingDrops()
    private var elapsed = 0.0, target = 0.0
    private var finishing = false
    private enum Cutoff: String { case limit, error }
    // Only the writer changes the cutoff. Callbacks read it under lock.
    private var cutoff: Cutoff?
    private var audioUntil: CMTime?
    private var limitTime = 0.0
    private var first: (() -> Void)?
    private var stop: ((String) -> Void)?

    init(_ files: SessionFiles, _ id: String, _ duration: Int, image: CGImage, sound: AudioFormat?,
         renderer: MovieRenderer = CoreImageRenderer()) throws {
        self.files = files
        self.id = id
        self.duration = duration
        movie = try Movie(url: files.newFile("mp4"), width: image.width, height: image.height,
                          sound: sound, durationMs: duration, renderer: renderer)
        started = uptime()
        #if SYNTHETIC_CAPTURE
        timerMs = Synthetic.stalled ? duration : 30_000
        #else
        timerMs = duration
        #endif
        deadline = Int(Date().timeIntervalSince1970 * 1000) + timerMs
    }

    func start(first: @escaping () -> Void, _ finish: @escaping (String) -> Void) {
        self.first = first
        stop = finish
        timer.setEventHandler { finish("duration") }
        timer.schedule(deadline: .now() + .milliseconds(timerMs))
        timer.activate()
    }

    func sourceDrop() {
        lock.lock()
        if !finishing && cutoff == nil { drops.missVideo() }
        lock.unlock()
    }

    private func accepts(_ sample: Sample) -> Bool {
        guard cutoff != nil else { return true }
        guard case .audio(let packet) = sample, let audioUntil else { return false }
        return packet.presentationTimeStamp < audioUntil
    }

    func submit(_ sample: Sample) {
        #if !SYNTHETIC_CAPTURE
        let received = uptime()
        #endif
        lock.lock()
        defer { lock.unlock() }
        guard !finishing, accepts(sample) else { return }
        #if SYNTHETIC_CAPTURE
        generated.advance(sample)
        let received = started + generated.elapsedMs
        // Submit the first out-of-range pair to exercise trimming. The
        // generated source and the timer both run on the main queue.
        if case .video = sample, generated.elapsedMs >= Double(duration) {
            timer.schedule(deadline: .now())
        }
        #endif
        guard queued < 12 else {
            drops.reject(sample, queued: false)
            return
        }
        let missed = drops.missedVideo
        queued += 1
        worker.async {
            autoreleasepool { self.write(sample, received: received, missed: missed) }
            self.lock.lock()
            self.queued -= 1
            self.lock.unlock()
        }
    }

    private func write(_ sample: Sample, received: Double, missed: Int) {
        // Discard backlog beyond the same endpoint as new submissions.
        guard accepts(sample) else { return }
        do {
            let accepted: Bool
            switch sample {
            case .video(let frame): accepted = try movie.append(frame)
            case .audio(let buffer): accepted = try movie.append(buffer)
            }
            lock.lock()
            if !accepted { drops.reject(sample, queued: true) }
            if movie.videoSamples > videoCount, case .video(let frame) = sample {
                drops.wroteFrame(missedAtAdmission: missed, at: frame.time)
            }
            let initial = videoCount == 0 && movie.videoSamples > 0
            videoCount = movie.videoSamples
            audioCount = movie.audioSamples
            elapsed = movie.elapsed.seconds * 1000
            lock.unlock()
            if initial { DispatchQueue.main.async { self.first?() } }
            if cutoff == nil, try limit.reached(movie.url, frames: movie.videoSamples, now: received) {
                // Encoder queue time is not missing source media.
                limitTime = (received - started) / 1000
                cutOff(.limit)
            }
        } catch {
            cutOff(.error)
        }
    }

    // Latch on the writer queue before asking the main queue to finish. A
    // simultaneous stop or deadline may already be draining this worker.
    private func cutOff(_ cause: Cutoff) {
        let endpoint = cause == .limit ? movie.trailingAudioEnd : nil
        lock.lock()
        if cause == .limit, let end = movie.videoEnd { drops.limit(to: end) }
        cutoff = cause
        audioUntil = endpoint
        lock.unlock()
        let grace = endpoint == nil ? 0 : audioGraceMs
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(grace)) {
            self.stop?(cause.rawValue)
        }
    }

    var status: Message {
        lock.lock()
        defer { lock.unlock() }
        return ["captureId": id, "state": finishing ? "finishing" : "recording", "requestedDurationMs": duration,
                "durationMs": elapsed, "deadlineUnixMs": deadline, "videoSamples": videoCount,
                "audioSamples": audioCount, "droppedVideoSamples": drops.video, "droppedAudioSamples": drops.audio]
    }

    func finish(_ reason: String, completed: @escaping (Message) -> Void) {
        timer.cancel()
        first = nil
        stop = nil
        lock.lock()
        finishing = true
        #if SYNTHETIC_CAPTURE
        let stopMs = generated.elapsedMs
        #else
        let stopMs = uptime() - started
        #endif
        target = (reason == "duration" ? Double(duration) : min(Double(duration), stopMs)) / 1000
        lock.unlock()
        worker.async {
            self.movie.finish { written in
                self.worker.async {
                    let receipt = self.finalize(reason, written: written)
                    DispatchQueue.main.async { completed(receipt) }
                }
            }
        }
    }

    private func finalize(_ requested: String, written: Bool) -> Message {
        let reason = requested == "error" ? requested : cutoff?.rawValue ?? requested
        var result = status
        result.removeValue(forKey: "deadlineUnixMs")
        result["format"] = "mp4"
        result["reason"] = reason
        do {
            guard written else { throw Failure.encoding }
            result.merge(try files.receipt(movie.url, limit: Limits.recording)) { _, new in new }
            result["droppedAudioSamples"] = drops.audio + movie.skippedAudio
            let limited = reason == "limit"
            let expected = limited ? min(limitTime, Double(duration) / 1000) : target
            let partial = reason == "error" || !movie.covers(expected)
                || (limited && (!movie.tracksAligned || drops.video + drops.audio + movie.skippedAudio > 0))
            result["state"] = partial ? "partial" : "complete"
            result["error"] = partial ? Failure.encoding.payload as Any : NSNull()
            #if ACCELERATED_CAPTURE
            // Keep a verified recovery file if the trial used a different renderer.
            if !partial {
                do { try movie.checkConversions() }
                catch let failure as Failure {
                    result["state"] = "partial"
                    result["error"] = failure.payload
                }
            }
            #endif
        } catch {
            result["state"] = "failed"
            result["error"] = Failure.encoding.payload
            result["bytes"] = 0
            result["basename"] = NSNull()
            result["sha256"] = NSNull()
        }
        return result
    }
}
