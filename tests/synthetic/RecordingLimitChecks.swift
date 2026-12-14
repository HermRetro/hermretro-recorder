import AVFoundation
import CoreImage

// Reuse one URL across successive checks, as the recording worker does.
func checkRecordingLimit() throws {
    try checkDropOrdering()
    let files = try SessionFiles()
    let url = files.newFile("mp4")
    try Data([0]).write(to: url)
    let handle = try FileHandle(forWritingTo: url)
    var limit = RecordingLimit(stopAt: 64)
    let start = uptime()
    try handle.truncate(atOffset: 63)
    guard try !limit.reached(url, frames: 15, now: start) else { throw Failure.encoding }
    try handle.truncate(atOffset: 64)
    guard try limit.reached(url, frames: 30, now: start + 10),
        try limit.reached(url, frames: 30, now: start + 260),
        try files.receipt(url, limit: 64)["bytes"] as? Int == 64 else { throw Failure.encoding }
    try handle.truncate(atOffset: 65)
    guard (try? files.receipt(url, limit: 64)) == nil else { throw Failure.encoding }
    try handle.close()
    try FileManager.default.removeItem(at: url)
    guard (try? limit.reached(url, frames: 45, now: start + 270)) == nil else { throw Failure.encoding }
    try FileManager.default.removeItem(at: files.directory)
}

// Simulate the queue filling after admission but before the last frame
// finishes encoding. Only losses within the recorded interval count.
private func checkDropOrdering() throws {
    let frame = Sample.video(VideoFrame(image: CIImage(cgImage: try Synthetic.frame(0)),
        time: Synthetic.time(0), received: uptime(), subtype: kCVPixelFormatType_32BGRA))
    var drops = RecordingDrops()
    let admitted = drops.missedVideo
    drops.missVideo()
    drops.reject(frame, queued: false)
    drops.reject(.audio(try Tone.packet(16)), queued: false)
    drops.wroteFrame(missedAtAdmission: admitted, at: Synthetic.time(15))
    var earlier = drops
    drops.limit(to: Synthetic.time(16))
    precondition(drops.video == 0 && drops.audio == 0)
    earlier.reject(frame, queued: true)
    earlier.reject(.audio(try Tone.packet(17)), queued: false)
    earlier.wroteFrame(missedAtAdmission: earlier.missedVideo, at: Synthetic.time(16))
    earlier.limit(to: Synthetic.time(17))
    precondition(earlier.video == 3 && earlier.audio == 1)
}
