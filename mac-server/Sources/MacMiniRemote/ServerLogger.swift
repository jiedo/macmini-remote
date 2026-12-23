import Foundation
import os

/// Thread-safe rolling file logger for MacMiniRemote server.
/// Writes timestamped logs to `~/Library/Logs/MacMiniRemote/server-<port>.log`
/// with size-based rotation so crashes and disconnects can be diagnosed after the fact.
final class ServerLogger {
    enum Level: String {
        case debug = "DEBUG"
        case info = "INFO"
        case warn = "WARN"
        case error = "ERROR"
    }

    static let shared = ServerLogger()

    private let queue = DispatchQueue(label: "com.macminiremote.logger", qos: .utility)
    private let maxFileSize: UInt64 = 5 * 1024 * 1024 // 5 MB per file
    private let maxBackupCount = 3
    private let osLogger = Logger(subsystem: "com.example.macminiremote.server", category: "server")

    private var portLabel: String = "8765"
    private var fileHandle: FileHandle?
    private var currentFileSize: UInt64 = 0
    private let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()

    var logDirectoryURL: URL {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return home.appendingPathComponent("Library/Logs/MacMiniRemote", isDirectory: true)
    }

    var logFileURL: URL {
        queue.sync {
            logDirectoryURL.appendingPathComponent("server-\(portLabel).log")
        }
    }

    private init() {}

    deinit {
        try? fileHandle?.close()
    }

    /// Configures the log filename for the active server port (e.g. `server-8765.log`).
    func configure(port: String) {
        let sanitized = port.trimmingCharacters(in: .whitespacesAndNewlines)
        queue.sync {
            let nextPort = sanitized.isEmpty ? "8765" : sanitized
            if nextPort != portLabel || fileHandle == nil {
                try? fileHandle?.close()
                fileHandle = nil
                currentFileSize = 0
                portLabel = nextPort
                openLogFileLocked()
            }
        }
    }

    static func info(_ tag: String, _ message: String) {
        shared.write(level: .info, tag: tag, message: message)
    }

    static func warn(_ tag: String, _ message: String) {
        shared.write(level: .warn, tag: tag, message: message)
    }

    static func error(_ tag: String, _ message: String) {
        shared.write(level: .error, tag: tag, message: message)
    }

    static func debug(_ tag: String, _ message: String) {
        shared.write(level: .debug, tag: tag, message: message)
    }

    func flush() {
        queue.sync {
            try? fileHandle?.synchronize()
        }
    }

    private func write(level: Level, tag: String, message: String) {
        let now = Date()
        queue.async { [weak self] in
            guard let self else { return }
            let timestamp = self.dateFormatter.string(from: now)
            let line = "\(timestamp) [\(level.rawValue)] [\(tag)] \(message)\n"

            // Mirror to stdout for terminal launches and macOS unified logging
            fputs(line, stdout)
            fflush(stdout)
            switch level {
            case .debug:
                self.osLogger.debug("[\(tag, privacy: .public)] \(message, privacy: .public)")
            case .info:
                self.osLogger.info("[\(tag, privacy: .public)] \(message, privacy: .public)")
            case .warn:
                self.osLogger.warning("[\(tag, privacy: .public)] \(message, privacy: .public)")
            case .error:
                self.osLogger.error("[\(tag, privacy: .public)] \(message, privacy: .public)")
            }

            if self.fileHandle == nil {
                self.openLogFileLocked()
            }
            guard let data = line.data(using: .utf8) else { return }
            if self.currentFileSize + UInt64(data.count) > self.maxFileSize {
                self.rotateLogFilesLocked()
            }
            if let fh = self.fileHandle {
                do {
                    try fh.write(contentsOf: data)
                    self.currentFileSize += UInt64(data.count)
                } catch {
                    try? fh.close()
                    self.fileHandle = nil
                    self.openLogFileLocked()
                    if let reopened = self.fileHandle {
                        try? reopened.write(contentsOf: data)
                        self.currentFileSize += UInt64(data.count)
                    }
                }
            }
        }
    }

    private func currentLogURLLocked() -> URL {
        logDirectoryURL.appendingPathComponent("server-\(portLabel).log")
    }

    private func openLogFileLocked() {
        let fm = FileManager.default
        let dir = logDirectoryURL
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)

        let url = currentLogURLLocked()
        if !fm.fileExists(atPath: url.path) {
            fm.createFile(atPath: url.path, contents: nil)
        }
        guard let fh = try? FileHandle(forWritingTo: url) else {
            return
        }
        do {
            currentFileSize = try fh.seekToEnd()
            fileHandle = fh
        } catch {
            try? fh.close()
        }
    }

    private func rotateLogFilesLocked() {
        try? fileHandle?.close()
        fileHandle = nil
        currentFileSize = 0

        let fm = FileManager.default
        let base = currentLogURLLocked()
        if maxBackupCount > 0 {
            let oldest = URL(fileURLWithPath: "\(base.path).\(maxBackupCount)")
            try? fm.removeItem(at: oldest)
            if maxBackupCount > 1 {
                for idx in stride(from: maxBackupCount - 1, through: 1, by: -1) {
                    let src = URL(fileURLWithPath: "\(base.path).\(idx)")
                    let dst = URL(fileURLWithPath: "\(base.path).\(idx + 1)")
                    if fm.fileExists(atPath: src.path) {
                        try? fm.removeItem(at: dst)
                        try? fm.moveItem(at: src, to: dst)
                    }
                }
            }
            let firstBackup = URL(fileURLWithPath: "\(base.path).1")
            if fm.fileExists(atPath: base.path) {
                try? fm.removeItem(at: firstBackup)
                try? fm.moveItem(at: base, to: firstBackup)
            }
        }
        openLogFileLocked()
    }
}
