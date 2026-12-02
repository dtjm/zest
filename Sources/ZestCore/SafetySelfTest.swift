import Foundation

/// Checks that the safety modes do what they promise, by trying to run real programs
/// through the same `SafeShellRunner` that specs use. Used by `zest doctor`.
///
/// Each probe tries to create a marker file with `touch`. A mode that blocks the probe
/// must leave no file behind, which is proof that nothing ran, not just that the check
/// said no.
public enum SafetySelfTest {
    public struct Check: Equatable, Sendable {
        public var ok: Bool
        public var text: String
    }

    public static func run(configured: SafetyPolicy) -> [Check] {
        var checks: [Check] = []
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("zest-safety-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let marker = dir.appendingPathComponent("marker").path
        let touch = "/usr/bin/touch"

        func markerExists() -> Bool { FileManager.default.fileExists(atPath: marker) }
        func reset() { try? FileManager.default.removeItem(atPath: marker) }
        func runner(_ policy: SafetyPolicy) -> SafeShellRunner {
            SafeShellRunner(ProcessShellRunner(), policy: policy)
        }
        /// The script is refused and nothing runs.
        func blocked(_ name: String, _ policy: SafetyPolicy, _ script: Script) {
            reset()
            let result = runner(policy).run(script, cwd: dir.path, timeout: 5)
            let ok = result.status == 126 && !markerExists()
            checks.append(Check(ok: ok, text: "\(name): blocked" + (ok ? "" : " (it was NOT blocked)")))
            reset()
        }
        /// The script runs, and creates the marker.
        func runs(_ name: String, _ policy: SafetyPolicy, _ script: Script) {
            reset()
            let result = runner(policy).run(script, cwd: dir.path, timeout: 5)
            let ok = result.status == 0 && markerExists()
            checks.append(Check(ok: ok, text: "\(name): runs" + (ok ? "" : " (it did NOT run: \(result.stderr))")))
            reset()
        }

        // The mode this machine is set to.
        let extra = configured.extraAllowed.isEmpty ? "" : ", \(configured.extraAllowed.count) extra allowed pattern(s)"
        checks.append(Check(ok: true, text: "Safety mode: \(configured.mode.rawValue)\(extra)"))

        // Paranoid: nothing runs, whatever the spec asks, and no network.
        let paranoid = SafetyPolicy(mode: .paranoid, extraAllowed: ["touch", touch, "*"])
        blocked("paranoid: spec script `touch`", paranoid, .shell("touch \(marker)"))
        blocked("paranoid: spec argv `touch` (even with every pattern allowed)", paranoid, .argv([touch, marker]))
        checks.append(Check(ok: !paranoid.allowsUpdateChecks, text: "paranoid: no network calls (update checks off)"))

        // Default: only the allow-list.
        let standard = SafetyPolicy(mode: .standard)
        blocked("default: program not on the allow-list", standard, .shell("touch \(marker)"))
        blocked("default: by absolute path", standard, .argv([touch, marker]))
        blocked("default: chained after an allowed program", standard, .shell("ls; touch \(marker)"))
        blocked("default: piped after an allowed program", standard, .shell("ls | touch \(marker)"))
        blocked("default: command substitution", standard, .shell("ls $(touch \(marker))"))
        blocked("default: backticks", standard, .shell("ls `touch \(marker)`"))
        blocked("default: background job", standard, .shell("ls & touch \(marker)"))
        blocked("default: allowed name in another folder", standard, .argv([dir.appendingPathComponent("ls").path, marker]))
        blocked("default: redirect to a file", standard, .shell("ls > \(marker)"))
        runs("default: program added to the allow-list", SafetyPolicy(mode: .standard, extraAllowed: ["touch"]),
             .shell("touch \(marker) 2>/dev/null"))
        runs("default: path pattern added to the allow-list", SafetyPolicy(mode: .standard, extraAllowed: ["/usr/bin/t*"]),
             .argv([touch, marker]))
        checks.append(Check(ok: standard.allowsUpdateChecks, text: "default: update checks follow their own setting (the only network use)"))

        // Unrestricted still works, so a blocked result above means the mode, not a broken probe.
        runs("unrestricted: any program", SafetyPolicy(mode: .unrestricted), .argv([touch, marker]))

        // An unreadable or unknown setting must not become `unrestricted`.
        let suite = "zest-safety-selftest-\(UUID().uuidString)"
        if let defaults = UserDefaults(suiteName: suite) {
            defaults.set("anything-goes", forKey: SafetyMode.defaultsKey)
            let loaded = SafetyPolicy.load(from: defaults)
            checks.append(Check(ok: loaded.mode == .standard, text: "an unknown mode setting falls back to default"))
            defaults.removePersistentDomain(forName: suite)
        }
        return checks
    }
}
