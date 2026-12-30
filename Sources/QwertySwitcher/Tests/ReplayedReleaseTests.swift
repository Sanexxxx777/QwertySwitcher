#if DEBUG
import CoreGraphics
import Foundation

/// 30.12.2026, stray spaces in Cage: a key replayed after a rewrite is released twice there,
/// and only there (`KeyboardMonitor.noteReplayedDown`).
enum ReplayedReleaseTests {
    private static let cage = "io.github.lee-xeo.claude-cage"

    static func run() {
        TestRunner.section("Replayed key is released twice in Cage")
        /// Runs `keys` against a monitor in `app` and returns what was posted: "d49", "u49", "u49*" (* = ours).
        func posted(app: String?, _ keys: (KeyboardMonitorHarness) -> Void, beforeTimer: (KeyboardMonitorHarness) -> Void = { _ in }) -> [String] {
            let h = KeyboardMonitorHarness(dictionary: WordDictionary(), inputSources: InputSourceManager())
            h.monitor.setActiveAppBundleIDForTesting(app)
            var out: [String] = [], timers: [() -> Void] = []
            h.monitor.replaySink = {
                out.append(($0.type == .keyDown ? "d" : "u") + String($0.keycode) + ($0.route == .ours ? "*" : ""))
            }
            h.monitor.secondReleaseScheduler = { timers.append($0) }
            keys(h)
            beforeTimer(h)
            timers.forEach { $0() }
            return out
        }
        let downQueuedUpLive: (KeyboardMonitorHarness) -> Void = { h in
            h.monitor.isPaused = true
            h.press(49)
            h.monitor.finishReplacement()
            h.release(49)
        }
        let bothQueued: (KeyboardMonitorHarness) -> Void = { h in
            h.monitor.isPaused = true
            h.press(49)
            h.release(49)
            h.monitor.finishReplacement()
        }
        TestRunner.assertEqual(posted(app: cage, downQueuedUpLive), ["d49", "u49*"], "Space held past the rewrite: one extra release")
        TestRunner.assertEqual(posted(app: cage, bothQueued), ["d49", "u49", "u49*"], "Space tapped inside the rewrite: one extra release after its own")
        TestRunner.assertEqual(posted(app: "com.apple.Safari", bothQueued), ["d49", "u49"], "any other app: replay unchanged")
        TestRunner.assertEqual(posted(app: nil, downQueuedUpLive), ["d49"], "unknown app: replay unchanged")
        TestRunner.assertEqual(posted(app: cage) { $0.press(49); $0.release(49) }, [], "an ordinary Space in Cage posts nothing")
        TestRunner.assertEqual(
            posted(app: cage) { downQueuedUpLive($0); $0.press(49); $0.release(49) }, ["d49", "u49*"],
            "the next ordinary Space is not touched"
        )
        TestRunner.assertEqual(
            posted(app: cage, downQueuedUpLive, beforeTimer: { $0.monitor.setActiveAppBundleIDForTesting("com.apple.Safari") }), ["d49"],
            "another app came to the front: no late key for it"
        )
        TestRunner.assertEqual(
            posted(app: cage) { h in
                h.monitor.isPaused = true
                h.press(49)
                h.monitor.finishReplacement()
                h.activateApp()
                h.release(49)
            }, ["d49"], "an app switch while the key is held forgets it"
        )
    }
}
#endif
