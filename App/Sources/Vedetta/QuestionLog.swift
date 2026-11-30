import Foundation

/// Local trace of every AskUserQuestion answered through the notch:
/// arrival, picks, submit, dismissals with the event that caused them, and
/// whether the reply reached the hook. Metadata only (session prefix,
/// counts, event names), never question or answer text. It exists because
/// a lost answer leaves nothing behind otherwise.
/// File: ~/.vedetta/logs/questions.log, rotated to .1 past 512 KB.
enum QuestionLog {
    private static let queue = DispatchQueue(label: "app.vedetta.questionlog")
    private static let limit = 512 * 1024

    static let url = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".vedetta/logs/questions.log")

    static func note(_ event: String, session: String, _ detail: String = "") {
        let stamp = ISO8601DateFormatter.string(
            from: Date(), timeZone: .current,
            formatOptions: [.withInternetDateTime, .withFractionalSeconds]
        )
        let line = "\(stamp) \(event) \(session.prefix(8))\(detail.isEmpty ? "" : " " + detail)\n"
        queue.async { append(line) }
    }

    private static func append(_ line: String) {
        let manager = FileManager.default
        try? manager.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        if let size = (try? manager.attributesOfItem(atPath: url.path))?[.size] as? Int,
           size > limit {
            let rotated = url.appendingPathExtension("1")
            try? manager.removeItem(at: rotated)
            try? manager.moveItem(at: url, to: rotated)
        }
        guard let data = line.data(using: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: url)
        }
    }
}
