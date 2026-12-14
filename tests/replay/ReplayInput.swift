import AVFoundation
import CoreImage
import CryptoKit

struct ReplayInput {
    let data: Data
    let color: CaptureColor
    let offset: Int
    let times: [CMTime]
    let scenes: [String]
    let digest: String

    init(count: Int, durationMs: Int, generated: [Scene]?) throws {
        if let generated, generated.count != count { throw Failure.invalid }
        let file = try ArchiveLayout.descriptor()
        let size = try file.seekToEnd()
        guard (1...ArchiveLayout.maxFrames).contains(count), (1000...60000).contains(durationMs),
              size > 4, size <= count * ArchiveLayout.record + ArchiveLayout.maxHeader + 4,
              let address = mmap(nil, Int(size), PROT_READ, MAP_PRIVATE, file.fileDescriptor, 0),
              address != MAP_FAILED else { throw Failure.invalid }
        let bytes = Data(bytesNoCopy: address, count: Int(size), deallocator: .unmap)
        let start = 4 + Int(bytes.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) })
        guard start <= ArchiveLayout.maxHeader + 4, start + count * ArchiveLayout.record == bytes.count
        else { throw Failure.invalid }
        color = try JSONDecoder().decode(CaptureColor.self, from: bytes[4..<start])
        var timestamps = [CMTime](), labels = [String]()
        try bytes.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            for index in 0..<count {
                let pos = start + index * ArchiveLayout.record
                let value = raw.loadUnaligned(fromByteOffset: pos, as: Int64.self)
                let scale = raw.loadUnaligned(fromByteOffset: pos + 8, as: Int32.self)
                guard scale > 0, value >= 0 else { throw Failure.invalid }
                let time = CMTime(value: value, timescale: scale)
                if let last = timestamps.last {
                    guard time > last, (time - last).seconds <= 0.1,
                          (time - timestamps[0]).seconds * 1000 < Double(durationMs) else { throw Failure.invalid }
                }
                timestamps.append(time)
                let scene = generated?[index].rawValue ??
                    LabSync.scene { x, y in raw[pos + 12 + y * 1280 + x * 4 + 1] }
                labels.append(scene)
            }
        }
        data = bytes
        offset = start + 12
        times = timestamps
        scenes = labels
        digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    func frame(_ index: Int) throws -> VideoFrame {
        var target: CVPixelBuffer?
        let attrs = [kCVPixelBufferIOSurfacePropertiesKey: [:] as NSDictionary] as CFDictionary
        let format = kCVPixelFormatType_422YpCbCr8
        guard CVPixelBufferCreate(nil, 320, 288, format, attrs, &target) == kCVReturnSuccess, let target
        else { throw Failure.encoding }
        CVBufferSetAttachment(target, kCVImageBufferYCbCrMatrixKey, color.matrix as CFString, .shouldPropagate)
        CVBufferSetAttachment(target, kCVImageBufferTransferFunctionKey, color.transfer as CFString, .shouldPropagate)
        CVBufferSetAttachment(target, kCVImageBufferColorPrimariesKey, color.primaries as CFString, .shouldPropagate)
        if let chroma = color.chroma {
            CVBufferSetAttachment(target, kCVImageBufferChromaLocationTopFieldKey, chroma as CFString, .shouldPropagate)
        }
        guard CaptureColor(target) == color else { throw Failure.invalid }
        try withBytes(target, []) { base, stride in
            data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
                let src = bytes.baseAddress! + offset + index * ArchiveLayout.record
                for y in 0..<288 { memcpy(base + y * stride, src + y * 640, 640) }
            }
        }
        return VideoFrame(image: CIImage(cvPixelBuffer: target), time: times[index], received: uptime(), subtype: format)
    }
}

// Independent floating-point conversion of the original, uncompressed samples.
// Compare in the same Rec.709 code space as the decoded output.
struct ReferencePixels: PixelReference {
    let width = 320, height = 288
    let colors: [UInt32]

    init(_ input: ReplayInput, _ index: Int) {
        let hd = input.color.matrix == kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String
        let transfer = input.color.transfer
        func channel(_ value: Double) -> UInt32 {
            let v = min(1, max(0, value))
            if transfer == kCVImageBufferTransferFunction_ITU_R_709_2 as String { return UInt32((255*v).rounded()) }
            let linear: Double
            if transfer == kCVImageBufferTransferFunction_sRGB as String {
                linear = v <= 0.04045 ? v/12.92 : pow((v+0.055)/1.055, 2.4)
            } else {
                linear = v < 0.0912 ? v/4 : pow((v+0.1115)/1.1115, 1/0.45)
            }
            let out = linear < 0.018 ? 4.5*linear : 1.099*pow(linear,0.45)-0.099
            return UInt32((255*out).rounded())
        }
        var result = [UInt32]()
        result.reserveCapacity(320*288)
        let kr = hd ? 0.2126 : 0.299, kb = hd ? 0.0722 : 0.114
        input.data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            let start = input.offset + index * ArchiveLayout.record
            for i in stride(from: start, to: start + ArchiveLayout.pixels, by: 4) {
                let blue = (Double(bytes[i])-128) * (1-kb) / 112
                let red = (Double(bytes[i+2])-128) * (1-kr) / 112
                for j in [1,3] {
                    let y = (Double(bytes[i+j])-16)/219
                    let green = y - (kb*blue + kr*red)/(1-kr-kb)
                    let rgb = channel(y+blue) | (channel(green) << 8) | (channel(y+red) << 16)
                    result.append(0xff000000 | rgb)
                }
            }
        }
        colors = result
    }

    func expected(_ x: Int, _ y: Int, _ frame: Int) -> UInt32 { colors[y * width + x] }
}
