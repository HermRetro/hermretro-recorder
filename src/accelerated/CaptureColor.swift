import AVFoundation

// A packed 2vuy row contains video-range Cb Y0 Cr Y1. Accept shared chroma
// for unlabelled pairs only when the device has doubled the luma samples.
struct CaptureColor: Equatable, Codable {
    let matrix: String
    let transfer: String
    let primaries: String
    let chroma: String?

    init?(_ buffer: CVPixelBuffer) {
        func tag(_ key: CFString) -> String? { CVBufferCopyAttachment(buffer, key, nil) as? String }
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_422YpCbCr8,
            let matrix = tag(kCVImageBufferYCbCrMatrixKey),
            [kCVImageBufferYCbCrMatrix_ITU_R_601_4, kCVImageBufferYCbCrMatrix_ITU_R_709_2].contains(matrix as CFString),
            let transfer = tag(kCVImageBufferTransferFunctionKey),
            [kCVImageBufferTransferFunction_ITU_R_709_2, kCVImageBufferTransferFunction_SMPTE_240M_1995,
             kCVImageBufferTransferFunction_sRGB].contains(transfer as CFString),
            let primaries = tag(kCVImageBufferColorPrimariesKey),
            primaries == kCVImageBufferColorPrimaries_ITU_R_709_2 as String,
            CVBufferCopyAttachment(buffer, kCVImageBufferICCProfileKey, nil) == nil
        else { return nil }
        let top = tag(kCVImageBufferChromaLocationTopFieldKey)
        let bottom = tag(kCVImageBufferChromaLocationBottomFieldKey)
        guard top == nil || top == kCVImageBufferChromaLocation_Center as String,
              bottom == nil || bottom == top else { return nil }
        self.matrix = matrix
        self.transfer = transfer
        self.primaries = primaries
        chroma = top
    }

    // Convert nonlinear RGB into the common recording space once per configuration.
    var table: [UInt8]? {
        if transfer == kCVImageBufferTransferFunction_ITU_R_709_2 as String { return nil }
        return (0...255).map { sample in
            let value = Double(sample) / 255
            let linear: Double
            if transfer == kCVImageBufferTransferFunction_sRGB as String {
                linear = value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
            } else {
                linear = value < 0.0912 ? value / 4 : pow((value + 0.1115) / 1.1115, 1 / 0.45)
            }
            let code = linear < 0.018 ? 4.5 * linear : 1.099 * pow(linear, 0.45) - 0.099
            return UInt8(clamping: Int((255 * code).rounded()))
        }
    }

    static func verifyOutput(_ description: CMFormatDescription) throws {
        for (key, expected) in [
            (kCMFormatDescriptionExtension_ColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_709_2),
            (kCMFormatDescriptionExtension_TransferFunction, kCVImageBufferTransferFunction_ITU_R_709_2),
            (kCMFormatDescriptionExtension_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        ] {
            guard CMFormatDescriptionGetExtension(description, extensionKey: key) as? String == expected as String
            else { throw Failure("COLOR_TAG", "Missing or incorrect Rec. 709 recording tags.") }
        }
    }
}
