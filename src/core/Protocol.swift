import Foundation

typealias Message = [String: Any]

struct Failure: Error {
    let code: String
    let message: String

    init(_ code: String, _ message: String) {
        self.code = code
        self.message = message
    }

    var payload: Message { ["code": code, "message": message] }
    static let invalid = Failure("INVALID_REQUEST", "Invalid capture request.")
    static let encoding = Failure("ENCODING_FAILED", "Could not encode capture.")
}

enum Limits {
    static let preview = 1 << 20, screenshot = 2 << 20, recording = 128 << 20
    static let screenshots = 32, recordings = 2
    static let payload = [
        "maxDurationMs": 600_000, "maxRecordingBytes": recording, "maxRecordings": recordings,
        "maxScreenshots": screenshots, "maxScreenshotBytes": screenshot, "maxPreviewBytes": preview,
    ]
}

func uuid() -> String { UUID().uuidString.lowercased() }
func uptime() -> Double { ProcessInfo.processInfo.systemUptime * 1000 }

extension Dictionary where Key == String, Value == Any {
    func requireKeys(_ keys: String...) throws {
        guard Set(self.keys) == Set(keys + ["action", "requestId"]) else { throw Failure.invalid }
    }

    func identifier(_ key: String) throws -> String {
        guard let value = self[key] as? String, UUID(uuidString: value) != nil else { throw Failure.invalid }
        return value
    }

    func integer(_ key: String) throws -> Int {
        guard let number = self[key] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
            let value = number as? Int
        else { throw Failure.invalid }
        return value
    }
}

// One serial queue orders commands, media ticks and terminal events. Never buffer an unbounded line.
final class Transport {
    let sessionID = uuid()
    private var sequence = 0
    private var line = Data()
    private var pending: String?
    private var terminating = false
    private var signals: [DispatchSourceSignal] = []
    private let input = DispatchSource.makeReadSource(fileDescriptor: STDIN_FILENO, queue: .main)

    func identified(_ value: Message) -> Message {
        sequence += 1
        return value.merging(["sessionId": sessionID, "stateSequence": sequence]) { _, new in new }
    }

    func send(_ value: Message) {
        do {
            var data = try JSONSerialization.data(withJSONObject: value)
            guard data.count < 65536 else { exit(1) }
            data.append(10)
            try FileHandle.standardOutput.write(contentsOf: data)
        } catch { exit(1) }
    }

    func fatal() -> Never {
        send(["event": "fatal", "sessionId": sessionID, "devicesReleased": false,
              "error": Failure.invalid.payload])
        exit(1)
    }

    func run(_ session: Session) -> Never {
        send(identified(["event": "ready", "protocolVersion": 1, "platform": "macOS",
                         "sessionDir": session.files.directory.path, "limits": Limits.payload]))
        for number in [SIGTERM, SIGINT] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { self.shutdown(session, "signal") }
            source.activate()
            signals.append(source)
        }
        input.setEventHandler {
            var buffer = [UInt8](repeating: 0, count: 8192)
            let count = read(STDIN_FILENO, &buffer, buffer.count)
            if count < 0 && (errno == EINTR || errno == EAGAIN) { return }
            guard count >= 0 else { self.fatal() }
            if count == 0 {
                guard self.line.isEmpty else { self.fatal() }
                self.shutdown(session, "eof")
                return
            }
            for byte in buffer.prefix(count) {
                if byte == 10 {
                    autoreleasepool { self.respond(session) }
                    self.line.removeAll(keepingCapacity: true)
                } else {
                    guard self.line.count < 8191 else { self.fatal() }
                    self.line.append(byte)
                }
            }
        }
        input.activate()
        dispatchMain()
    }

    private func shutdown(_ session: Session, _ reason: String) {
        guard !terminating else { return }
        terminating = true
        input.cancel()
        session.disconnect(reason) {
            if let id = self.pending { self.reject(id, Failure("CANCELLED", "Capture session closed.")) }
            self.closed()
        }
    }

    private func respond(_ session: Session) {
        guard pending == nil, String(data: line, encoding: .utf8) != nil,
            let request = try? JSONSerialization.jsonObject(with: line) as? Message,
            let id = try? request.identifier("requestId")
        else { fatal() }
        pending = id
        do {
            try session.perform(request) { [weak self] result in
                guard let self, !self.terminating, self.pending == id else { return }
                switch result {
                case .success(let value):
                    self.pending = nil
                    self.send(["requestId": id, "ok": true, "result": self.identified(value)])
                    if request["action"] as? String == "close" { self.closed() }
                case .failure(let error):
                    self.reject(id, error as? Failure ?? .invalid)
                }
            }
        } catch {
            let failure = error as? Failure ?? Failure("CAPTURE_IO", "Capture file operation failed.")
            reject(id, failure)
        }
    }

    private func closed() -> Never {
        send(identified(["event": "closed", "devicesReleased": true]))
        exit(0)
    }

    private func reject(_ id: String, _ failure: Failure) {
        pending = nil
        send(identified(["requestId": id, "ok": false, "error": failure.payload]))
    }
}
