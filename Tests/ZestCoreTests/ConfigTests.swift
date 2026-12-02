import Foundation
import Testing
@testable import ZestCore

@Suite struct ConfigTests {
    func write(_ text: String?) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("zest-config-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("config.yaml")
        if let text { try text.write(to: file, atomically: true, encoding: .utf8) }
        return file
    }

    @Test func defaultsToStandard() throws {
        let config = ZestConfig.load(file: try write(nil), environment: [:])
        #expect(config.mode == .standard)
        #expect(config.problem == nil)
    }

    @Test func readsModeFromFile() throws {
        let config = ZestConfig.load(file: try write("mode: paranoid\n"), environment: [:])
        #expect(config.mode == .paranoid)
    }

    @Test func emptyFileIsStandard() throws {
        #expect(ZestConfig.load(file: try write(""), environment: [:]).mode == .standard)
        #expect(ZestConfig.load(file: try write("# mode: paranoid\n"), environment: [:]).mode == .standard)
    }

    @Test func environmentCanTightenButNotLoosen() throws {
        let standardFile = try write("mode: standard\n")
        #expect(ZestConfig.load(file: standardFile, environment: ["ZEST_SAFETY_MODE": "paranoid"]).mode == .paranoid)
        let paranoidFile = try write("mode: paranoid\n")
        #expect(ZestConfig.load(file: paranoidFile, environment: ["ZEST_SAFETY_MODE": "standard"]).mode == .paranoid)
    }

    @Test func unknownModeFailsClosed() throws {
        let config = ZestConfig.load(file: try write("mode: relaxed\n"), environment: [:])
        #expect(config.mode == .paranoid)
        #expect(config.problem != nil)
        let env = ZestConfig.load(file: try write(nil), environment: ["ZEST_SAFETY_MODE": "nope"])
        #expect(env.mode == .paranoid)
    }

    @Test func brokenYAMLFailsClosed() throws {
        let config = ZestConfig.load(file: try write("mode: [unclosed\n"), environment: [:])
        #expect(config.mode == .paranoid)
        #expect(config.problem != nil)
    }

    @Test func storeFollowsFileChanges() throws {
        let file = try write("mode: standard\n")
        let store = ConfigStore(file: file, environment: [:])
        #expect(store.mode == .standard)
        try "mode: paranoid\n".write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(5)], ofItemAtPath: file.path)
        #expect(store.mode == .paranoid)
        try FileManager.default.removeItem(at: file)
        #expect(store.mode == .standard)
    }

    // MARK: Enforcement

    @Test func paranoidRunsNothing() throws {
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent("zest-ran-\(UUID().uuidString)")
        let runner = ProcessShellRunner(config: ConfigStore(file: try write(nil), environment: ["ZEST_SAFETY_MODE": "paranoid"]))
        for script in [Script.shell("touch \(marker.path)"), .argv(["touch", marker.path])] {
            let result = runner.run(script, cwd: "/", timeout: 5)
            #expect(result.status == ProcessShellRunner.blockedStatus)
            #expect(result.stdout.isEmpty)
        }
        #expect(!FileManager.default.fileExists(atPath: marker.path))
    }

    @Test func standardStillRuns() throws {
        let runner = ProcessShellRunner(config: ConfigStore(file: try write(nil), environment: [:]))
        #expect(runner.run(.argv(["echo", "hi"]), cwd: "/", timeout: 5).stdout == "hi\n")
    }

    /// Paranoid mode is only a guarantee while `ProcessShellRunner` is the one place that starts
    /// programs. Starting one anywhere else means adding it here on purpose, with its own check.
    @Test func onlyKnownFilesStartProcesses() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Sources").standardized
        let allowed: Set<String> = [
            "ZestCore/System.swift",   // ProcessShellRunner: checks the mode
            "ZestApp/Updater.swift",   // only after the update check, which checks the mode
            "ZestDemo/main.swift",     // developer tool for recording the README GIFs
        ]
        var offenders: [String] = []
        let files = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)
        while let url = files?.nextObject() as? URL, url.pathExtension == "swift" {
            let relative = String(url.standardized.path.dropFirst(sources.path.count + 1))
            let text = try String(contentsOf: url, encoding: .utf8)
            let spawns = text.contains("Process()") || text.contains("posix_spawn") || text.contains("NSTask")
            let network = text.contains("URLSession") || text.contains("NWConnection")
            if (spawns || network) && !allowed.contains(relative) { offenders.append(relative) }
        }
        #expect(offenders.isEmpty, "unreviewed process or network use: \(offenders)")
    }
}
