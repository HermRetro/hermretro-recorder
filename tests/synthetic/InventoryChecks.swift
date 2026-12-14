import Foundation

// Pure checks. The fixture executable never links the hardware adapter.
enum InventoryChecks {
    static func run() throws {
        precondition(ChromaticFormat.supports(160, 144))
        precondition(ChromaticFormat.supports(320, 288))
        precondition(!ChromaticFormat.supports(320, 144))
        precondition(!ChromaticFormat.supports(4096, 2048))
        let player = USBIdentity(location: 0x01140000, vendor: 0x374e, product: 0x0101, instance: 1)
        precondition(player.matches(id: "0x1140000374e0101", label: Synthetic.label))
        let usb = USBIdentity(location: 0x12340000, vendor: 0x374e, product: 0x0101, instance: 1)
        let id = "0x12340000374e0101"
        precondition(usb.matches(id: id, label: Synthetic.label))
        precondition(!usb.matches(id: id, label: "Chromatic - Player 02"))
        precondition(!usb.matches(id: "0x12350000374e0101", label: Synthetic.label))
        precondition(!usb.matches(id: "default", label: Synthetic.label))

        let sound = AudioIdentity(instance: player.instance, uid: "same-serial-and-interface")
        let duplicate = AudioIdentity(instance: 2, uid: sound.uid)
        precondition(sound.belongs(to: player, among: [sound]))
        precondition(!duplicate.belongs(to: player, among: [duplicate]))
        precondition(!sound.belongs(to: player, among: [sound, duplicate]))

        let devices = FixtureDevices()
        let device = devices.discover()[0]
        let paired = try device.selecting(Synthetic.audio)
        let silent = try device.selecting(nil)
        precondition(Inventory([device]).contains(paired))
        precondition(!Inventory([device, device]).contains(paired))
        let replacement = Device(video: device.video, audio: device.audio, instance: 2, formats: [])
        precondition(!Inventory([replacement]).contains(silent))
        let other = Input(id: "mic-2", label: "Chromatic - Player 02", player: "02")
        let mismatch = Device(video: device.video, audio: other, instance: 1, formats: [])
        let rejected = try mismatch.selecting(other.id)
        precondition(!Inventory([mismatch]).contains(rejected))
        precondition(Inventory([mismatch]).contains(silent))
        let inventory = Inventory([device])
        let fields: Message = ["requestId": uuid(), "action": "connect", "previewFps": 60,
                               "inventoryId": inventory.describe(devices.permissions)["inventoryId"] as Any,
                               "selection": ["videoDeviceId": Synthetic.video, "audioDeviceId": Synthetic.audio]]
        devices.permissions["audio"] = "denied"
        precondition((try? inventory.select(fields, using: devices)) == nil)
        var muted = fields
        muted["selection"] = ["videoDeviceId": Synthetic.video]
        precondition((try? inventory.select(muted, using: devices)) == silent)
        devices.permissions["video"] = "denied"
        precondition((try? inventory.select(muted, using: devices)) == nil)
        devices.permissions = ["video": "authorized", "audio": "authorized"]
        precondition((try? inventory.select(fields, using: devices)) == paired)
    }
}
