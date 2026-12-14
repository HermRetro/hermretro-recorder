import AVFoundation

// Worker only. Leave room for buffered media and MP4 tables. This is an
// early stop, never a substitute for counting the finalized file's bytes.
struct RecordingLimit {
    static let threshold = Limits.recording - (2 << 20)
    private let stopAt: Int
    private var checkedFrames = 0
    private var checkedAt = uptime()

    init(stopAt: Int = threshold) {
        self.stopAt = stopAt
    }

    mutating func reached(_ url: URL, frames: Int, now: Double) throws -> Bool {
        // Audio can still be arriving if the video callback stalls.
        guard frames - checkedFrames >= 15 || now - checkedAt >= 250 else { return false }
        checkedFrames = frames
        checkedAt = now
        // URL resource values can stay cached for the lifetime of this queue.
        var info = stat()
        guard url.withUnsafeFileSystemRepresentation({ lstat($0, &info) }) == 0,
            info.st_mode & S_IFMT == S_IFREG, info.st_size >= 0 else { throw Failure.encoding }
        return info.st_size >= stopAt
    }
}

// Callbacks can be several frames ahead of the writer. Snapshot source
// and queue losses at admission, and count encoder refusals in write order.
// Audio is independent, so use its timestamps instead of video ordering.
struct RecordingDrops {
    private(set) var missedVideo = 0
    private var rejectedVideo = 0
    private var throughLastFrame = 0
    private(set) var audio = 0
    // Keep timestamps only for losses the video timeline has yet to reach.
    // Bound the callback bookkeeping even if the writer stalls indefinitely.
    private var pendingAudio: [CMTime] = []
    private var overflowStart: CMTime?
    private var overflowCount = 0
    var video: Int { missedVideo + rejectedVideo }

    mutating func missVideo() { missedVideo += 1 }

    mutating func reject(_ sample: Sample, queued: Bool) {
        switch sample {
        case .video:
            if queued { rejectedVideo += 1 } else { missVideo() }
        case .audio(let packet):
            audio += 1
            let pts = packet.presentationTimeStamp
            if pendingAudio.count < 256 {
                pendingAudio.append(pts)
            } else {
                overflowCount += 1
                overflowStart = overflowStart.map { CMTimeMinimum($0, pts) } ?? pts
            }
        }
    }

    mutating func wroteFrame(missedAtAdmission: Int, at pts: CMTime) {
        throughLastFrame = missedAtAdmission + rejectedVideo
        pendingAudio.removeAll { $0 < pts }
    }

    mutating func limit(to end: CMTime) {
        missedVideo = throughLastFrame
        rejectedVideo = 0
        audio -= pendingAudio.filter { $0 >= end }.count
        // A severe stall can overflow the timestamp window. Keep the
        // overflow in the count if any of it could belong to this clip.
        if let overflowStart, overflowStart >= end { audio -= overflowCount }
    }
}
