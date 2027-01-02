import Foundation

/// What the `--install-update` helper leaves for the copy it reopens when an installation did not
/// work out. Without it only `update.log` knew, and with automatic installation on the same build
/// was tried again at every check, closing the app each time.
enum UpdateFailureNote {
    struct Note: Equatable {
        let build: Int
        let version: String
    }

    static func url() -> URL {
        UpdateStager.updatesRootDirectory().appendingPathComponent(".failed")
    }

    static func write(build: Int, version: String) {
        try? FileManager.default.createDirectory(
            at: url().deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try? Data("\(build)\n\(version)\n".utf8).write(to: url())
    }

    static func read() -> Note? {
        guard let text = try? String(contentsOf: url(), encoding: .utf8) else { return nil }
        let lines = text.split(separator: "\n").map(String.init)
        guard lines.count == 2, let build = Int(lines[0]) else { return nil }
        return Note(build: build, version: lines[1])
    }

    static func clear() {
        try? FileManager.default.removeItem(at: url())
    }
}
