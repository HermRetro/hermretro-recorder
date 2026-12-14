import Foundation

@main
enum Hardware {
    static func main() throws {
        let args = Array(CommandLine.arguments.dropFirst())
        if args == ["--version"] {
            print("hermretro-recorder \(recorderVersion) (protocol 1)")
            return
        }
        guard args == ["--stdio"] else { exit(2) }
        umask(0o077)
        let transport = Transport()
        transport.run(try Session(transport, devices: DeviceDiscovery(), stream: CaptureSession.init))
    }
}
