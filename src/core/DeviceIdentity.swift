import Foundation

// The AVFoundation UVC identifier must agree with an actual USB registry entry.
// Treat unknown ID layouts as unsupported, never infer a device from its name alone.
struct USBIdentity {
    let location: UInt32
    let vendor: UInt16
    let product: UInt16
    let instance: UInt64

    func matches(id: String, label: String) -> Bool {
        let player = Int(product) - 0x0100
        guard location != 0, vendor == 0x374e, (1...99).contains(player),
            label == String(format: "Chromatic - Player %02d", player)
        else { return false }
        return id.lowercased() == String(format: "0x%x%04x%04x", location, vendor, product)
    }
}

// Some macOS versions expose no AVFoundation links. Bind the driver UID to
// the USB product, serial and streaming interface on the camera's registry node.
// Even serials can repeat, so the complete UID must identify exactly one node.
struct AudioIdentity {
    let instance: UInt64
    let uid: String

    func belongs(to camera: USBIdentity, among devices: [AudioIdentity]) -> Bool {
        instance == camera.instance && devices.filter { $0.uid == uid }.count == 1
    }
}

// Both advertised Chromatic modes have a bounded 8x recording surface.
enum ChromaticFormat {
    static func supports(_ width: Int, _ height: Int) -> Bool {
        (width == 160 && height == 144) || (width == 320 && height == 288)
    }
}
