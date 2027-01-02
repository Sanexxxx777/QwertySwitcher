#if DEBUG
import Foundation
import CryptoKit
import Darwin

/// Wave W1-B: opt-in auto-updater + "Собрать отчёт". Covers manifest/appcast
/// parsing, signature verification, anti-rollback, policy branches, limits,
/// the Designated Requirement reduction, the diagnostics log filter, feed-URL
/// override validation, and structural guards on the helper's source.
enum UpdatesTests {
    static func run() {
        manifestParsing()
        manifestValidation()
        processBundleBoundary()
        signatureVerification()
        versionOrdering()
        staleOutcomesCarryManifest()
        policyChecks()
        screenLockPolicy()
        manualInstallGate()
        checkConcurrencyGate()
        limits()
        archiveEntryLimits()
        designatedRequirementParser()
        reportFilter()
        feedURLOverride()
        transactionMarkerPhase()
        lastSeenBuildFloor()
        startupStageCleanup()
        targetGuardBundleName()
        structuralGuards()
        httpClientTimeouts()
    }

    private static func manifestValidation() {
        TestRunner.section("Updates — reject malformed signed release metadata")
        let original = try! JSONSerialization.jsonObject(with: fixtureManifestJSON()) as! [String: Any]
        let valid = try! JSONDecoder().decode(UpdateManifest.self, from: fixtureManifestJSON())
        TestRunner.assertTrue(UpdatePolicy.isValidManifest(valid), "well-formed manifest passes")
        let badValues: [(String, Any)] = [
            ("validUntil", "not a date"), ("publishedAt", "not a date"),
            ("validUntil", "2020-01-01T00:00:00Z"),
            ("minSystemVersion", "13.bad"), ("minSystemVersion", ""),
            ("size", -1), ("size", 40_000_001), ("build", 0),
            ("sha256", "aa"), ("sha256", String(repeating: "z", count: 64)),
            ("archiveURL", "file:///tmp/update.zip"),
            ("archiveURL", "http://example.com/update.zip"),
            ("archiveURL", "https://user:password@example.com/update.zip"),
        ]
        for (field, value) in badValues {
            var input = original
            input[field] = value
            let data = try! JSONSerialization.data(withJSONObject: input)
            let manifest = try! JSONDecoder().decode(UpdateManifest.self, from: data)
            TestRunner.assertTrue(!UpdatePolicy.isValidManifest(manifest), "invalid \(field) is rejected")
        }
    }

    private static func processBundleBoundary() {
        TestRunner.section("Updater — process scan respects the bundle path boundary")
        let root = "/Applications/Qwerty Switcher.app"
        TestRunner.assertTrue(ProcessBundleScanner.containsExecutable(root + "/Contents/MacOS/QwertySwitcher", bundlePath: root),
                              "actual bundle executable matches")
        TestRunner.assertTrue(!ProcessBundleScanner.containsExecutable(root + "-backup/Contents/MacOS/QwertySwitcher", bundlePath: root),
                              "similarly named sibling must never be terminated")
        TestRunner.assertTrue(!ProcessBundleScanner.containsExecutable(root, bundlePath: root), "bundle directory is not an executable inside it")
    }

    // MARK: - Manifest / appcast parsing

    private static func fixtureManifestJSON(build: Int = 40, validUntil: String = "2099-01-01T00:00:00Z") -> Data {
        let manifest = UpdateManifest(
            version: "0.11.1", build: build, minSystemVersion: "13.0",
            archiveURL: "https://example.com/QwertySwitcher-0.11.1.zip", size: 12345,
            sha256: String(repeating: "a", count: 64), publishedAt: "2026-09-10T00:00:00Z",
            validUntil: validUntil, notes: "test"
        )
        return try! JSONEncoder().encode(manifest)
    }

    private static func signedAppcast(manifestBytes: Data, keyId: String = "k1", signWith privateKey: Curve25519.Signing.PrivateKey) -> UpdateAppcast {
        let signature = try! privateKey.signature(for: manifestBytes)
        return UpdateAppcast(
            keyId: keyId, manifestBase64: manifestBytes.base64EncodedString(),
            signature: signature.base64EncodedString()
        )
    }

    private static func manifestParsing() {
        TestRunner.section("Updates — manifest/appcast decoding")

        let goodManifest = fixtureManifestJSON()
        let decoded = try? JSONDecoder().decode(UpdateManifest.self, from: goodManifest)
        TestRunner.assertTrue(decoded != nil, "a well-formed manifest decodes")
        TestRunner.assertEqual(decoded?.build ?? -1, 40, "decoded build matches")

        let missingField = "{\"version\":\"0.11.1\",\"build\":40}".data(using: .utf8)!
        TestRunner.assertNil(
            try? JSONDecoder().decode(UpdateManifest.self, from: missingField),
            "a manifest missing required fields fails to decode"
        )

        let garbage = "not json at all".data(using: .utf8)!
        TestRunner.assertNil(
            try? JSONDecoder().decode(UpdateAppcast.self, from: garbage),
            "garbage bytes never decode as an appcast"
        )

        let appcastJSON = "{\"keyId\":\"k1\",\"manifestBase64\":\"AA==\",\"signature\":\"AA==\"}".data(using: .utf8)!
        let appcast = try? JSONDecoder().decode(UpdateAppcast.self, from: appcastJSON)
        TestRunner.assertTrue(appcast != nil, "a well-formed appcast envelope decodes")

        if let appcast {
            var unknownKeyAppcast = appcast
            unknownKeyAppcast = UpdateAppcast(keyId: "k9-does-not-exist", manifestBase64: appcast.manifestBase64, signature: appcast.signature)
            switch UpdateManifestVerifier.verify(unknownKeyAppcast) {
            case .failure(.unknownKeyId): TestRunner.assertTrue(true, "unknown keyId is rejected before any signature math")
            default: TestRunner.assertTrue(false, "unknown keyId should be rejected as .unknownKeyId")
            }
        }
    }

    // MARK: - Signature verification

    private static func signatureVerification() {
        TestRunner.section("Updates — Ed25519 signature verification")

        let key = Curve25519.Signing.PrivateKey()
        let otherKey = Curve25519.Signing.PrivateKey()
        let manifestBytes = fixtureManifestJSON()

        // The verifier only ever looks up embedded keyIds (k1/k2), so a
        // throwaway test key is verified directly, not through UpdateKeyRing.
        let signature = try! key.signature(for: manifestBytes)
        TestRunner.assertTrue(
            key.publicKey.isValidSignature(signature, for: manifestBytes),
            "a validly signed manifest verifies against its own public key"
        )
        TestRunner.assertTrue(
            !otherKey.publicKey.isValidSignature(signature, for: manifestBytes),
            "the same signature fails against a different public key"
        )

        var tampered = manifestBytes
        tampered[tampered.count / 2] ^= 0xFF
        TestRunner.assertTrue(
            !key.publicKey.isValidSignature(signature, for: tampered),
            "flipping a byte inside the signed manifest (e.g. sha256 field) invalidates the signature"
        )

        // End-to-end through UpdateManifestVerifier with the REAL embedded k1.
        guard let k1Raw = Data(base64Encoded: UpdateKeyRing.publicKeys["k1"] ?? "") else {
            TestRunner.assertTrue(false, "k1 public key must be embedded and valid base64")
            return
        }
        TestRunner.assertEqual(k1Raw.count, 32, "k1 is a raw 32-byte Ed25519 public key")
        guard let k2Raw = Data(base64Encoded: UpdateKeyRing.publicKeys["k2"] ?? "") else {
            TestRunner.assertTrue(false, "k2 public key must be embedded and valid base64")
            return
        }
        TestRunner.assertEqual(k2Raw.count, 32, "k2 is a raw 32-byte Ed25519 public key")

        // We don't have the real k1/k2 private keys in the test suite (by
        // design — they live only in ~/.claude/secrets/, never in the repo),
        // so the "verify() succeeds" path is exercised through the throwaway
        // key above, and the "unknown keyId" / "bad signature" paths are
        // exercised end-to-end here.
        let unknownAppcast = signedAppcast(manifestBytes: manifestBytes, keyId: "not-a-real-key", signWith: key)
        switch UpdateManifestVerifier.verify(unknownAppcast) {
        case .failure(.unknownKeyId): TestRunner.assertTrue(true, "verify() rejects an unrecognized keyId")
        default: TestRunner.assertTrue(false, "expected .unknownKeyId")
        }

        let wrongKeyAppcast = signedAppcast(manifestBytes: manifestBytes, keyId: "k1", signWith: otherKey)
        switch UpdateManifestVerifier.verify(wrongKeyAppcast) {
        case .failure(.badSignature): TestRunner.assertTrue(true, "verify() rejects a signature made with the wrong key for keyId=k1")
        default: TestRunner.assertTrue(false, "expected .badSignature")
        }

        let malformedBase64 = UpdateAppcast(keyId: "k1", manifestBase64: "not base64 at all!!", signature: "AA==")
        switch UpdateManifestVerifier.verify(malformedBase64) {
        case .failure(.malformedManifestBase64): TestRunner.assertTrue(true, "verify() rejects malformed manifestBase64")
        default: TestRunner.assertTrue(false, "expected .malformedManifestBase64")
        }
    }

    // MARK: - Version ordering / anti-rollback

    private static func versionOrdering() {
        TestRunner.section("Updates — version ordering (anti-rollback floor)")

        let manifest40 = try! JSONDecoder().decode(UpdateManifest.self, from: fixtureManifestJSON(build: 40))
        let now = Date()
        let macOS13 = OperatingSystemVersion(majorVersion: 13, minorVersion: 0, patchVersion: 0)

        switch UpdatePolicy.evaluate(manifest: manifest40, installedBuild: 36, lastSeenBuild: 0, currentSystemVersion: macOS13, now: now) {
        case .available(let m): TestRunner.assertEqual(m.build, 40, "a higher build than installed, above lastSeenBuild, is offered")
        default: TestRunner.assertTrue(false, "expected .available")
        }

        switch UpdatePolicy.evaluate(manifest: manifest40, installedBuild: 40, lastSeenBuild: 0, currentSystemVersion: macOS13, now: now) {
        case .upToDate: TestRunner.assertTrue(true, "an equal build is up to date, not offered again")
        default: TestRunner.assertTrue(false, "expected .upToDate for build == installed")
        }

        switch UpdatePolicy.evaluate(manifest: manifest40, installedBuild: 30, lastSeenBuild: 41, currentSystemVersion: macOS13, now: now) {
        case .upToDate: TestRunner.assertTrue(true, "a stale-feed manifest below lastSeenBuild is refused even though it beats installedBuild — anti-rollback")
        default: TestRunner.assertTrue(false, "expected .upToDate (rollback refused)")
        }

        let macOS14 = OperatingSystemVersion(majorVersion: 14, minorVersion: 0, patchVersion: 0)
        let highMinManifest = try! JSONDecoder().decode(
            UpdateManifest.self,
            from: try! JSONEncoder().encode(UpdateManifest(
                version: "0.12.0", build: 99, minSystemVersion: "99.0", archiveURL: "https://example.com/x.zip",
                size: 1, sha256: "aa", publishedAt: "2026-01-01T00:00:00Z", validUntil: "2099-01-01T00:00:00Z", notes: ""
            ))
        )
        switch UpdatePolicy.evaluate(manifest: highMinManifest, installedBuild: 1, lastSeenBuild: 0, currentSystemVersion: macOS14, now: now) {
        case .systemTooOld: TestRunner.assertTrue(true, "minSystemVersion above the running macOS is never offered")
        default: TestRunner.assertTrue(false, "expected .systemTooOld")
        }

        let expiredManifest = try! JSONDecoder().decode(UpdateManifest.self, from: fixtureManifestJSON(build: 99, validUntil: "2000-01-01T00:00:00Z"))
        switch UpdatePolicy.evaluate(manifest: expiredManifest, installedBuild: 1, lastSeenBuild: 0, currentSystemVersion: macOS13, now: now) {
        case .feedStale: TestRunner.assertTrue(true, "a manifest past its own validUntil is reported stale, not installed")
        default: TestRunner.assertTrue(false, "expected .feedStale")
        }
    }

    /// MAJOR fix (security review, items 10/11): `.feedStale`/`.systemTooOld`
    /// used to carry no payload at all, so the UI could not report how long
    /// ago the feed expired or which version/macOS floor was being withheld
    /// — it silently fell back to generic "up to date" wording.
    private static func staleOutcomesCarryManifest() {
        TestRunner.section("Updates — .feedStale/.systemTooOld carry the manifest that triggered them")

        let now = Date()
        let macOS13 = OperatingSystemVersion(majorVersion: 13, minorVersion: 0, patchVersion: 0)

        let expired = try! JSONDecoder().decode(UpdateManifest.self, from: fixtureManifestJSON(build: 77, validUntil: "2000-01-01T00:00:00Z"))
        switch UpdatePolicy.evaluate(manifest: expired, installedBuild: 1, lastSeenBuild: 0, currentSystemVersion: macOS13, now: now) {
        case .feedStale(let m): TestRunner.assertEqual(m.build, 77, ".feedStale carries the manifest that expired")
        default: TestRunner.assertTrue(false, "expected .feedStale(manifest)")
        }

        let macOS14 = OperatingSystemVersion(majorVersion: 14, minorVersion: 0, patchVersion: 0)
        let tooNew = try! JSONDecoder().decode(
            UpdateManifest.self,
            from: try! JSONEncoder().encode(UpdateManifest(
                version: "0.13.0", build: 88, minSystemVersion: "99.0", archiveURL: "https://example.com/x.zip",
                size: 1, sha256: "aa", publishedAt: "2026-01-01T00:00:00Z", validUntil: "2099-01-01T00:00:00Z", notes: ""
            ))
        )
        switch UpdatePolicy.evaluate(manifest: tooNew, installedBuild: 1, lastSeenBuild: 0, currentSystemVersion: macOS14, now: now) {
        case .systemTooOld(let m): TestRunner.assertEqual(m.build, 88, ".systemTooOld carries the manifest that needs a newer macOS")
        default: TestRunner.assertTrue(false, "expected .systemTooOld(manifest)")
        }
    }

    // MARK: - Policy (shouldCheck / shouldInstallNow)

    private static func policyChecks() {
        TestRunner.section("Updates — UpdatePolicy.shouldCheck / shouldInstallNow")

        let now = Date()
        TestRunner.assertTrue(
            !UpdatePolicy.shouldCheck(now: now, lastCheckAt: nil, lastFailureAt: nil, autoCheck: false),
            "shouldCheck is false when the master toggle is off, even with no history"
        )
        TestRunner.assertTrue(
            UpdatePolicy.shouldCheck(now: now, lastCheckAt: nil, lastFailureAt: nil, autoCheck: true),
            "shouldCheck is true on first-ever check when the toggle is on"
        )
        TestRunner.assertTrue(
            !UpdatePolicy.shouldCheck(now: now, lastCheckAt: now.addingTimeInterval(-3600), lastFailureAt: nil, autoCheck: true),
            "shouldCheck is false 1h after a successful check (24h cadence)"
        )
        TestRunner.assertTrue(
            UpdatePolicy.shouldCheck(now: now, lastCheckAt: now.addingTimeInterval(-25 * 3600), lastFailureAt: nil, autoCheck: true),
            "shouldCheck is true 25h after the last successful check"
        )
        TestRunner.assertTrue(
            UpdatePolicy.tickInterval * 4 <= UpdatePolicy.failureBackoff,
            "the timer looks often enough to keep a daily check daily"
        )
        TestRunner.assertTrue(
            !UpdatePolicy.shouldCheck(now: now, lastCheckAt: now.addingTimeInterval(-25 * 3600), lastFailureAt: now.addingTimeInterval(-3600), autoCheck: true),
            "a recent failure (1h ago) blocks retry even though the 24h success cadence would allow it"
        )
        TestRunner.assertTrue(
            UpdatePolicy.shouldCheck(now: now, lastCheckAt: nil, lastFailureAt: now.addingTimeInterval(-7 * 3600), autoCheck: true),
            "a 7h-old failure has cleared the 6h backoff"
        )

        TestRunner.assertTrue(
            UpdatePolicy.shouldInstallNow(autoInstall: true, idleSeconds: 200, secureInput: false, replacing: false, gameModeActive: false),
            "install allowed: auto-install on, idle ≥120s, nothing blocking"
        )
        TestRunner.assertTrue(
            !UpdatePolicy.shouldInstallNow(autoInstall: false, idleSeconds: 200, secureInput: false, replacing: false, gameModeActive: false),
            "install refused when auto-install itself is off"
        )
        TestRunner.assertTrue(
            !UpdatePolicy.shouldInstallNow(autoInstall: true, idleSeconds: 60, secureInput: false, replacing: false, gameModeActive: false),
            "install refused below the 120s idle floor"
        )
        TestRunner.assertTrue(
            !UpdatePolicy.shouldInstallNow(autoInstall: true, idleSeconds: 200, secureInput: true, replacing: false, gameModeActive: false),
            "install refused during secure input"
        )
        TestRunner.assertTrue(
            !UpdatePolicy.shouldInstallNow(autoInstall: true, idleSeconds: 200, secureInput: false, replacing: true, gameModeActive: false),
            "install refused mid-replacement"
        )
        TestRunner.assertTrue(
            !UpdatePolicy.shouldInstallNow(autoInstall: true, idleSeconds: 200, secureInput: false, replacing: false, gameModeActive: true),
            "install refused while Game Mode is active"
        )
    }

    /// MAJOR fix (security review, item 6): manual "Установить" used to
    /// bypass `replacing`/secure-input entirely — this is the gate that now
    /// stands between a click and `performInstall`. Idle time and Game Mode
    /// are deliberately absent: those only keep the SILENT automatic path
    /// unsurprising, not an explicit user action.
    /// Field e2e 10.09.2026: with the Mac locked, `loginwindow` holds secure
    /// input for the whole session and the plain gates deferred the install
    /// for hours. A locked screen is the safest window — only an in-flight
    /// replacement still blocks.
    private static func screenLockPolicy() {
        TestRunner.section("Updates — locked screen is a safe auto-install window")
        TestRunner.assertTrue(
            UpdatePolicy.shouldInstallNow(autoInstall: true, idleSeconds: 0, secureInput: true, replacing: false, gameModeActive: true, screenLocked: true),
            "locked screen overrides idle/secure-input/game-mode gates"
        )
        TestRunner.assertTrue(
            !UpdatePolicy.shouldInstallNow(autoInstall: true, idleSeconds: 0, secureInput: true, replacing: true, gameModeActive: false, screenLocked: true),
            "an in-flight replacement still blocks even on a locked screen"
        )
        TestRunner.assertTrue(
            !UpdatePolicy.shouldInstallNow(autoInstall: false, idleSeconds: 0, secureInput: false, replacing: false, gameModeActive: false, screenLocked: true),
            "auto-install off: a locked screen never installs on its own"
        )
        TestRunner.assertTrue(
            !UpdatePolicy.shouldInstallNow(autoInstall: true, idleSeconds: 200, secureInput: true, replacing: false, gameModeActive: false, screenLocked: false),
            "unlocked screen keeps the secure-input gate (default parameter)"
        )
    }

    private static func manualInstallGate() {
        TestRunner.section("Updates — UpdatePolicy.shouldInstallManuallyNow")

        TestRunner.assertTrue(
            UpdatePolicy.shouldInstallManuallyNow(secureInput: false, replacing: false),
            "manual install allowed with nothing blocking"
        )
        TestRunner.assertTrue(
            !UpdatePolicy.shouldInstallManuallyNow(secureInput: true, replacing: false),
            "manual install refused during secure input"
        )
        TestRunner.assertTrue(
            !UpdatePolicy.shouldInstallManuallyNow(secureInput: false, replacing: true),
            "manual install refused mid-replacement"
        )
        TestRunner.assertTrue(
            !UpdatePolicy.shouldInstallManuallyNow(secureInput: true, replacing: true),
            "manual install refused when both block"
        )
    }

    /// MAJOR fix (security review, item 8): the 24h timer and a manual click
    /// used to both fire `.checking`/`stage()` unconditionally — a scheduled
    /// tick could stomp an in-flight `.downloading`/`.installing`, or the two
    /// could race a second `stage()` call. `canStartNewCheck` is the single
    /// gate both `UpdateController.checkNow` call sites go through now.
    private static func checkConcurrencyGate() {
        TestRunner.section("Updates — UpdatePolicy.canStartNewCheck")

        TestRunner.assertTrue(
            UpdatePolicy.canStartNewCheck(current: .idle),
            "a new check may start while idle"
        )
        TestRunner.assertTrue(
            !UpdatePolicy.canStartNewCheck(current: .checking),
            "a new check may not start while already checking"
        )
        TestRunner.assertTrue(
            !UpdatePolicy.canStartNewCheck(current: .downloading),
            "a new check may not start while downloading/staging"
        )
        TestRunner.assertTrue(
            !UpdatePolicy.canStartNewCheck(current: .installing),
            "a new check may not start while installing"
        )
    }

    // MARK: - Limits

    private static func limits() {
        TestRunner.section("Updates — unpacked-archive limits")

        let smallFine = (0..<10).map { _ in UpdateStager.UnpackedEntry(isSymlink: false, size: 100, symlinkStaysInside: true) }
        TestRunner.assertTrue(
            isSuccess(UpdateStager.evaluateUnpackedEntries(smallFine, maxFiles: 5000, maxBytes: 150_000_000)),
            "a small, ordinary set of entries passes"
        )

        let tooManyFiles = (0..<5001).map { _ in UpdateStager.UnpackedEntry(isSymlink: false, size: 1, symlinkStaysInside: true) }
        TestRunner.assertEqual(
            errorCase(UpdateStager.evaluateUnpackedEntries(tooManyFiles, maxFiles: 5000, maxBytes: 150_000_000)),
            "tooManyFiles", "over 5000 files is refused"
        )

        let tooBig = [UpdateStager.UnpackedEntry(isSymlink: false, size: 150_000_001, symlinkStaysInside: true)]
        TestRunner.assertEqual(
            errorCase(UpdateStager.evaluateUnpackedEntries(tooBig, maxFiles: 5000, maxBytes: 150_000_000)),
            "tooLarge", "over 150MB unpacked is refused"
        )

        let escapingSymlink = [UpdateStager.UnpackedEntry(isSymlink: true, size: 0, symlinkStaysInside: false)]
        TestRunner.assertEqual(
            errorCase(UpdateStager.evaluateUnpackedEntries(escapingSymlink, maxFiles: 5000, maxBytes: 150_000_000)),
            "symlinkEscape", "a symlink resolving outside the stage root is refused"
        )

        let containedSymlink = [UpdateStager.UnpackedEntry(isSymlink: true, size: 0, symlinkStaysInside: true)]
        TestRunner.assertTrue(
            isSuccess(UpdateStager.evaluateUnpackedEntries(containedSymlink, maxFiles: 5000, maxBytes: 150_000_000)),
            "a symlink that resolves inside the stage root is allowed"
        )
    }

    // MARK: - Pre-extraction archive-entry limits

    private static func archiveEntryLimits() {
        TestRunner.section("Updates — pre-extraction archive-entry limits (evaluateArchiveEntries)")

        let normal = [
            UpdateStager.ArchiveEntry(path: "Qwerty Switcher.app/", isSymlink: false),
            UpdateStager.ArchiveEntry(path: "Qwerty Switcher.app/Contents/Info.plist", isSymlink: false),
        ]
        TestRunner.assertTrue(
            isSuccess(UpdateStager.evaluateArchiveEntries(normal)),
            "normal entries with no symlink, absolute path, or .. component pass"
        )

        let parentEscape = [UpdateStager.ArchiveEntry(path: "../x", isSymlink: false)]
        TestRunner.assertEqual(
            errorCase(UpdateStager.evaluateArchiveEntries(parentEscape)),
            "symlinkEscape", "a '../x' entry path is refused"
        )

        let nestedParentEscape = [UpdateStager.ArchiveEntry(path: "a/../../b", isSymlink: false)]
        TestRunner.assertEqual(
            errorCase(UpdateStager.evaluateArchiveEntries(nestedParentEscape)),
            "symlinkEscape", "an 'a/../../b' entry path is refused"
        )

        let absolutePath = [UpdateStager.ArchiveEntry(path: "/etc/x", isSymlink: false)]
        TestRunner.assertEqual(
            errorCase(UpdateStager.evaluateArchiveEntries(absolutePath)),
            "symlinkEscape", "an absolute '/etc/x' entry path is refused"
        )

        let symlinkEntry = [UpdateStager.ArchiveEntry(path: "Qwerty Switcher.app/link", isSymlink: true)]
        TestRunner.assertEqual(
            errorCase(UpdateStager.evaluateArchiveEntries(symlinkEntry)),
            "symlinkEscape", "a symlink entry is refused, regardless of its path"
        )

        // Real-archive assert: zip an actual symlink with /usr/bin/zip and
        // run the zipinfo-backed wrapper against it, so the test doesn't
        // just trust the pure evaluator above — it confirms the listing
        // wrapper correctly reports isSymlink for a real archive entry too.
        let tmpRoot = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("qsw-archive-entry-test-\(UUID().uuidString)", isDirectory: true)
        let folderToZip = tmpRoot.appendingPathComponent("payload", isDirectory: true)
        let zipPath = tmpRoot.appendingPathComponent("payload.zip")
        defer { try? FileManager.default.removeItem(at: tmpRoot) }

        do {
            try FileManager.default.createDirectory(at: folderToZip, withIntermediateDirectories: true)
            try "hello".write(to: folderToZip.appendingPathComponent("file.txt"), atomically: true, encoding: .utf8)
            try FileManager.default.createSymbolicLink(
                at: folderToZip.appendingPathComponent("link.txt"),
                withDestinationURL: folderToZip.appendingPathComponent("file.txt")
            )

            let zipProcess = Process()
            zipProcess.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
            zipProcess.arguments = ["-y", "-r", zipPath.path, "payload"]
            zipProcess.currentDirectoryURL = tmpRoot
            zipProcess.standardOutput = FileHandle.nullDevice
            zipProcess.standardError = FileHandle.nullDevice
            try zipProcess.run()
            zipProcess.waitUntilExit()
            TestRunner.assertEqual(zipProcess.terminationStatus, 0, "the fixture zip was created")

            switch UpdateStager.listZipArchiveEntries(at: zipPath) {
            case .failure:
                TestRunner.assertTrue(false, "listing the real fixture zip should not fail")
            case .success(let entries):
                let symlinkEntries = entries.filter { $0.isSymlink }
                TestRunner.assertEqual(symlinkEntries.count, 1, "exactly one entry is reported as a symlink")
                TestRunner.assertTrue(
                    symlinkEntries.first?.path.hasSuffix("link.txt") == true,
                    "the reported symlink entry is link.txt"
                )
            }

            TestRunner.assertEqual(
                errorCase(UpdateStager.evaluateZipArchiveEntries(at: zipPath)),
                "symlinkEscape", "the real fixture zip containing a symlink is refused"
            )
        } catch {
            TestRunner.assertTrue(false, "could not build the real-archive fixture: \(error)")
        }

        // Positive real-archive assert: a mis-count or off-by-one in the
        // zipinfo parsing above would silently refuse every FUTURE ordinary
        // release archive — and no test would go red for it, because every
        // other assert in this function only proves REFUSAL. Built exactly
        // the way Scripts/release.sh:50 packages a real release (ditto
        // -c -k --keepParent, run with the bundle's PARENT as cwd) so this
        // exercises the same code path a real release zip goes through.
        let releaseTmpRoot = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("qsw-release-archive-test-\(UUID().uuidString)", isDirectory: true)
        let bundleDir = releaseTmpRoot.appendingPathComponent("Qwerty Switcher.app", isDirectory: true)
        let releaseZipPath = releaseTmpRoot.appendingPathComponent("release-fixture.zip")
        defer { try? FileManager.default.removeItem(at: releaseTmpRoot) }

        do {
            let macOSDir = bundleDir.appendingPathComponent("Contents/MacOS", isDirectory: true)
            let dictionariesDir = bundleDir.appendingPathComponent("Contents/Resources/Dictionaries", isDirectory: true)
            try FileManager.default.createDirectory(at: macOSDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: dictionariesDir, withIntermediateDirectories: true)
            try "<plist/>".write(
                to: bundleDir.appendingPathComponent("Contents/Info.plist"), atomically: true, encoding: .utf8
            )
            try "binary".write(to: macOSDir.appendingPathComponent("QwertySwitcher"), atomically: true, encoding: .utf8)
            try "word\n".write(to: dictionariesDir.appendingPathComponent("en_US.txt"), atomically: true, encoding: .utf8)

            let dittoProcess = Process()
            dittoProcess.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            dittoProcess.arguments = ["-c", "-k", "--keepParent", "Qwerty Switcher.app", "release-fixture.zip"]
            dittoProcess.currentDirectoryURL = releaseTmpRoot
            dittoProcess.standardOutput = FileHandle.nullDevice
            dittoProcess.standardError = FileHandle.nullDevice
            try dittoProcess.run()
            dittoProcess.waitUntilExit()
            TestRunner.assertEqual(dittoProcess.terminationStatus, 0, "the release-style fixture zip was created")

            switch UpdateStager.listZipArchiveEntries(at: releaseZipPath) {
            case .failure:
                TestRunner.assertTrue(false, "listing a real, ordinary release-style zip should not fail")
            case .success(let entries):
                TestRunner.assertTrue(entries.count >= 5, "a release-style zip reports at least 5 entries (got \(entries.count))")
                TestRunner.assertTrue(entries.allSatisfy { !$0.isSymlink }, "a release-style zip with no symlinks reports none")
                TestRunner.assertTrue(
                    entries.allSatisfy { $0.path.hasPrefix("Qwerty Switcher.app/") },
                    "every entry of a --keepParent archive is rooted at 'Qwerty Switcher.app/'"
                )
            }

            TestRunner.assertTrue(
                isSuccess(UpdateStager.evaluateZipArchiveEntries(at: releaseZipPath)),
                "a real, ordinary release-style zip (built like Scripts/release.sh does) is accepted"
            )
        } catch {
            TestRunner.assertTrue(false, "could not build the release-style archive fixture: \(error)")
        }
    }

    private static func isSuccess(_ result: Result<Void, UpdateStager.StageError>) -> Bool {
        if case .success = result { return true }
        return false
    }

    private static func errorCase(_ result: Result<Void, UpdateStager.StageError>) -> String {
        guard case .failure(let error) = result else { return "success" }
        switch error {
        case .tooManyFiles: return "tooManyFiles"
        case .tooLarge: return "tooLarge"
        case .symlinkEscape: return "symlinkEscape"
        default: return "other"
        }
    }

    // MARK: - Designated Requirement parser

    private static func designatedRequirementParser() {
        TestRunner.section("Updates — DesignatedRequirement.signingIdentity (mirrors install.sh's signing_identity_of)")

        TestRunner.assertEqual(
            DesignatedRequirement.signingIdentity(fromDesignatedRequirement: nil), "unsigned",
            "no DR at all reduces to 'unsigned'"
        )
        TestRunner.assertEqual(
            DesignatedRequirement.signingIdentity(fromDesignatedRequirement: ""), "unsigned",
            "an empty DR reduces to 'unsigned'"
        )
        TestRunner.assertEqual(
            DesignatedRequirement.signingIdentity(fromDesignatedRequirement: "cdhash H\"abc123\""), "adhoc",
            "a cdhash-based DR (ad-hoc signature) reduces to 'adhoc'"
        )
        let identityDR = "identifier \"tech.sasha.qwertyswitch\" and certificate leaf = H\"a80cd00f\""
        TestRunner.assertEqual(
            DesignatedRequirement.signingIdentity(fromDesignatedRequirement: identityDR), identityDR,
            "an identity-bearing DR is compared verbatim, not reduced"
        )
    }

    // MARK: - Diagnostics report filter

    private static func reportFilter() {
        TestRunner.section("Updates — DiagnosticsExportService.filterReportLog")

        let raw = """
        12:00:00.000 [APP] session start
        12:00:01.000 [KM] key kc=0 len=3
        12:00:01.100 [KM] shift: kc=56 down
        12:00:02.000 [KM] auto-switch: en -> ru len=5
        """
        let filtered = DiagnosticsExportService.filterReportLog(raw)
        TestRunner.assertTrue(!filtered.contains("key kc="), "per-key trace lines are removed from the report log")
        TestRunner.assertTrue(!filtered.contains("shift: kc="), "shift-state trace lines are removed from the report log")
        TestRunner.assertTrue(filtered.contains("session start"), "ordinary session lines survive the filter")
        TestRunner.assertTrue(filtered.contains("auto-switch: en -> ru"), "summary event lines survive the filter")
    }

    // MARK: - Feed URL override

    private static func feedURLOverride() {
        TestRunner.section("Updates — feed URL override validation")

        TestRunner.assertTrue(
            UpdatePolicy.isAcceptableFeedURL("https://shulgin.is-a.dev/store/downloads/qwertyswitcher/appcast.json"),
            "the production https feed URL is accepted"
        )
        TestRunner.assertTrue(
            UpdatePolicy.isAcceptableFeedURL("http://127.0.0.1:8000/appcast.json"),
            "http://127.0.0.1 is accepted (local e2e testing)"
        )
        TestRunner.assertTrue(
            UpdatePolicy.isAcceptableFeedURL("http://localhost:8000/appcast.json"),
            "http://localhost is accepted (local e2e testing)"
        )
        TestRunner.assertTrue(
            !UpdatePolicy.isAcceptableFeedURL("http://example.com/appcast.json"),
            "arbitrary http hosts are rejected"
        )
        TestRunner.assertTrue(
            !UpdatePolicy.isAcceptableFeedURL("ftp://example.com/appcast.json"),
            "non-http(s) schemes are rejected"
        )
        TestRunner.assertTrue(
            !UpdatePolicy.isAcceptableFeedURL("not a url"),
            "unparseable strings are rejected"
        )
    }

    // MARK: - Transaction marker phase (CRITICAL fix, item 1)

    private static func transactionMarkerPhase() {
        TestRunner.section("Updates — UpdateTransactionMarker.phase (marker cleared before relaunch)")

        let now = Date().timeIntervalSince1970
        let syncingMarker = UpdateTransactionMarker(helperPid: 1, timestampEpoch: now, target: "/t", stage: "/s", phase: .syncing)
        TestRunner.assertTrue(
            syncingMarker.isLive(now: now, pidIsAlive: { _ in true }),
            "a fresh .syncing marker with a live pid is live"
        )

        let launchingMarker = UpdateTransactionMarker(helperPid: 1, timestampEpoch: now, target: "/t", stage: "/s", phase: .launching)
        TestRunner.assertTrue(
            !launchingMarker.isLive(now: now, pidIsAlive: { _ in true }),
            "a .launching marker is never live, even with a fresh timestamp and a live pid — the sync already succeeded, a racing launch should proceed"
        )

        // Old markers written before `phase` existed decode with no `phase`
        // key at all — must default to .syncing (fail closed), not silently
        // read as "already launching" and stop blocking a race it should
        // still block.
        let legacyJSON = Data("""
        {"helperPid":1,"timestampEpoch":\(now),"target":"/t","stage":"/s"}
        """.utf8)
        let legacyMarker = try? JSONDecoder().decode(UpdateTransactionMarker.self, from: legacyJSON)
        TestRunner.assertEqual(legacyMarker?.phase, .syncing, "a marker with no phase key decodes as .syncing (fail closed)")

        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("qsw-marker-test-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        try? launchingMarker.write(to: tempURL)
        let reread = UpdateTransactionMarker.read(at: tempURL)
        TestRunner.assertEqual(reread?.phase, .launching, "phase survives a write/read round trip")
    }

    // MARK: - Startup guard: anti-rollback floor + stage cleanup (CRITICAL fixes, items 2/4)

    private static func lastSeenBuildFloor() {
        TestRunner.section("Updates — UpdateStartupGuard anti-rollback floor uses max(), never lowers")

        let suite = AppIdentity.bundleIdentifier + ".tests.updatesLastSeenFloor." + UUID().uuidString
        guard let defaults = UserDefaults(suiteName: suite) else {
            TestRunner.skip("could not create isolated UserDefaults suite for lastSeenBuildFloor")
            return
        }
        defer { TestRunner.discardDefaultsSuite(suite) }
        let prefs = PreferencesService(defaults: defaults)

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("qsw-updates-floor-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        setenv("QSW_UPDATES_ROOT_DIR", root.path, 1)
        defer { unsetenv("QSW_UPDATES_ROOT_DIR") }

        let currentBuild = 500 // fixed, injected test value — see onNormalLaunchStarted's doc

        prefs.updatesLastSeenBuild = currentBuild + 1000
        UpdateStartupGuard.onNormalLaunchStarted(prefs: prefs, currentBuild: currentBuild)
        TestRunner.assertEqual(
            prefs.updatesLastSeenBuild, currentBuild + 1000,
            "a launch of an OLDER build never lowers the anti-rollback floor"
        )

        prefs.updatesLastSeenBuild = currentBuild - 1
        UpdateStartupGuard.onNormalLaunchStarted(prefs: prefs, currentBuild: currentBuild)
        TestRunner.assertEqual(
            prefs.updatesLastSeenBuild, currentBuild,
            "a launch of a NEWER build still raises the floor to match"
        )

        // Markers of a failed update (audit 02.01.2027).
        UpdateFailureNote.write(build: currentBuild + 1, version: "9.9.9")
        UpdateStartupGuard.onNormalLaunchStarted(prefs: prefs, currentBuild: currentBuild)
        TestRunner.assertEqual(
            UpdateFailureNote.read(), UpdateFailureNote.Note(build: currentBuild + 1, version: "9.9.9"),
            "the note stays while the old build keeps running"
        )
        UpdateFailureNote.write(build: currentBuild, version: "9.9.9")
        UpdateStartupGuard.onNormalLaunchStarted(prefs: prefs, currentBuild: currentBuild)
        TestRunner.assertNil(UpdateFailureNote.read(), "the note goes once that build runs after all")

        let broken = UpdateTargetGuard.brokenMarkerURL()
        try? Data().write(to: broken)
        UpdateStartupGuard.onNormalLaunchStarted(prefs: prefs, currentBuild: currentBuild)
        TestRunner.assertTrue(
            FileManager.default.fileExists(atPath: broken.path), "the same build says nothing about a repaired bundle"
        )
        UpdateStartupGuard.onNormalLaunchStarted(prefs: prefs, currentBuild: currentBuild + 1)
        TestRunner.assertTrue(
            !FileManager.default.fileExists(atPath: broken.path), "a newer build installed by hand lifts the block"
        )
    }

    private static func startupStageCleanup() {
        TestRunner.section("Updates — UpdateStartupGuard.onNormalLaunchStarted cleans old stages, never an in-flight one")

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("qsw-updates-cleanup-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        setenv("QSW_UPDATES_ROOT_DIR", root.path, 1)
        defer { unsetenv("QSW_UPDATES_ROOT_DIR") }

        let currentBuild = 500 // fixed, injected test value — see onNormalLaunchStarted's doc

        func makeStage(name: String, ageSeconds: TimeInterval, withBackup: Bool, stagedBuild: Int?) -> URL {
            let stage = root.appendingPathComponent(name, isDirectory: true)
            try? FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true)
            if withBackup {
                try? FileManager.default.createDirectory(
                    at: stage.appendingPathComponent("backup"), withIntermediateDirectories: true
                )
            }
            if let stagedBuild {
                let contents = stage.appendingPathComponent("Qwerty Switcher.app/Contents", isDirectory: true)
                try? FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
                let plist: [String: Any] = [
                    "CFBundleVersion": String(stagedBuild), "CFBundleIdentifier": AppIdentity.bundleIdentifier,
                ]
                (plist as NSDictionary).write(to: contents.appendingPathComponent("Info.plist"), atomically: true)
            }
            try? FileManager.default.setAttributes(
                [.creationDate: Date().addingTimeInterval(-ageSeconds)], ofItemAtPath: stage.path
            )
            return stage
        }

        let freshWithBackup = makeStage(name: "fresh", ageSeconds: 60, withBackup: true, stagedBuild: currentBuild)
        let oldNoBackup = makeStage(name: "old-no-backup", ageSeconds: 2 * 3600, withBackup: false, stagedBuild: nil)
        let oldMatchingBuild = makeStage(name: "old-matching", ageSeconds: 2 * 3600, withBackup: true, stagedBuild: currentBuild)
        let oldMismatchedBuild = makeStage(
            name: "old-mismatched", ageSeconds: 2 * 3600, withBackup: true, stagedBuild: currentBuild + 999
        )
        let protectedStage = makeStage(
            name: "protected", ageSeconds: 2 * 3600, withBackup: true, stagedBuild: currentBuild + 999
        )
        let markerURL = root.appendingPathComponent(".transaction")
        let marker = UpdateTransactionMarker(
            helperPid: 1, timestampEpoch: Date().timeIntervalSince1970, target: "/nonexistent", stage: protectedStage.path
        )
        try? marker.write(to: markerURL)

        let suite = AppIdentity.bundleIdentifier + ".tests.updatesCleanup." + UUID().uuidString
        guard let defaults = UserDefaults(suiteName: suite) else {
            TestRunner.skip("could not create isolated UserDefaults suite for startupStageCleanup")
            return
        }
        defer { TestRunner.discardDefaultsSuite(suite) }
        let prefs = PreferencesService(defaults: defaults)

        UpdateStartupGuard.onNormalLaunchStarted(prefs: prefs, currentBuild: currentBuild)

        TestRunner.assertTrue(
            FileManager.default.fileExists(atPath: freshWithBackup.path),
            "a stage younger than 1h survives cleanup regardless of backup/build"
        )
        TestRunner.assertTrue(
            !FileManager.default.fileExists(atPath: oldNoBackup.path),
            "an old stage with no backup is removed"
        )
        TestRunner.assertTrue(
            !FileManager.default.fileExists(atPath: oldMatchingBuild.path),
            "an old stage whose staged build matches the now-running build is removed, backup included"
        )
        TestRunner.assertTrue(
            FileManager.default.fileExists(atPath: oldMismatchedBuild.path),
            "an old stage whose staged build does NOT match the running build is left alone"
        )
        TestRunner.assertTrue(
            FileManager.default.fileExists(atPath: protectedStage.path),
            "a stage named by a still-present transaction marker is never touched, regardless of age — CRITICAL fix: its helper may still be mid-launch-confirmation or mid-rollback"
        )
        TestRunner.assertTrue(
            FileManager.default.fileExists(atPath: markerURL.path),
            "cleanup does not remove the .transaction marker file itself"
        )
    }

    private static func targetGuardBundleName() {
        TestRunner.section("Updates — UpdateTargetGuard rejects a renamed target bundle")

        let renamed = URL(fileURLWithPath: "/tmp/Not Qwerty Switcher.app")
        TestRunner.assertTrue(
            !UpdateTargetGuard.canAutoInstall(target: renamed),
            "a target not literally named 'Qwerty Switcher.app' is never auto-installable — install.sh's --dest is a parent directory, the bundle name inside it is hardcoded"
        )
    }

    // MARK: - Structural guards (source-level, #filePath)

    private static func structuralGuards() {
        TestRunner.section("Updates — structural guards on the install helper's source")

        let suite = "Updates structural guards"
        guard let helperSource = SourceContract.require("Services/Updates/UpdateInstallerMode.swift", suite) else { return }
        let helperCode = codeOnly(helperSource)
        TestRunner.assertTrue(
            !helperCode.contains("osascript"),
            "the install helper never shells out to osascript — the outgoing app already quit itself"
        )
        TestRunner.assertTrue(
            !helperCode.contains("--allow-identity-change"),
            "the automatic install path never passes --allow-identity-change to install.sh"
        )
        TestRunner.assertTrue(
            helperCode.contains("copyItem(at: stagedInstallScriptSource, to: copiedInstallScript)"),
            "install.sh is copied out of the staged bundle before it is ever executed"
        )

        guard let launcherSource = SourceContract.require("Services/Updates/UpdateInstallLauncher.swift", suite) else { return }
        let launcherCode = codeOnly(launcherSource)
        TestRunner.assertTrue(
            !launcherCode.contains("--allow-identity-change"),
            "the parent-side launcher never passes --allow-identity-change either"
        )
        TestRunner.assertTrue(
            launcherCode.contains("POSIX_SPAWN_SETSID"),
            "the helper is spawned detached (POSIX_SPAWN_SETSID), so it survives the parent's own termination"
        )

        // Field e2e 10.09.2026: the controller creates `UpdateStager` as a
        // local and drops it right after `stage(...)` returns; a `[weak self]`
        // in the download completion was nil by the time the zip arrived, the
        // closure returned silently and the update sat in "downloading"
        // forever with no log line. The one-shot stager must hold itself
        // until its own completion.
        guard let stagerSource = SourceContract.require("Services/Updates/UpdateStager.swift", suite) else { return }
        let stagerCode = codeOnly(stagerSource)
        let fetchLine = stagerCode.split(separator: "\n").first { $0.contains("client.fetch(archiveURL)") }
        TestRunner.assertTrue(
            fetchLine != nil && !(fetchLine ?? "").contains("[weak self]"),
            "UpdateStager.stage's download completion captures the stager strongly — a weak capture dies before the download completes"
        )
    }

    // MARK: - HTTP client timeouts (loopback server, scaled-down seconds)

    /// 09.10.2026: `UpdateHTTPClient` used its one `timeout` (15 s) as BOTH the
    /// idle timeout and the whole-transfer cap, so the ~4.8 MB archive died at
    /// 15 s on any link under ~2.6 Mbit/s while bytes were still arriving
    /// (probe on the real client: 2 Mbit/s → `timed out` at 15.4 s, 3.7 of
    /// 4.8 MB in). Same shape here at 1 s so the suite stays fast.
    private static func httpClientTimeouts() {
        TestRunner.section("Updates — HTTP client: idle timeout vs whole-transfer cap")

        // Per-caller budgets, read off the exact client each caller fetches
        // with. First, so a loopback failure below can never hide them.
        let archive = UpdateStager(userAgent: "qsw-tests").makeDownloadClient()
        TestRunner.assertEqual(archive.timeout, 15, "archive download: 15 s of silence is still a dead link")
        TestRunner.assertTrue(archive.totalTimeout >= 5_000_000 / 8_000,
                              "archive download: a 5 MB zip finishes on a 64 kbit/s link (total \(archive.totalTimeout) s ≥ 625 s)")
        let feed = UpdateFeedClient(feedURLProvider: { "" }, userAgent: "qsw-tests").makeHTTPClient()
        TestRunner.assertEqual(feed.totalTimeout, 15, "feed fetch keeps its short 15 s whole-fetch budget")

        // A failure case passes only between 0.9 s and its ceiling: an
        // immediate reset or refused connection is a different failure and
        // lands far below the 1 s timer. URLSession fires the whole-transfer
        // timer late, anywhere in 1.0–1.9 s (measured 09.10.2026), so each
        // ceiling keeps ≥1.5 s of slack and stays below the moment the server
        // itself would finish or hang up.
        if let alive = requireServer(LoopbackHTTPServer(bodySize: 65_536, chunkSize: 4096, gap: 0.12), "slow-link") {
            let slow = fetchSync(UpdateHTTPClient(maxBytes: 1_000_000, timeout: 1, userAgent: "qsw-tests"), alive.url)
            alive.stop()
            TestRunner.assertEqual(
                (try? slow.result?.get())?.count ?? -1, 65_536,
                "a slow but alive download (bytes every 0.12 s for ~1.9 s) outlives a 1 s idle timeout — got \(describe(slow))"
            )
            TestRunner.assertTrue(slow.elapsed > 1.5, "the slow-link transfer really took longer than the idle timeout")
        }

        if let dead = requireServer(LoopbackHTTPServer(bodySize: 65_536, chunkSize: 4096, gap: 0, stallAfterFirstChunk: 5), "stalled-link") {
            let stalled = fetchSync(UpdateHTTPClient(maxBytes: 1_000_000, timeout: 1, userAgent: "qsw-tests"), dead.url)
            dead.stop()
            TestRunner.assertTrue(isTimeoutShaped(stalled, ceiling: 3.5),
                                  "a link that goes silent mid-body still fails on the 1 s idle timeout, not when the server hangs up at 5 s — got \(describe(stalled))")
        }

        if let capped = requireServer(LoopbackHTTPServer(bodySize: 131_072, chunkSize: 4096, gap: 0.15), "whole-transfer cap") {
            let overBudget = fetchSync(UpdateHTTPClient(maxBytes: 1_000_000, timeout: 5, totalTimeout: 1, userAgent: "qsw-tests"), capped.url)
            capped.stop()
            TestRunner.assertTrue(isTimeoutShaped(overBudget, ceiling: 3.5),
                                  "totalTimeout still caps an alive transfer (~4.8 s) that outruns it — got \(describe(overBudget))")
        }
    }

    /// A bind failure FAILS the case instead of skipping it: a skip leaves
    /// the run green with the regression check silently gone.
    private static func requireServer(_ server: LoopbackHTTPServer?, _ name: String) -> LoopbackHTTPServer? {
        TestRunner.assertTrue(server != nil, "loopback server for the \(name) case is listening")
        return server
    }

    private typealias FetchOutcome = (result: Result<Data, UpdateHTTPClient.ClientError>?, elapsed: TimeInterval)

    /// Elapsed time on the monotonic clock (`systemUptime`), not `Date`.
    private static func fetchSync(_ client: UpdateHTTPClient, _ url: URL) -> FetchOutcome {
        let done = DispatchSemaphore(value: 0)
        var outcome: Result<Data, UpdateHTTPClient.ClientError>?
        let start = ProcessInfo.processInfo.systemUptime
        client.fetch(url) { result in
            outcome = result
            done.signal()
        }
        _ = done.wait(timeout: .now() + 10)
        return (outcome, ProcessInfo.processInfo.systemUptime - start)
    }

    private static func isTimeoutShaped(_ outcome: FetchOutcome, ceiling: TimeInterval) -> Bool {
        guard case .failure(.transport) = outcome.result else { return false }
        return outcome.elapsed >= 0.9 && outcome.elapsed < ceiling
    }

    private static func describe(_ outcome: FetchOutcome) -> String {
        "\(String(describing: outcome.result)) after \(String(format: "%.1f", outcome.elapsed)) s"
    }

    /// Drops `//`-comment lines (including `///` doc comments) — this file's
    /// own doc comments legitimately NAME "osascript" and
    /// "--allow-identity-change" while explaining why they are absent, which
    /// would otherwise defeat the two checks above.
    private static func codeOnly(_ source: String) -> String {
        source.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
    }
}
#endif
