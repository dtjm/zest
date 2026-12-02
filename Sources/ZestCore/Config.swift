import Foundation
import Yams

/// How much zest is allowed to do on your behalf while completing.
///
/// Specs are data, but a spec can ask zest to run a program to list branches, containers,
/// npm scripts and so on. A mode puts a hard limit on that, so you can say what zest can
/// execute and whether it can reach the network, whatever the specs on disk contain.
public enum SecurityMode: String, Sendable, CaseIterable, Comparable {
    /// The default. Specs may run generator scripts, and the app checks for updates.
    case standard
    /// Only allowlisted tools run, git with its config overridden so it cannot start other
    /// programs, and every tool runs without network access. zest itself makes no requests.
    case safe
    /// No external program runs and no network request is made. Spec generators that run
    /// scripts return nothing; static suggestions, files, folders and history still work.
    case paranoid

    var strictness: Int {
        switch self {
        case .standard: return 0
        case .safe: return 1
        case .paranoid: return 2
        }
    }

    public static func < (a: SecurityMode, b: SecurityMode) -> Bool { a.strictness < b.strictness }

    /// Whether spec generators may start external programs at all (safe mode: only some).
    public var allowsExecutables: Bool { self != .paranoid }

    /// Whether zest itself (the update check) may make network requests.
    public var allowsNetwork: Bool { self == .standard }

    public var summary: String {
        switch self {
        case .standard: return "specs may run generator scripts; zest checks GitHub for updates"
        case .safe: return "only allowlisted tools run (git hardened), with no network access; zest makes no network requests"
        case .paranoid: return "no external programs and no network requests"
        }
    }
}

/// The settings in `~/.config/zest/config.yaml`.
///
/// ```yaml
/// mode: safe       # standard (default) | safe | paranoid
/// safe:
///   allow: [jj]    # extra tools safe mode may run (they still get no network)
/// ```
///
/// The `ZEST_SAFETY_MODE` environment variable can also set the mode. When both are present the
/// stricter one wins, so neither can loosen the other, and a spec cannot touch either.
/// A config file that cannot be read or understood counts as `paranoid`: a mistake in the
/// file never leaves you less protected than you asked to be.
public struct ZestConfig: Sendable, Equatable {
    public var mode: SecurityMode
    /// Where the mode came from, for `zest config`.
    public var modeSource: String
    /// Extra tools safe mode may run, from `safe: allow:`. Only the file can add to this.
    public var safeAllow: [String] = []
    /// Set when the config file is broken. The mode is then `paranoid`.
    public var problem: String?

    public static let standard = ZestConfig(mode: .standard, modeSource: "default", safeAllow: [], problem: nil)

    public static var fileURL: URL {
        SpecStore.userSpecsDirectory.deletingLastPathComponent().appendingPathComponent("config.yaml")
    }

    private struct File: Decodable {
        var mode: String?
        var safe: Safe?

        struct Safe: Decodable {
            var allow: [String]?
        }
    }

    public static func load(
        file: URL = ZestConfig.fileURL,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> ZestConfig {
        var config = ZestConfig.standard

        func tighten(_ mode: SecurityMode, _ source: String) {
            if mode > config.mode {
                config.mode = mode
                config.modeSource = source
            }
        }
        func fail(_ message: String) {
            config.problem = message
            tighten(.paranoid, "failsafe: \(message)")
        }

        if FileManager.default.fileExists(atPath: file.path) {
            do {
                let text = try String(contentsOf: file, encoding: .utf8)
                // An empty or comment-only file has no settings; it is not an error.
                let isEmpty = try Yams.load(yaml: text) == nil
                let parsed = isEmpty ? File() : try YAMLDecoder().decode(File.self, from: text)
                for tool in parsed.safe?.allow ?? [] {
                    // By name only: a path would let a spec-writer's file in a project run.
                    if tool.isEmpty || tool.contains("/") || tool.contains(" ") {
                        fail("\(file.path): safe.allow entry \"\(tool)\" must be a bare tool name such as jj")
                    } else {
                        config.safeAllow.append(tool)
                    }
                }
                if let name = parsed.mode {
                    if let mode = SecurityMode(rawValue: name) {
                        tighten(mode, file.path)
                    } else {
                        fail("\(file.path): unknown mode \"\(name)\" (use \(SecurityMode.allCases.map(\.rawValue).joined(separator: " or ")))")
                    }
                }
            } catch {
                fail("\(file.path): \(error)")
            }
        }

        if let name = environment["ZEST_SAFETY_MODE"], !name.isEmpty {
            if let mode = SecurityMode(rawValue: name) {
                tighten(mode, "ZEST_SAFETY_MODE")
            } else {
                fail("ZEST_SAFETY_MODE: unknown mode \"\(name)\"")
            }
        }
        return config
    }
}

/// The current config, re-read whenever the file changes so a long-running app follows edits.
public final class ConfigStore: @unchecked Sendable {
    public static let shared = ConfigStore()

    private let file: URL
    private let environment: [String: String]
    private let lock = NSLock()
    private var cached: ZestConfig?
    private var stamp: Date??

    public init(file: URL = ZestConfig.fileURL, environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.file = file
        self.environment = environment
    }

    public var config: ZestConfig {
        lock.lock()
        defer { lock.unlock() }
        let modified = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date
        if let cached, let stamp, stamp == modified { return cached }
        let loaded = ZestConfig.load(file: file, environment: environment)
        cached = loaded
        stamp = .some(modified)
        return loaded
    }

    public var mode: SecurityMode { config.mode }
}
