import CoreImage

// Run without a timer or H.264 encoder on shared CI hosts.
enum ScalerChecks {
    static func run() throws {
        for width in [160, 320] {
            let source = Source(scene: .noise, width: width, yuv: false)
            _ = try PixelFidelity.verify(PixelScaler(), source: source)
        }
        try ColorChecks.run()
        let packed = Source(scene: .scroll, width: 320, yuv: true)
        _ = try PixelFidelity.verify(PixelScaler(rec709: true), source: packed)
        let converted = try PixelFidelity.verify(AccelerateRenderer(), source: packed)
        guard let error = converted["maxChannelError"] as? Int, error <= 2 else {
            throw Failure("COLOR_MISMATCH", "The BT.601 fixture did not round-trip.")
        }

        let valid = try surface(160, 144)
        let output = try surface(1280, 1152)
        try reject(valid, valid)
        try reject(surface(160, 144, kCVPixelFormatType_422YpCbCr8), output)
        try reject(valid, surface(1280, 1152, kCVPixelFormatType_422YpCbCr8))
        try reject(surface(160, 145), surface(1280, 1160))
    }

    private static func reject(_ source: CVPixelBuffer, _ output: CVPixelBuffer) throws {
        do { try PixelScaler.expand(source, into: output) }
        catch let failure as Failure where failure.code == Failure.encoding.code { return }
        throw Failure("INVALID_SURFACE", "Scaler accepted a mismatched surface.")
    }
}
