import Accelerate
import CoreImage

// One instance per recording worker. Never reuse a conversion after a format change.
final class AccelerateRenderer: MovieRenderer {
    let rec709 = true
    private let fallback = CoreImageRenderer(rec709: true)
    private var conversion = vImage_YpCbCrToARGB()
    private var color: CaptureColor?
    private var lookup: [UInt8]?
    private var scratch: CVPixelBuffer?
    private(set) var converted = 0, fallbackFrames = 0, direct = 0

    func requireConversions(_ frames: Int) throws {
        guard converted == frames, fallbackFrames == 0, direct == 0 else {
            throw Failure("ACCELERATE_COVERAGE",
                          "Expected \(frames) conversions. Accelerated \(converted), fallback \(fallbackFrames), direct \(direct).")
        }
    }

    private func configure(_ next: CaptureColor) throws {
        if color == next { return }
        var range = vImage_YpCbCrPixelRange(Yp_bias: 16, CbCr_bias: 128, YpRangeMax: 235, CbCrRangeMax: 240,
                                           YpMax: 235, YpMin: 16, CbCrMax: 240, CbCrMin: 16)
        let matrix = next.matrix == kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String
            ? kvImage_YpCbCrToARGBMatrix_ITU_R_709_2 : kvImage_YpCbCrToARGBMatrix_ITU_R_601_4
        guard let matrix, vImageConvert_YpCbCrToARGB_GenerateConversion(matrix, &range, &conversion,
            kvImage422CbYpCrYp8, kvImageARGB8888, 0) == kvImageNoError else { throw Failure.encoding }
        lookup = next.table
        color = next
    }

    private func convert(_ source: CVPixelBuffer, _ profile: CaptureColor, into output: CVPixelBuffer) throws -> Bool {
        let w = CVPixelBufferGetWidth(source), h = CVPixelBufferGetHeight(source)
        guard ChromaticFormat.supports(w, h) else { return false }
        try configure(profile)
        if scratch.map({ CVPixelBufferGetWidth($0) }) != w { scratch = try surface(w, h) }
        guard let scratch else { throw Failure.encoding }
        var accepted = false
        try withBytes(source, .readOnly) { input, inputStride in
            guard inputStride >= w * 2 else { throw Failure.encoding }
            if profile.chroma == nil {
                for y in 0..<h {
                    let row = (input + y * inputStride).assumingMemoryBound(to: UInt8.self)
                    for x in stride(from: 0, to: w * 2, by: 4) where row[x+1] != row[x+3] { return }
                }
            }
            try withBytes(scratch, []) { dest, outputStride in
                var src = vImage_Buffer(data: input, height: UInt(h), width: UInt(w), rowBytes: inputStride)
                var dst = vImage_Buffer(data: dest, height: UInt(h), width: UInt(w), rowBytes: outputStride)
                guard vImageConvert_422CbYpCrYp8ToARGB8888(&src, &dst, &conversion, [3, 2, 1, 0], 255, 0) == kvImageNoError
                else { throw Failure.encoding }
                if let lookup {
                    for y in 0..<h {
                        let row = (dest + y * outputStride).assumingMemoryBound(to: UInt8.self)
                        for x in stride(from: 0, to: w * 4, by: 4) {
                            for c in 0..<3 { row[x+c] = lookup[Int(row[x+c])] }
                        }
                    }
                }
                accepted = true
            }
        }
        if accepted { try PixelScaler.expand(scratch, into: output) }
        return accepted
    }

    func render(_ frame: VideoFrame, into output: CVPixelBuffer) throws {
        if let source = frame.image.pixelBuffer {
            if let next = CaptureColor(source), try convert(source, next, into: output) {
                converted += 1
                return
            }
            if CVPixelBufferGetPixelFormatType(source) == kCVPixelFormatType_32BGRA,
                CVBufferCopyAttachment(source, kCVImageBufferICCProfileKey, nil) == nil,
                CVBufferCopyAttachment(source, kCVImageBufferTransferFunctionKey, nil) as? String == kCVImageBufferTransferFunction_ITU_R_709_2 as String,
                CVBufferCopyAttachment(source, kCVImageBufferColorPrimariesKey, nil) as? String == kCVImageBufferColorPrimaries_ITU_R_709_2 as String {
                try PixelScaler.expand(source, into: output)
                direct += 1
                return
            }
        }
        color = nil
        fallbackFrames += 1
        try fallback.render(frame, into: output)
    }
}
