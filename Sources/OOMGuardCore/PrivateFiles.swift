import Darwin
import Foundation

/// The state directory holds the command lines of the user's jobs, so only the owner may read
/// it, whatever the umask of the process that starts the guard.
public enum PrivateFiles {
    /// Creates `path` if needed. Afterwards only the owner can enter it.
    public static func directory(_ path: String) {
        try? FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        chmod(path, 0o700)
    }

    /// Opens `path` for appending. Afterwards only the owner can read it, also if it existed.
    public static func append(_ path: String) -> UnsafeMutablePointer<FILE>? {
        let descriptor = open(path, O_WRONLY | O_APPEND | O_CREAT, 0o600)
        guard descriptor >= 0 else { return nil }
        fchmod(descriptor, 0o600)
        return fdopen(descriptor, "a")
    }

    /// Puts `data` at `path` in one step: it writes a new file beside `path` and renames it
    /// over the old one. A reader gets the whole old file or the whole new one.
    @discardableResult
    public static func replace(_ path: String, with data: Data) -> Bool {
        let new = path + ".new"
        let descriptor = open(new, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        guard descriptor >= 0 else { return false }
        fchmod(descriptor, 0o600)
        let written = data.withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
        close(descriptor)
        guard written == data.count, rename(new, path) == 0 else {
            unlink(new)
            return false
        }
        return true
    }
}
