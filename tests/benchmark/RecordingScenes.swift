import AVFoundation
import CoreImage
import CryptoKit

enum Scene: String, CaseIterable {
    case title, scroll, sprites, menu, palette, transitions, particles, noise, mixed, objects, stress

    private static let sequence: [Scene] = [.title, .scroll, .sprites, .menu, .palette, .transitions, .particles]

    static func mixedScene(_ frame: Int) -> Scene { sequence[(frame / 120) % sequence.count] }

    func color(_ x: Int, _ y: Int, _ frame: Int) -> Int {
        switch self {
        case .title:
            if (40..<104).contains(y) { return (x / 8 + y / 8) % 2 + 2 }
            return (x + y) % 31 == 0 ? 1 : 0
        case .scroll:
            return ((x + frame) / 8 ^ (y + frame / 2) / 8) & 7
        case .sprites:
            return (x + frame) % 48 < 9 && (y + frame / 3) % 32 < 11 ? 3 : (y / 16) & 1
        case .menu:
            let line = (y / 10) % 8 == frame / 9 % 8
            let ink = x % 6 < 5 && y % 10 < 7 && ((x ^ y) & 2) == 0
            return ink ? 1 : (line ? 4 : 0)
        case .palette:
            return (frame + x / 16 + y / 18) & 7
        case .transitions:
            return x < (frame % 40) * 4 ? 7 : (y / 4) & 3
        case .particles:
            return (x * 13 + y * 29 + frame * 7) % 47 < 3 ? (x ^ frame) & 7 : 0
        case .objects, .stress:
            // Capture Lab-like sparse objects and scrolling high-contrast tiles.
            let lane = y / 8
            let actor = (frame * (1 + lane % 4) + lane * 31) & 255
            if abs(x - actor) < 3 && y % 8 < 5 { return 3 }
            let column = self == .stress ? x + 3 * frame : x
            let tile = column / 8 + lane
            if self == .objects && tile % 2 == 0 { return 0 }
            if (column + y * 3) % 8 == 0 { return 1 }
            return self == .stress ? 2 + tile % 4 : 0
        case .noise:
            var n = UInt32(truncatingIfNeeded: frame * 23040 + y * 160 + x)
            n = (n ^ (n >> 16)) &* 0x45d9f3b
            n = (n ^ (n >> 16)) &* 0x45d9f3b
            return Int(n >> 29)
        case .mixed:
            return Self.mixedScene(frame).color(x, y, frame)
        }
    }
}

// Each pair shares chroma. Keep the expected RGB independent of both renderers.
struct Source {
    let scene: Scene
    let width: Int
    let yuv: Bool
    var height: Int { width * 9 / 10 }
    var format: UInt32 { yuv ? kCVPixelFormatType_422YpCbCr8 : kCVPixelFormatType_32BGRA }
    private static let colors: [UInt32] = [
        0xff000000, 0xffffffff, 0xff087050, 0xffff2040, 0xff2038f8, 0xfff8d820, 0xff00f0e0, 0xffc830d0,
    ]
    // Video-range BT.601, packed Cb Y Cr Y in little-endian memory.
    private static let pairs = colors.map(packedPair)

    private static func packedPair(_ color: UInt32) -> UInt32 {
        let r = Double((color >> 16) & 255), g = Double((color >> 8) & 255), b = Double(color & 255)
        let y = UInt32((16 + 0.257 * r + 0.504 * g + 0.098 * b).rounded())
        let u = UInt32((128 - 0.148 * r - 0.291 * g + 0.439 * b).rounded())
        let v = UInt32((128 + 0.439 * r - 0.368 * g - 0.071 * b).rounded())
        let low = u | (y << 8)
        let high = v | (y << 8)
        return low | (high << 16)
    }

    func expected(_ x: Int, _ y: Int, _ frame: Int) -> UInt32 {
        let step = width / 160
        return Self.colors[scene.color(x / step, y / step, frame)]
    }

    func make(_ index: Int, hash: inout SHA256) throws -> VideoFrame {
        let buffer = try surface(width, height, format)
        if yuv {
            CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_601_4, .shouldPropagate)
            CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
            CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
        }
        let step = width / 160
        let words = yuv ? width / 2 : width
        let palette = yuv ? Self.pairs : Self.colors
        try withBytes(buffer, []) { base, stride in
            for y in 0..<height {
                let row = base.advanced(by: y * stride).assumingMemoryBound(to: UInt32.self)
                for x in 0..<words {
                    row[x] = palette[scene.color(x * (yuv ? 2 : 1) / step, y / step, index)]
                }
                hash.update(bufferPointer: UnsafeRawBufferPointer(start: row, count: words * 4))
            }
        }
        let image = CIImage(cvPixelBuffer: buffer)
        return VideoFrame(image: image, time: CMTime(value: Int64(index), timescale: 60),
                          received: uptime(), subtype: format)
    }
}
