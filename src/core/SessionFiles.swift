import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

struct SessionFiles {
    let directory: URL

    init() throws {
        // Foundation can shorten /private/var to /var. Node validates the POSIX realpath.
        guard let rootPath = ProcessInfo.processInfo.environment["TMPDIR"],
            let resolved = realpath(rootPath, nil)
        else {
            throw Failure("SESSION_DIRECTORY", "Cannot resolve the temporary directory.")
        }
        defer { free(resolved) }
        let root = URL(fileURLWithPath: String(cString: resolved))
        directory = root.appendingPathComponent("chromatic-native-capture-" + uuid())
        guard mkdir(directory.path, 0o700) == 0 else {
            throw Failure("SESSION_DIRECTORY", "Cannot create private capture directory.")
        }
    }

    func newFile(_ ext: String) -> URL { directory.appendingPathComponent(uuid() + "." + ext) }

    func receipt(_ url: URL, limit: Int) throws -> Message {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var count = 0, hash = SHA256()
        while let data = try file.read(upToCount: 65536), !data.isEmpty {
            count += data.count
            guard count <= limit else { throw Failure.encoding }
            hash.update(data: data)
        }
        guard count > 0 else { throw Failure.encoding }
        return ["basename": url.lastPathComponent, "bytes": count,
                "sha256": hash.finalize().map { String(format: "%02x", $0) }.joined()]
    }

    func image(_ image: CGImage, png: Bool, encoded: () -> Void = {}) throws -> (URL, Message) {
        let data = NSMutableData()
        let type = png ? UTType.png : UTType.jpeg
        guard let encoder = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil)
        else { throw Failure.encoding }
        CGImageDestinationAddImage(encoder, image, nil)
        guard CGImageDestinationFinalize(encoder) else { throw Failure.encoding }
        encoded()
        let url = newFile(png ? "png" : "jpg")
        try (data as Data).write(to: url, options: .withoutOverwriting)
        do {
            var info = try receipt(url, limit: png ? Limits.screenshot : Limits.preview)
            info["format"] = png ? "png" : "jpeg"
            info["width"] = image.width
            info["height"] = image.height
            return (url, info)
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }
}
