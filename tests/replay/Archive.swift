import AVFoundation

// Only the instrumented test target inherits fd 3. Node unlinks it before
// spawning either process. The last close reclaims the data even on a crash.
enum ArchiveLayout {
    static let pixels = 320 * 288 * 2
    static let record = pixels + 12
    static let maxFrames = 3601
    static let maxHeader = 1024

    static func descriptor() throws -> FileHandle {
        var info = stat()
        guard fstat(3, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_nlink == 0, info.st_uid == getuid(), info.st_mode & 0o077 == 0
        else { throw Failure.invalid }
        return FileHandle(fileDescriptor: 3, closeOnDealloc: false)
    }
}

final class FrameArchive {
    private var profile: CaptureColor?
    private var count = 0

    func append(_ frame: VideoFrame) throws {
        guard let source = frame.image.pixelBuffer, CVPixelBufferGetWidth(source) == 320,
              CVPixelBufferGetHeight(source) == 288, let color = CaptureColor(source),
              frame.time.isNumeric, frame.time.epoch == 0, count < ArchiveLayout.maxFrames
        else { throw Failure("REPLAY_INPUT", "Expected bounded 320 × 288 packed video with known color.") }
        let file = try ArchiveLayout.descriptor()
        if let profile {
            guard profile == color else { throw Failure("REPLAY_CHANGED", "Color changed during replay capture.") }
        } else {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            let data = try encoder.encode(color)
            guard data.count <= ArchiveLayout.maxHeader, try file.offset() == 0 else { throw Failure.invalid }
            try withUnsafeBytes(of: UInt32(data.count).littleEndian) { try file.write(contentsOf: $0) }
            try file.write(contentsOf: data)
            profile = color
        }
        var packet = Data(capacity: ArchiveLayout.record)
        withUnsafeBytes(of: frame.time.value.littleEndian) { packet.append(contentsOf: $0) }
        withUnsafeBytes(of: frame.time.timescale.littleEndian) { packet.append(contentsOf: $0) }
        try withBytes(source, .readOnly) { base, stride in
            guard stride >= 640 else { throw Failure.invalid }
            for row in 0..<288 {
                packet.append((base + row * stride).assumingMemoryBound(to: UInt8.self), count: 640)
            }
        }
        try file.write(contentsOf: packet)
        count += 1
    }
}
