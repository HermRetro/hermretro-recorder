import Foundation

// Foundation's temporaryDirectory can ignore TMPDIR on macOS. Only write
// beneath the private directory the parent will remove after this process exits.
func withTemporaryMovie<T>(_ body: (URL) async throws -> T) async throws -> T {
    let env = ProcessInfo.processInfo.environment
    var info = stat()
    guard let path = env["HERMRETRO_MOVIE_DIR"], path.hasPrefix("/"), !path.hasSuffix("/"),
          lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
          info.st_uid == getuid(), info.st_mode & 0o777 == 0o700 else {
        throw Failure("MOVIE_DIRECTORY", "Expected a private movie directory.")
    }
    let url = URL(fileURLWithPath: path, isDirectory: true).appendingPathComponent(uuid() + ".mp4")
    let result: T
    do {
        result = try await body(url)
    } catch {
        // The writer can fail before it creates a file.
        if unlink(url.path) != 0 && errno != ENOENT {
            throw Failure("MOVIE_CLEANUP", "Cannot remove movie (errno \(errno)) after \(error).")
        }
        throw error
    }

    // Let the synthetic tests inspect a finished movie before it disappears.
    if env["HERMRETRO_TEST_MOVIE_READY"] == "1" {
        FileHandle.standardError.write(Data("movie ready\n".utf8))
        _ = readLine()
    }
    guard unlink(url.path) == 0 else {
        throw Failure("MOVIE_CLEANUP", "Cannot remove movie (errno \(errno)).")
    }
    return result
}
