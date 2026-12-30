import Foundation

/// Apps that show another computer's screen and run their OWN key repeat from the key-down and
/// key-up events they receive (macOS repeat never reaches the guest). A release they miss
/// repeats the key for as long as the owner keeps typing. Only a viewer seen doing it is listed.
enum RemoteViewerApps {
    private static let bundleIDs: Set<String> = ["io.github.lee-xeo.claude-cage"]

    static func repeatsKeysItself(_ bundleID: String?) -> Bool {
        bundleID.map(bundleIDs.contains) ?? false
    }
}
