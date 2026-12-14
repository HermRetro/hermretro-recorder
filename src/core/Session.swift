import AVFoundation

typealias Reply = (Result<Message, Error>) -> Void

final class Session {
    let files: SessionFiles
    private let transport: Transport
    private let maxDurationMs: Int
    private var completions: [() -> Void] = []
    private var finishing = false
    private var pendingReceipt: Message?
    private let devices: DeviceProvider
    private let makeStream: () -> Stream
    private var inventory: Inventory?
    private var connection: Connection?
    private var lease: (id: String, frame: PublishedFrame)?
    private var screenshots = 0
    private var recordings = Set<String>()
    private var recording: Recording?
    private var receipt: Message?
    private var problem: Failure?

    init(_ transport: Transport, devices: DeviceProvider, maxDurationMs: Int = 600_000,
         stream: @escaping () -> Stream) throws {
        files = try SessionFiles()
        self.transport = transport
        self.maxDurationMs = maxDurationMs
        self.devices = devices
        makeStream = stream
        devices.observe { [weak self] id in
            self?.inventory = nil
            guard let current = self?.connection,
                current.selection.video.id == id || current.selection.audio?.id == id else { return }
            current.interrupt(Failure("DEVICE_CHANGED", "The selected Chromatic changed."))
        }
    }

    private func status(closed: Bool = false) -> Message {
        let current: Message? = recording?.status ?? receipt
        var value: Message = ["connection": closed ? "closed" : connection == nil ? "disconnected" : "connected",
                              "permissions": devices.permissions, "lastError": problem?.payload as Any,
                              "selection": connection?.selection.description as Any, "latestFrame": NSNull(),
                              "source": NSNull(), "recording": current as Any]
        if let connection {
            if connection.stopping { value["connection"] = "stopping" }
            connection.preview.describe(&value, audioCount: connection.feed.snapshot.audioCount)
        }
        return value
    }

    private func notify() {
        transport.send(["event": "status", "status": transport.identified(status())])
    }

    private func connect(_ request: Message, _ reply: @escaping Reply) throws {
        guard connection == nil, recording == nil, let inventory else { throw Failure.invalid }
        let selection = try inventory.select(request, using: devices)
        let preview = try Preview(files: files, fps: request.integer("previewFps"))
        let current = Connection(selection: selection, stream: makeStream(), preview: preview)
        connection = current
        problem = nil
        current.failed = { [weak self, weak current] failure in
            guard let self, let current, self.connection === current else { return }
            self.problem = failure
            self.disconnect("error") { self.notify() }
        }
        current.open { [weak self, weak current] failure in
            guard let self, let current, self.connection === current else { return }
            if let failure {
                self.connection = nil
                reply(.failure(failure))
            } else {
                reply(.success(self.status()))
            }
        }
    }

    func perform(_ request: Message, reply: @escaping Reply) throws {
        guard let action = request["action"] as? String else { throw Failure.invalid }
        switch action {
        case "request_permission":
            try request.requireKeys("media")
            guard let media = request["media"] as? String, ["video", "audio"].contains(media)
            else { throw Failure.invalid }
            devices.request(media) { reply(.success(self.status())) }
        case "connect":
            try connect(request, reply)
        case "stop_recording":
            try request.requireKeys()
            finish("stop") { reply(.success(self.status())) }
        case "disconnect", "close":
            try request.requireKeys()
            if action == "disconnect", lease != nil {
                throw Failure("FRAME_LEASED", "Release the current frame before disconnecting.")
            }
            disconnect(action) { reply(.success(self.status(closed: action == "close"))) }
        default:
            reply(.success(try handle(action, request)))
        }
    }

    private func handle(_ action: String, _ request: Message) throws -> Message {
        switch action {
        case "list":
            try request.requireKeys()
            let current = try Inventory(devices.discover())
            inventory = current
            return current.describe(devices.permissions)
        case "clock":
            try request.requireKeys()
            return ["clock": "system-uptime", "uptimeMs": uptime()]
        case "permission_status", "status":
            try request.requireKeys()
        case "live_frame":
            try request.requireKeys()
            guard let frame = connection?.preview.latest, lease == nil else {
                throw Failure("NO_VIDEO_FRAME", "No available frame.")
            }
            let id = uuid()
            lease = (id, frame)
            return frame.info.merging(["leaseId": id]) { _, new in new }
        case "release_frame":
            try request.requireKeys("leaseId")
            let id = try request.identifier("leaseId")
            guard id == lease?.id else { throw Failure.invalid }
            lease = nil
            return ["leaseId": id, "released": true]
        case "screenshot":
            try request.requireKeys()
            guard let frame = connection?.preview.latest, screenshots < Limits.screenshots else { throw Failure.invalid }
            let (_, info) = try files.image(frame.image, png: true)
            screenshots += 1
            return frame.info.merging(info) { _, new in new }
        case "start_recording":
            try request.requireKeys("captureId", "durationMs")
            let id = try request.identifier("captureId"), duration = try request.integer("durationMs")
            guard let connection, !connection.stopping, let frame = connection.preview.latest,
                recording == nil, recordings.count < Limits.recordings,
                !recordings.contains(id), (1000...maxDurationMs).contains(duration)
            else { throw Failure.invalid }
            #if RECORD_REPLAY
            guard recordings.isEmpty, duration <= 60_000 else { throw Failure.invalid }
            #endif
            #if RECORD_REPLAY || ACCELERATED_CAPTURE
            let renderer = AccelerateRenderer()
            #else
            let renderer = CoreImageRenderer()
            #endif
            let clip = try Recording(files, id, duration, image: frame.image,
                                     sound: connection.feed.snapshot.format, renderer: renderer)
            recording = clip
            recordings.insert(id)
            receipt = nil
            clip.start(first: { [weak self] in self?.notify() }) { [weak self] reason in
                self?.finish(reason) {}
            }
            connection.feed.attach(clip)
        default:
            throw Failure.invalid
        }
        return status()
    }

    private func finish(_ reason: String, _ done: @escaping () -> Void) {
        guard let clip = recording else { return done() }
        completions.append(done)
        guard !finishing else { return }
        finishing = true
        connection?.feed.attach(nil)
        clip.finish(reason) { [self] result in
            pendingReceipt = result
            publishIfReady()
        }
    }

    // Expiry may finish encoding while stopRunning is still in progress.
    // Do not claim release or a continuing stream until that race is resolved.
    private func publishIfReady() {
        guard var value = pendingReceipt, connection?.stopping != true else { return }
        pendingReceipt = nil
        // A device failure can arrive while a size stop is draining.
        if let problem, value["reason"] as? String == "limit", value["state"] as? String == "complete" {
            value["state"] = "partial"
            value["reason"] = "error"
            value["error"] = problem.payload
        }
        value["devicesReleased"] = connection == nil
        value["streamContinues"] = connection != nil
        recording = nil
        finishing = false
        receipt = value
        transport.send(transport.identified(["event": "recording_finished", "recording": value]))
        let callbacks = completions
        completions = []
        for callback in callbacks { callback() }
    }

    func disconnect(_ reason: String, _ done: @escaping () -> Void) {
        let drained = boundedTeardown(done)
        guard let connection else { return finish(reason, drained) }
        connection.stop {
            self.connection = nil
            self.publishIfReady()
            self.finish(reason, drained)
        }
        finish(reason) {}
    }
}
