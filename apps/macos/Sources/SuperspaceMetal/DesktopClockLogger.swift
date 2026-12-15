import Foundation
import Darwin
import SuperspaceCore

/// Local-only 6-clock telemetry JSONL logger writing sanitized `DesktopClockTelemetry` records to
/// `~/Library/Logs/Superspace/desktop-clocks.jsonl` with strict `0600` permissions, symlink refusal,
/// and bounded `2 MiB` rotation so disk usage never grows unbounded.
final class DesktopClockLogger: @unchecked Sendable {
    static let defaultMaxFileBytes: UInt64 = 2 * 1024 * 1024 // 2 MiB

    let logFileURL: URL
    let maxFileBytes: UInt64
    private let queue = DispatchQueue(label: "dev.superspace.desktop-clocks.logger", qos: .utility)

    static var defaultLogFileURL: URL {
        let base = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).appendingPathComponent("Library", isDirectory: true)
        return base
            .appendingPathComponent("Logs", isDirectory: true)
            .appendingPathComponent("Superspace", isDirectory: true)
            .appendingPathComponent("desktop-clocks.jsonl")
    }

    init(
        logFileURL: URL = DesktopClockLogger.defaultLogFileURL,
        maxFileBytes: UInt64 = DesktopClockLogger.defaultMaxFileBytes
    ) {
        self.logFileURL = logFileURL
        self.maxFileBytes = max(4096, maxFileBytes)
    }

    /// Asynchronously appends a sanitized 6-clock JSONL line (fire-and-forget, never blocks execution).
    func record(_ telemetry: DesktopClockTelemetry) {
        guard let line = telemetry.toJSONLine() else { return }
        queue.async { [logFileURL, maxFileBytes] in
            Self.appendLineSafely(line + "\n", to: logFileURL, maxFileBytes: maxFileBytes)
        }
    }

    private static func appendLineSafely(_ line: String, to fileURL: URL, maxFileBytes: UInt64) {
        let dirURL = fileURL.deletingLastPathComponent()
        var dirSt = stat()
        if lstat(dirURL.path, &dirSt) == 0 {
            guard (dirSt.st_mode & S_IFMT) == S_IFDIR, dirSt.st_uid == getuid() else { return }
        } else {
            do {
                try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
                _ = chmod(dirURL.path, 0o700)
            } catch {
                return
            }
            guard lstat(dirURL.path, &dirSt) == 0,
                  (dirSt.st_mode & S_IFMT) == S_IFDIR,
                  dirSt.st_uid == getuid() else {
                return
            }
        }

        // Refuse symlinks or non-regular files at the target log path.
        var fileSt = stat()
        if lstat(fileURL.path, &fileSt) == 0 {
            guard (fileSt.st_mode & S_IFMT) == S_IFREG, fileSt.st_uid == getuid() else { return }
            if UInt64(max(0, fileSt.st_size)) >= maxFileBytes {
                rotateLogFile(fileURL)
            }
        }

        let fd = Darwin.open(fileURL.path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return }
        defer { _ = Darwin.close(fd) }

        var fdSt = stat()
        guard fstat(fd, &fdSt) == 0,
              (fdSt.st_mode & S_IFMT) == S_IFREG,
              fdSt.st_uid == getuid() else {
            return
        }
        guard fchmod(fd, 0o600) == 0 else {
            return
        }

        let bytes = Array(line.utf8)
        bytes.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var written = 0
            while written < rawBuf.count {
                let n = Darwin.write(fd, base.advanced(by: written), rawBuf.count - written)
                if n > 0 {
                    written += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    break
                }
            }
        }
    }

    private static func rotateLogFile(_ fileURL: URL) {
        let backupURL = fileURL.appendingPathExtension("1")
        var backupSt = stat()
        if lstat(backupURL.path, &backupSt) == 0 {
            // Only replace if regular file owned by current user
            guard (backupSt.st_mode & S_IFMT) == S_IFREG, backupSt.st_uid == getuid() else {
                _ = Darwin.unlink(fileURL.path)
                return
            }
            _ = Darwin.unlink(backupURL.path)
        }
        _ = Darwin.rename(fileURL.path, backupURL.path)
        _ = chmod(backupURL.path, 0o600)
    }
}
