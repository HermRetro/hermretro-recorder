import Accelerate
import AVFoundation

// A test-only alternative to the writer's implicit BGRA to 4:2:0 conversion.
// The writer owns both destination planes. Only the BGRA scratch surface is reused.
final class NV12Trial {
    private var conversion = vImage_ARGBToYpCbCr()
    private(set) var checkedFrames = 0
    let rgb: CVPixelBuffer
    static let format = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange

    init() throws {
        rgb = try surface(2560, 2304)
        var range = vImage_YpCbCrPixelRange(Yp_bias: 16, CbCr_bias: 128, YpRangeMax: 235, CbCrRangeMax: 240,
                                           YpMax: 235, YpMin: 16, CbCrMax: 240, CbCrMin: 16)
        guard vImageConvert_ARGBToYpCbCr_GenerateConversion(kvImage_ARGBToYpCbCrMatrix_ITU_R_709_2,
            &range, &conversion, kvImageARGB8888, kvImage420Yp8_CbCr8, 0) == kvImageNoError
        else { throw Failure.encoding }
    }

    func write(_ dest: CVPixelBuffer, verify: Bool) throws {
        guard CVPixelBufferGetPixelFormatType(dest) == Self.format, CVPixelBufferGetPlaneCount(dest) == 2,
              CVPixelBufferLockBaseAddress(dest, []) == kCVReturnSuccess else { throw Failure.encoding }
        defer { CVPixelBufferUnlockBaseAddress(dest, []) }
        func plane(_ i: Int) throws -> vImage_Buffer {
            let w = CVPixelBufferGetWidthOfPlane(dest, i), h = CVPixelBufferGetHeightOfPlane(dest, i)
            let stride = CVPixelBufferGetBytesPerRowOfPlane(dest, i)
            guard w == 2560 >> i, h == 2304 >> i, stride >= 2560,
                  let data = CVPixelBufferGetBaseAddressOfPlane(dest, i) else { throw Failure.encoding }
            return vImage_Buffer(data: data, height: UInt(h), width: UInt(w), rowBytes: stride)
        }
        var y = try plane(0), uv = try plane(1)
        try withBytes(rgb, .readOnly) { data, stride in
            var src = vImage_Buffer(data: data, height: 2304, width: 2560, rowBytes: stride)
            guard vImageConvert_ARGB8888To420Yp8_CbCr8(&src, &y, &uv, &conversion, [3, 2, 1, 0], 0) == kvImageNoError
            else { throw Failure.encoding }
            if verify {
                try Self.check(src, y, uv)
                checkedFrames += 1
            }
        }
        CVBufferSetAttachment(dest, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
    }

    // A nearest-neighbor 8x block has one luma and one chroma pair throughout.
    // Check all active bytes against an independent floating-point calculation.
    private static func check(_ src: vImage_Buffer, _ y: vImage_Buffer, _ uv: vImage_Buffer) throws {
        for row in stride(from: 0, to: 2304, by: 8) {
            for x in stride(from: 0, to: 2560, by: 8) {
                let p = (src.data + row * src.rowBytes + x * 4).assumingMemoryBound(to: UInt8.self)
                let r = Double(p[2]), g = Double(p[1]), b = Double(p[0])
                let luma = 0.2126*r + 0.7152*g + 0.0722*b
                let yy = Int((16 + 219*luma/255).rounded())
                let cb = Int((128 + (b-luma)*112/(255*0.9278)).rounded())
                let cr = Int((128 + (r-luma)*112/(255*0.7874)).rounded())
                for line in 0..<8 {
                    let values = (y.data + (row + line)*y.rowBytes + x).assumingMemoryBound(to: UInt8.self)
                    for i in 0..<8 where abs(Int(values[i])-yy) > 1 { throw Failure.encoding }
                }
                for line in 0..<4 {
                    let pairs = (uv.data + (row/2 + line)*uv.rowBytes + x).assumingMemoryBound(to: UInt8.self)
                    for i in 0..<4 {
                        guard abs(Int(pairs[i*2])-cb) <= 1, abs(Int(pairs[i*2+1])-cr) <= 1 else { throw Failure.encoding }
                    }
                }
            }
        }
    }
}
