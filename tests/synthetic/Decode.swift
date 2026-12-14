import AVFoundation
import ImageIO

// Decode independently of the helper and its receipts.
func check(_ valid: Bool, _ what: String) {
    if !valid {
        FileHandle.standardError.write(Data("Unexpected \(what)\n".utf8))
        exit(1)
    }
}

func checkStripe(_ bytes: UnsafePointer<UInt8>, _ index: Int, scale: Int) {
    for column in 0..<10 {
        let value = bytes[(column * 16 + 8) * scale * 4]
        check(column == index % 10 ? value > 220 : value < 35, "stripe in frame \(index)")
    }
}

func jpeg(_ url: URL, index: Int) throws {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
        let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
        let context = CGContext(data: nil, width: 160, height: 144, bitsPerComponent: 8, bytesPerRow: 640,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
        let bytes = context.data
    else { throw CocoaError(.fileReadCorruptFile) }
    context.draw(image, in: CGRect(x: 0, y: 0, width: 160, height: 144))
    checkStripe(bytes.assumingMemoryBound(to: UInt8.self), index, scale: 1)
}

func movie(_ url: URL, frames: Int, audio: Bool) async throws {
    let asset = AVURLAsset(url: url)
    let tracks = try await asset.load(.tracks)
    check(tracks.count == (audio ? 2 : 1), "track count")
    for media in (audio ? [AVMediaType.video, .audio] : [.video]) {
        guard let track = tracks.first(where: { $0.mediaType == media }) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let format = try await track.load(.formatDescriptions)
        let video = media == .video
        check(format.first?.mediaSubType.rawValue == (video ? kCMVideoCodecType_H264 : kAudioFormatMPEG4AAC),
              "codec")
        let reader = try AVAssetReader(asset: asset)
        let settings: [String: Any] = video
            ? [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
            : [AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        reader.add(output)
        check(reader.startReading(), "reader start")
        var index = 0, crossings = 0, offset = 0
        var previous: Int16 = 0
        while let sample = output.copyNextSampleBuffer() {
            let expected = Double(index) / (video ? 60 : 48000)
            check(abs(sample.presentationTimeStamp.seconds - expected) < 0.001, "sample timestamp")
            if video {
                guard let pixels = sample.imageBuffer,
                    CVPixelBufferLockBaseAddress(pixels, .readOnly) == kCVReturnSuccess
                else { throw CocoaError(.fileReadCorruptFile) }
                defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
                check(CVPixelBufferGetWidth(pixels) == 1280 && CVPixelBufferGetHeight(pixels) == 1152, "8x scale")
                guard let bytes = CVPixelBufferGetBaseAddress(pixels) else { throw CocoaError(.fileReadCorruptFile) }
                let raw = bytes.assumingMemoryBound(to: UInt8.self)
                if index == 0 { offset = (0..<10).first { raw[($0 * 16 + 8) * 8 * 4] > 220 } ?? -1 }
                check(offset >= 0, "missing initial stripe")
                checkStripe(raw, index + offset, scale: 8)
                index += 1
            } else {
                guard let block = sample.dataBuffer else { throw CocoaError(.fileReadCorruptFile) }
                var values = [Int16](repeating: 0, count: sample.numSamples)
                check(CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: sample.numSamples * 2,
                                                 destination: &values) == noErr, "PCM data")
                for value in values {
                    if previous <= 0 && value > 0 { crossings += 1 }
                    previous = value
                }
                index += values.count
            }
        }
        check(reader.status == .completed, "decoder completion")
        if video {
            check(index == frames, "frame count")
        } else {
            check(abs(index - frames * 800) <= 1024, "audio duration")
            check(abs(Double(crossings) * 48000 / Double(index) - 1000) < 20, "tone frequency")
        }
    }
}

@main
enum Decode {
    static func main() async throws {
        let args = CommandLine.arguments
        let url = URL(fileURLWithPath: args[1])
        guard let count = Int(args[2]) else { exit(2) }
        if url.pathExtension == "jpg" { try jpeg(url, index: count) }
        else { try await movie(url, frames: count, audio: args[3] == "audio") }
    }
}
