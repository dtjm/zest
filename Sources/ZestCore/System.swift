import Foundation

/// File system access used by the engine. Replaced by a fake in tests.
public protocol FileSystem: Sendable {
    func list(_ path: String) -> [FileEntry]
    var homeDirectory: String { get }
}

public struct FileEntry: Equatable, Sendable {
    public var name: String
    public var isDirectory: Bool

    public init(name: String, isDirectory: Bool) {
        self.name = name
        self.isDirectory = isDirectory
    }
}

public struct LocalFileSystem: FileSystem {
    /// Directories with more entries than this are cut off to keep the popup fast.
    public var limit = 5000

    public init() {}

    public var homeDirectory: String { NSHomeDirectory() }

    public func list(_ path: String) -> [FileEntry] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: path) else { return [] }
        var result: [FileEntry] = []
        result.reserveCapacity(min(names.count, limit))
        for name in names.prefix(limit) {
            var isDir: ObjCBool = false
            let full = (path as NSString).appendingPathComponent(name)
            // fileExists follows symlinks, so a link to a folder counts as a folder.
            _ = FileManager.default.fileExists(atPath: full, isDirectory: &isDir)
            result.append(FileEntry(name: name, isDirectory: isDir.boolValue))
        }
        return result
    }
}

public struct ShellResult: Equatable, Sendable {
    public var stdout: String
    public var stderr: String
    public var status: Int32

    public init(stdout: String, stderr: String = "", status: Int32 = 0) {
        self.stdout = stdout
        self.stderr = stderr
        self.status = status
    }
}

/// Runs generator scripts. Replaced by a fake in tests.
public protocol ShellRunner: Sendable {
    func run(_ script: Script, cwd: String, timeout: TimeInterval) -> ShellResult
}

public struct ProcessShellRunner: ShellRunner {
    private let config: ConfigStore

    /// Every program zest starts for a spec goes through here, and the security mode in
    /// `config` is checked on each call (see `SecurityMode`).
    public init(config: ConfigStore = .shared) {
        self.config = config
    }

    /// Exit status of a script that the security mode refused to run (shell convention for
    /// "found but not executable").
    public static let blockedStatus: Int32 = 126

    private static func blocked(_ reason: String) -> ShellResult {
        ShellResult(stdout: "", stderr: "zest: blocked, \(reason)", status: blockedStatus)
    }

    public func run(_ script: Script, cwd: String, timeout: TimeInterval) -> ShellResult {
        let settings = config.config
        var env = ProcessInfo.processInfo.environment
        let process = Process()
        switch settings.mode {
        case .paranoid:
            return Self.blocked("paranoid mode runs no external programs")
        case .safe:
            let policy = ExecutionPolicy(extraTools: Set(settings.safeAllow))
            switch policy.prepare(script, searchPath: Self.searchPath(env["PATH"]), environment: env) {
            case .deny(let reason):
                return Self.blocked("safe mode: \(reason)")
            case .run(let command):
                // No network for anything that runs, enforced by the OS and not by the tool's good manners.
                guard FileManager.default.isExecutableFile(atPath: ExecutionPolicy.sandboxExecutable) else {
                    return Self.blocked("safe mode: \(ExecutionPolicy.sandboxExecutable) is missing, so tools cannot be run without network access")
                }
                let sandboxed = policy.sandboxed(command)
                process.executableURL = URL(fileURLWithPath: sandboxed.executable)
                process.arguments = sandboxed.arguments
                env = sandboxed.environment
            }
        case .standard:
            switch script {
            case .shell(let command):
                process.executableURL = URL(fileURLWithPath: "/bin/zsh")
                // -f: skip the user's startup files so scripts run fast and predictably.
                process.arguments = ["-f", "-c", command]
            case .argv(let argv):
                guard let first = argv.first else { return ShellResult(stdout: "", status: 127) }
                process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
                process.arguments = [first] + argv.dropFirst()
            }
            env["NO_COLOR"] = "1"
            env["TERM"] = "dumb"
            env["PAGER"] = "cat"
            env["GIT_PAGER"] = "cat"
            env["PATH"] = Self.searchPath(env["PATH"])
        }
        process.currentDirectoryURL = URL(fileURLWithPath: cwd)
        process.environment = env

        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = FileHandle.nullDevice

        let outData = DataBox()
        let errData = DataBox()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            outData.data = out.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        group.enter()
        DispatchQueue.global().async {
            errData.data = err.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }

        do {
            try process.run()
        } catch {
            return ShellResult(stdout: "", stderr: error.localizedDescription, status: 127)
        }
        let deadline = DispatchTime.now() + timeout
        let finished = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            process.waitUntilExit()
            finished.signal()
        }
        if finished.wait(timeout: deadline) == .timedOut {
            process.terminate()
            _ = finished.wait(timeout: .now() + 1)
        }
        _ = group.wait(timeout: .now() + 1)
        return ShellResult(
            stdout: String(decoding: outData.data, as: UTF8.self),
            stderr: String(decoding: errData.data, as: UTF8.self),
            status: process.isRunning ? -1 : process.terminationStatus)
    }

    /// Apps started from Finder get a minimal PATH; add the usual tool locations.
    public static func searchPath(_ current: String?) -> String {
        let extra = ["/opt/homebrew/bin", "/opt/homebrew/sbin", "/usr/local/bin", NSHomeDirectory() + "/.local/bin"]
        var parts = (current ?? "/usr/bin:/bin:/usr/sbin:/sbin").split(separator: ":").map(String.init)
        for dir in extra where !parts.contains(dir) { parts.append(dir) }
        return parts.joined(separator: ":")
    }
}

private final class DataBox: @unchecked Sendable {
    var data = Data()
}
