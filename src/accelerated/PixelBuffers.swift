import CoreVideo

func surface(_ width: Int, _ height: Int, _ format: UInt32 = kCVPixelFormatType_32BGRA) throws -> CVPixelBuffer {
    var result: CVPixelBuffer?
    let attrs = [kCVPixelBufferBytesPerRowAlignmentKey: 4096] as CFDictionary
    guard CVPixelBufferCreate(nil, width, height, format, attrs, &result) == kCVReturnSuccess,
        let result else { throw Failure.encoding }
    return result
}

func withBytes(_ buffer: CVPixelBuffer, _ flags: CVPixelBufferLockFlags,
               _ body: (UnsafeMutableRawPointer, Int) throws -> Void) throws {
    guard CVPixelBufferLockBaseAddress(buffer, flags) == kCVReturnSuccess else { throw Failure.encoding }
    defer { CVPixelBufferUnlockBaseAddress(buffer, flags) }
    guard let base = CVPixelBufferGetBaseAddress(buffer) else { throw Failure.encoding }
    try body(base, CVPixelBufferGetBytesPerRow(buffer))
}
