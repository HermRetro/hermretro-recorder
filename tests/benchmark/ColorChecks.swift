import AVFoundation
import CoreImage
import CryptoKit

enum ColorChecks {
    static func checkMovie(at url: URL) async throws {
        var hash = SHA256()
        let frame = try Source(scene: .palette, width: 320, yuv: true).make(0, hash: &hash)
        let renderer = AccelerateRenderer()
        let movie = try Movie(url: url, width: 320, height: 288, sound: nil, durationMs: 1000,
                              renderer: renderer)
        guard try movie.append(frame) else { throw Failure.encoding }
        let ok = await withCheckedContinuation { continuation in movie.finish { continuation.resume(returning: $0) } }
        guard ok, let track = try await AVURLAsset(url: url).loadTracks(withMediaType: .video).first,
              let format = try await track.load(.formatDescriptions).first else { throw Failure.encoding }
        try CaptureColor.verifyOutput(format)
        try renderer.requireConversions(1)
    }

    static func run() throws {
        let renderer = AccelerateRenderer()
        let output = try surface(1280, 1152)
        let hd = kCVImageBufferYCbCrMatrix_ITU_R_709_2
        let sd = kCVImageBufferYCbCrMatrix_ITU_R_601_4
        let standard = kCVImageBufferTransferFunction_ITU_R_709_2
        let center = kCVImageBufferChromaLocation_Center

        func render(_ matrix: CFString?, _ transfer: CFString?, _ location: CFString?,
                    _ pair: [UInt8], _ expected: [Int]?) throws {
            let buffer = try surface(160, 144, kCVPixelFormatType_422YpCbCr8)
            if let matrix { CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, matrix, .shouldPropagate) }
            if let transfer { CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, transfer, .shouldPropagate) }
            if let location { CVBufferSetAttachment(buffer, kCVImageBufferChromaLocationTopFieldKey, location, .shouldPropagate) }
            CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
            try withBytes(buffer, []) { ptr, row in
                for y in 0..<144 {
                    for i in 0..<320 { ptr.storeBytes(of: pair[i % 4], toByteOffset: y * row + i, as: UInt8.self) }
                }
            }
            let frame = VideoFrame(image: CIImage(cvPixelBuffer: buffer), time: .zero, received: 0,
                                   subtype: kCVPixelFormatType_422YpCbCr8)
            let before = renderer.fallbackFrames
            try renderer.render(frame, into: output)
            guard renderer.fallbackFrames - before == (expected == nil ? 1 : 0) else { throw Failure.encoding }
            guard let expected else { return }
            try withBytes(output, .readOnly) { ptr, _ in
                for (i, code) in expected.enumerated() {
                    let actual = ptr.load(fromByteOffset: i / 3 * 32 + i % 3, as: UInt8.self)
                    guard abs(Int(actual) - code) <= 1 else {
                        throw Failure("COLOR_VECTOR", "Expected \(code), got \(actual) in channel \(i).")
                    }
                }
            }
        }

        // Independently evaluated video-range equations, in BGR order. Change
        // profiles on the same renderer to catch stale matrices and stale LUTs.
        let pair: [UInt8] = [96,90,176,130]
        try render(sd, standard, center, pair, [22,60,163,68,106,209])
        try render(hd, standard, center, pair, [19,67,172,65,114,219])
        try render(nil, standard, center, pair, nil)
        try render(hd, nil, center, pair, nil)
        try render(hd, standard, nil, pair, nil)
        try render(hd, standard, kCVImageBufferChromaLocation_Left, pair, nil)
        do {
            try renderer.requireConversions(6)
            throw Failure.encoding
        } catch let error as Failure where error.code == "ACCELERATE_COVERAGE" {
            guard error.message.contains("Accelerated 2, fallback 4") else { throw error }
        }
        for (y, smpte, srgb) in [(16,0,0), (24,10,3), (32,21,7), (64,58,40), (120,123,108), (200,215,209), (235,255,255)] {
            let gray: [UInt8] = [128,UInt8(y),128,UInt8(y)]
            try render(hd, kCVImageBufferTransferFunction_SMPTE_240M_1995, nil, gray, Array(repeating: smpte, count: 6))
            try render(sd, kCVImageBufferTransferFunction_sRGB, nil, gray, Array(repeating: srgb, count: 6))
        }
        try render(sd, standard, center, pair, [22,60,163,68,106,209])
    }
}
