import AVFoundation

protocol Stream: AnyObject {
    func start(selection: Selection, feed: Feed, failed: @escaping (Failure) -> Void)
    func stop(_ released: @escaping () -> Void)
}

// A serial source feeds the preview and recording independently. Only the
// attachment and counters cross queues. Never hold this lock while encoding.
final class Feed {
    let preview: Preview
    private let lock = NSLock()
    private var recording: Recording?
    private var sound: AudioFormat?
    private var audioCount = 0
    private var lastVideo: Double?
    private var lastAudio: Double?
    var firstAudio: (() -> Void)?

    init(_ preview: Preview) { self.preview = preview }

    func attach(_ clip: Recording?) {
        lock.lock()
        recording = clip
        lock.unlock()
    }

    #if SYNTHETIC_CAPTURE
    // The test source and its watchdog both run on the main queue.
    var generatedTime: Double?
    var generatedRecording: Recording? {
        lock.lock()
        defer { lock.unlock() }
        return recording
    }
    #endif

    func healthTime(_ received: Double) -> Double {
        #if SYNTHETIC_CAPTURE
        return generatedTime ?? received
        #else
        return received
        #endif
    }

    func video(_ frame: VideoFrame) {
        lock.lock()
        lastVideo = healthTime(frame.received)
        let clip = recording
        lock.unlock()
        clip?.submit(.video(frame))
        preview.offer(frame)
    }

    func audio(_ sample: CMSampleBuffer) {
        guard let format = AudioFormat(sample), sample.presentationTimeStamp.isNumeric,
            sample.numSamples > 0, sample.isValid, CMSampleBufferDataIsReady(sample) else { return }
        lock.lock()
        let first = sound == nil
        sound = format
        audioCount += 1
        lastAudio = healthTime(uptime())
        let clip = recording
        lock.unlock()
        if first { DispatchQueue.main.async { self.firstAudio?() } }
        clip?.submit(.audio(sample))
    }

    func drop() {
        lock.lock()
        let clip = recording
        lock.unlock()
        clip?.sourceDrop()
        preview.drop()
    }

    var snapshot: (format: AudioFormat?, audioCount: Int, video: Double?, audio: Double?) {
        lock.lock()
        defer { lock.unlock() }
        return (sound, audioCount, lastVideo, lastAudio)
    }
}

struct AudioFormat: Equatable {
    let channels: UInt32
    let rate: Double

    init?(_ sample: CMSampleBuffer) {
        guard let description = sample.formatDescription,
            let format = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee,
            format.mFormatID == kAudioFormatLinearPCM, (1...2).contains(format.mChannelsPerFrame),
            (8000...96000).contains(format.mSampleRate) else { return nil }
        channels = format.mChannelsPerFrame
        rate = format.mSampleRate
    }
}
