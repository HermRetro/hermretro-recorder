import AVFoundation
import CoreAudio
import IOKit

final class DeviceDiscovery: DeviceProvider {
    private var observers: [NSObjectProtocol] = []

    var permissions: [String: String] {
        ["video": permission(.video), "audio": permission(.audio)]
    }

    private func permission(_ type: AVMediaType) -> String {
        switch AVCaptureDevice.authorizationStatus(for: type) {
        case .authorized: return "authorized"
        case .notDetermined: return "not_determined"
        case .denied: return "denied"
        default: return "restricted"
        }
    }

    func request(_ media: String, completed: @escaping () -> Void) {
        let type: AVMediaType = media == "video" ? .video : .audio
        guard permission(type) == "not_determined" else { return completed() }
        AVCaptureDevice.requestAccess(for: type) { _ in
            DispatchQueue.main.async { completed() }
        }
    }

    func observe(_ changed: @escaping (String) -> Void) {
        for name in [AVCaptureDevice.wasConnectedNotification, AVCaptureDevice.wasDisconnectedNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { note in
                guard let device = note.object as? AVCaptureDevice,
                    device.localizedName.hasPrefix("Chromatic - Player ") ||
                    device.localizedName.hasPrefix("Microphone (Chromatic - Player ")
                else { return }
                changed(device.uniqueID)
            })
        }
    }

    deinit { for token in observers { NotificationCenter.default.removeObserver(token) } }

    func discover() throws -> [Device] {
        guard permission(.video) == "authorized" else { throw Failure("VIDEO_ACCESS", "Camera access is required.") }
        let (registry, sounds) = try usbDevices()
        let external: AVCaptureDevice.DeviceType
        if #available(macOS 14, *) { external = .external } else { external = .externalUnknown }
        let session = AVCaptureDevice.DiscoverySession(deviceTypes: [external], mediaType: .video, position: .unspecified)
        return session.devices.compactMap { camera in
            let id = camera.uniqueID, label = camera.localizedName
            let matches = registry.filter { $0.matches(id: id, label: label) }
            guard matches.count == 1, let usb = matches.first, camera.isConnected else { return nil }
            let video = Input(id: id, label: label, player: String(label.suffix(2)))
            let formats: [Message] = camera.formats.flatMap { format -> [Message] in
                let size = format.formatDescription.dimensions
                guard (1...4096).contains(size.width), (1...4096).contains(size.height) else { return [] }
                return format.videoSupportedFrameRateRanges.compactMap { range in
                    guard range.minFrameRate > 0, range.minFrameRate <= range.maxFrameRate,
                        range.maxFrameRate <= 1000 else { return nil }
                    return ["width": size.width, "height": size.height, "minFps": range.minFrameRate,
                            "maxFps": range.maxFrameRate]
                }
            }
            return Device(video: video, audio: pairedAudio(camera, video, usb, sounds), instance: usb.instance, formats: formats)
        }
    }

    private func pairedAudio(_ camera: AVCaptureDevice, _ video: Input, _ usb: USBIdentity,
                             _ sounds: [AudioIdentity]) -> Input? {
        guard permission(.audio) == "authorized" else { return nil }
        let linked = camera.linkedDevices.filter { $0.hasMediaType(.audio) }
        let candidates: [AVCaptureDevice]
        if linked.isEmpty {
            let ids = sounds.filter { $0.belongs(to: usb, among: sounds) }
            candidates = ids.compactMap { AVCaptureDevice(uniqueID: $0.uid) }
        } else {
            candidates = linked
        }
        let links = candidates.filter {
            $0.isConnected && $0.hasMediaType(.audio) && $0.transportType == kAudioDeviceTransportTypeUSB
                && ($0.localizedName == video.label || $0.localizedName == "Microphone (\(video.label))")
                && !$0.uniqueID.isEmpty && $0.uniqueID.utf16.count <= 256
                && !["default", "communications"].contains($0.uniqueID)
        }
        guard links.count == 1, let mic = links.first else { return nil }
        return Input(id: mic.uniqueID, label: mic.localizedName, player: video.player)
    }

    private func usbDevices() throws -> ([USBIdentity], [AudioIdentity]) {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostDevice"), &iterator)
            == KERN_SUCCESS else { throw Failure("USB_UNAVAILABLE", "Could not read USB device identities.") }
        defer { IOObjectRelease(iterator) }
        var found: [USBIdentity] = [], sounds: [AudioIdentity] = []
        while true {
            let device = IOIteratorNext(iterator)
            guard device != 0 else { break }
            defer { IOObjectRelease(device) }
            func number(_ key: String) -> NSNumber? {
                IORegistryEntryCreateCFProperty(device, key as CFString, nil, 0)?.takeRetainedValue() as? NSNumber
            }
            var instance: UInt64 = 0
            guard let vendor = number("idVendor")?.uint16Value, vendor == 0x374e,
                let product = number("idProduct")?.uint16Value, let location = number("locationID")?.uint32Value,
                IORegistryEntryGetRegistryEntryID(device, &instance) == KERN_SUCCESS else { continue }
            sounds += audioIdentities(device, instance: instance)
            found.append(USBIdentity(location: location, vendor: vendor, product: product, instance: instance))
        }
        return (found, sounds)
    }

    private func audioIdentities(_ device: io_registry_entry_t, instance: UInt64) -> [AudioIdentity] {
        func text(_ key: String) -> String? {
            IORegistryEntryCreateCFProperty(device, key as CFString, nil, 0)?.takeRetainedValue() as? String
        }
        var children: io_iterator_t = 0
        guard text("USB Vendor Name") == "ModRetro", let name = text("USB Product Name"),
            let serial = text("USB Serial Number"), !serial.isEmpty, !serial.contains(":"),
            IORegistryEntryGetChildIterator(device, kIOServicePlane, &children) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(children) }
        var result: [AudioIdentity] = []
        while true {
            let child = IOIteratorNext(children)
            guard child != 0 else { break }
            defer { IOObjectRelease(child) }
            func value(_ key: String) -> Int? {
                IORegistryEntryCreateCFProperty(child, key as CFString, nil, 0)?.takeRetainedValue() as? Int
            }
            guard value("bInterfaceClass") == 1, value("bInterfaceSubClass") == 2,
                let number = value("bInterfaceNumber") else { continue }
            let uid = "AppleUSBAudioEngine:ModRetro:\(name):\(serial):\(number)"
            result.append(AudioIdentity(instance: instance, uid: uid))
        }
        return result
    }
}
