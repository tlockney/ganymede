import Foundation
import os

/// The UI tests' log file. It appends, so a relaunch keeps the lines from
/// before it.
final class KernelTraceFile {
    private let handle: FileHandle

    /// Nil when `url` can't be created or opened.
    init?(url: URL) {
        if !FileManager.default.fileExists(atPath: url.path) {
            _ = FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        guard let handle = try? FileHandle(forWritingTo: url) else { return nil }
        _ = try? handle.seekToEnd()
        self.handle = handle
    }

    func write(_ line: String) {
        let stamp = String(format: "%.3f", Date().timeIntervalSince1970)
        // Test diagnostics only, so a failed write is ignored.
        try? handle.write(contentsOf: Data("\(stamp) \(line)\n".utf8))
    }
}

/// What happens between `AppKernels` and its kernel page, so a cell that
/// stays running shows which step stopped (#1249): in the unified log
/// (category `kernel`), and under `-UITesting` in the file
/// `--uitest-kernel-log` names. A line names steps and kernels, never
/// content, code, output, parameters, paths or tokens. A message's line
/// also names its type in that file and in `onTrace`, not in the unified
/// log alone (`wantsType`).
@MainActor
enum KernelTrace {
    private static let osLog = OSLog(subsystem: "com.ganymede-server.Ganymede", category: "kernel")
    private static let logger = Logger(osLog)

    #if DEBUG
    /// The UI tests' log, kept open; nil outside `-UITesting`.
    private static let file: KernelTraceFile? = UITestHarness.active?.kernelLog.flatMap {
        KernelTraceFile(url: $0)
    }
    #else
    private static let file: KernelTraceFile? = nil
    #endif

    /// A step of the page's life. `hook` is `AppKernels.onTrace`.
    static func page(_ line: String, hook: ((String) -> Void)?) {
        logger.notice("\(line, privacy: .public)")
        write(line)
        hook?(line)
    }

    /// A step of one message, too frequent to keep in the unified log.
    static func message(_ line: String, hook: ((String) -> Void)?) {
        logger.debug("\(line, privacy: .public)")
        write(line)
        hook?(line)
    }

    /// Whether anyone would see a message's line, so it isn't built for no one.
    static func wantsMessages(hook: ((String) -> Void)?) -> Bool {
        hook != nil || file != nil || osLog.isEnabled(type: .debug)
    }

    /// Whether a message's line names its Jupyter type. That takes parsing
    /// its JSON, which may be megabytes of output, so not for the unified
    /// log alone.
    static func wantsType(hook: ((String) -> Void)?) -> Bool {
        hook != nil || file != nil
    }

    /// A message as its lines name it. `json` is the Jupyter message, of
    /// which only `header.msg_type` is read; nil leaves the type out.
    nonisolated static func describe(
        op: String, kernel: String, run: Int?, channel: String?, json: String?
    ) -> String {
        var parts = [word(op), "kernel=\(word(kernel))"]
        if let run { parts.append("run=\(run)") }
        if let channel { parts.append("channel=\(word(channel))") }
        if let json,
           let object = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
           let header = object["header"] as? [String: Any],
           let type = header["msg_type"] as? String {
            parts.append("type=\(word(type))")
        }
        return parts.joined(separator: " ")
    }

    /// `text` as one short word: these names come from outside the app.
    private nonisolated static func word(_ text: String) -> String {
        String(text.prefix(64).filter { $0.isLetter || $0.isNumber || "_-.".contains($0) })
    }

    private static func write(_ line: String) {
        file?.write(line)
    }
}
