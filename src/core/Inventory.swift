import Foundation

struct Input: Equatable {
    let id: String
    let label: String
    let player: String
    var description: Message { ["deviceId": id, "label": label, "player": player] }
}

struct Device {
    let video: Input
    let audio: Input?
    let instance: UInt64
    let formats: [Message]

    func selecting(_ audioID: String?) throws -> Selection {
        if let audioID, audioID != audio?.id { throw Failure.invalid }
        return Selection(video: video, audio: audioID == nil ? nil : audio, instance: instance)
    }
}

struct Selection: Equatable {
    let video: Input
    let audio: Input?
    let instance: UInt64

    var description: Message {
        var fields: Message = ["player": video.player, "videoDeviceId": video.id, "videoLabel": video.label]
        if let audio {
            fields["audioDeviceId"] = audio.id
            fields["audioLabel"] = audio.label
        }
        return fields
    }
}

protocol DeviceProvider: AnyObject {
    var permissions: [String: String] { get }
    func request(_ media: String, completed: @escaping () -> Void)
    func discover() throws -> [Device]
    func observe(_ changed: @escaping (String) -> Void)
}

struct Inventory {
    private let id = uuid()
    private let issued = uptime()
    private let devices: [Device]
    private let omitted: Int

    init(_ found: [Device]) {
        // The viewer pairs by player. Do not offer ambiguous players or repeated identifiers.
        let players = Dictionary(grouping: found, by: { $0.video.player })
        let videos = Dictionary(grouping: found, by: { $0.video.id })
        let sounds = Dictionary(grouping: found.compactMap(\.audio), by: \.id)
        devices = Array(found.filter {
            players[$0.video.player]?.count == 1 && videos[$0.video.id]?.count == 1
        }.sorted { $0.video.player < $1.video.player }.prefix(4)).map { device in
            let paired = device.audio.flatMap { input in
                input.player == device.video.player && sounds[input.id]?.count == 1 ? input : nil
            }
            return Device(video: device.video, audio: paired, instance: device.instance, formats: device.formats)
        }
        omitted = min(1024, found.count) - devices.count
    }

    func describe(_ permissions: [String: String]) -> Message {
        func counts(_ shown: Int, _ omitted: Int) -> [String: Int] {
            ["total": shown + omitted, "unlabeled": 0, "unsupported": 0, "omitted": omitted]
        }
        let video = devices.map { $0.video.description.merging(["formats": Array($0.formats.prefix(32))]) { _, b in b } }
        let audio = devices.compactMap { $0.audio?.description }
        return ["inventoryId": id, "permissions": permissions, "videoDevices": video, "audioDevices": audio,
                "counts": ["video": counts(video.count, omitted), "audio": counts(audio.count, 0)]]
    }

    func select(_ request: Message, using provider: DeviceProvider) throws -> Selection {
        try request.requireKeys("inventoryId", "selection", "previewFps")
        guard try request.identifier("inventoryId") == id, uptime() - issued < 60000,
            (1...60).contains(try request.integer("previewFps")),
            let ids = request["selection"] as? [String: String],
            ids.keys.allSatisfy({ ["videoDeviceId", "audioDeviceId"].contains($0) }),
            let entry = devices.first(where: { $0.video.id == ids["videoDeviceId"] }),
            provider.permissions["video"] == "authorized",
            ids["audioDeviceId"] == nil || provider.permissions["audio"] == "authorized"
        else { throw Failure.invalid }
        let chosen = try entry.selecting(ids["audioDeviceId"])
        try chosen.validate(in: Inventory(provider.discover()))
        return chosen
    }

    func contains(_ selected: Selection) -> Bool {
        devices.contains { device in
            (try? device.selecting(selected.audio?.id)) == selected
        }
    }
}

extension Selection {
    func validate(in inventory: Inventory) throws {
        guard inventory.contains(self) else {
            throw Failure("DEVICE_CHANGED", "Refresh the Chromatic device list.")
        }
    }
}
