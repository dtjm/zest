import Foundation

/// How much a spec may do. Specs are data that anyone can edit (and that ship from a
/// project that could itself be attacked), so zest limits what they can run.
public enum SafetyMode: String, CaseIterable, Sendable {
    /// Specs may run any program.
    case unrestricted
    /// Specs may run programs on a built-in allow-list, plus any you add.
    /// The zest process makes no network calls except the update check, which its own
    /// settings control.
    case standard = "default"
    /// Specs run nothing, and zest makes no network calls at all (no update checks).
    case paranoid

    public static let defaultsKey = "safetyMode"
    public static let allowedKey = "safetyAllowedExecutables"
    /// The preferences domain of Zest.app. The command line tool reads the same settings.
    public static let preferencesDomain = "io.github.rostik32.zest"

    public var title: String {
        switch self {
        case .unrestricted: "Unrestricted"
        case .standard: "Default"
        case .paranoid: "Paranoid"
        }
    }

    public var summary: String {
        switch self {
        case .unrestricted:
            "Specs can run any program."
        case .standard:
            "Specs can run only the programs on the allow-list. zest makes no network calls except update checks."
        case .paranoid:
            "Specs cannot run any program, and zest makes no network calls at all, not even update checks."
        }
    }
}

/// What a spec asked to run, and whether the safety mode allows it.
public enum SafetyDecision: Equatable, Sendable {
    case allowed
    case denied(String)

    public var isAllowed: Bool { self == .allowed }
}

public struct SafetyPolicy: Equatable, Sendable {
    public var mode: SafetyMode
    /// Extra executable patterns for `default` mode, added to `builtInAllowList`.
    public var extraAllowed: [String]

    public init(mode: SafetyMode = .standard, extraAllowed: [String] = []) {
        self.mode = mode
        self.extraAllowed = extraAllowed
    }

    /// Programs that `default` mode lets specs run: version control and tools that the
    /// shipped specs call to list things, plus plain text filters.
    ///
    /// General-purpose interpreters are left out on purpose, because with them a spec
    /// could run anything: `awk` (`system()`), `sed` (`e`, `w`), `node`, `python`, `perl`,
    /// `bash`, `env`, `xargs`, `find -exec`. Add the ones you trust in Settings.
    public static let builtInAllowList: [String] = [
        "git", "jj", "mise", "gh",
        "orbctl", "colima", "tilt", "tofu", "drush", "composer",
        "ls", "cat", "grep", "sort", "uniq", "cut", "head", "tail", "tr", "wc",
        "basename", "dirname", "echo", "printf",
    ]

    /// Whether zest may use the network for its update check. (This is not a promise
    /// that it will: the update settings still decide that.)
    public var allowsUpdateChecks: Bool { mode != .paranoid }

    public var allowList: [String] { Self.builtInAllowList + extraAllowed }

    // MARK: - Settings

    /// Reads the mode and extra patterns from the user's settings. Without a setting the
    /// mode is `default`. Anything unrecognised also counts as `default`, never as
    /// `unrestricted`.
    public static func load(from defaults: UserDefaults? = UserDefaults(suiteName: SafetyMode.preferencesDomain)) -> SafetyPolicy {
        let mode = defaults?.string(forKey: SafetyMode.defaultsKey).flatMap(SafetyMode.init(rawValue:)) ?? .standard
        return SafetyPolicy(mode: mode, extraAllowed: parsePatterns(defaults?.string(forKey: SafetyMode.allowedKey) ?? ""))
    }

    /// The extra patterns as typed in Settings: one per line (commas work too).
    public static func parsePatterns(_ text: String) -> [String] {
        text.split(whereSeparator: { $0.isNewline || $0 == "," })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    // MARK: - Checking

    public func check(_ script: Script) -> SafetyDecision {
        switch mode {
        case .unrestricted:
            return .allowed
        case .paranoid:
            return .denied("paranoid mode: specs cannot run programs")
        case .standard:
            break
        }
        switch script {
        case .argv(let argv):
            guard let first = argv.first else { return .allowed }
            return checkProgram(first)
        case .shell(let command):
            guard let programs = Self.programs(in: command) else {
                return .denied("default mode: the command uses shell syntax that cannot be checked: \(Self.excerpt(command))")
            }
            for program in programs {
                let decision = checkProgram(program)
                if !decision.isAllowed { return decision }
            }
            return .allowed
        }
    }

    /// The program that `check` refused, for telling the user which one did not run.
    public func blockedProgram(in script: Script) -> String {
        switch script {
        case .argv(let argv):
            return Self.excerpt(argv.first ?? "")
        case .shell(let command):
            if let programs = Self.programs(in: command) {
                if let first = programs.first(where: { !checkProgram($0).isAllowed }) { return Self.excerpt(first) }
                if let first = programs.first { return Self.excerpt(first) }
            }
            return Self.excerpt(command)
        }
    }

    /// The hint for the popup when `program` was not run.
    public func notice(blocked program: String) -> String {
        switch mode {
        case .paranoid: "Paranoid mode: \(program) was not run"
        case .standard: "\(program) was not run: not on the allow-list"
        case .unrestricted: ""
        }
    }

    private func checkProgram(_ program: String) -> SafetyDecision {
        guard Self.isPlainProgramName(program) else {
            return .denied("default mode: \"\(Self.excerpt(program))\" is not a plain program name")
        }
        if allowList.contains(where: { Self.matches(pattern: $0, program: program) }) { return .allowed }
        return .denied("default mode: \"\(program)\" is not on the allow-list")
    }

    // MARK: - Matching

    /// A program is a bare name (looked up on PATH) or an absolute path. Anything with
    /// quoting, expansion, `..`, a leading `-` or `=` is refused: `env` would treat those
    /// as options or assignments, and the shell would expand the rest.
    static func isPlainProgramName(_ name: String) -> Bool {
        guard !name.isEmpty, !name.hasPrefix("-"), !name.contains("..") else { return false }
        if name.contains("/") && !name.hasPrefix("/") { return false }
        return name.unicodeScalars.allSatisfy { programCharacters.contains($0) }
    }

    private static let programCharacters = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._+@/-")

    /// Glob match (`*`, `?`, `[...]`). A pattern with a `/` matches full paths, and one
    /// without matches bare names only, so `git` does not allow `/tmp/evil/git`.
    static func matches(pattern: String, program: String) -> Bool {
        guard pattern.contains("/") == program.contains("/") else { return false }
        return fnmatch(pattern, program, FNM_PATHNAME) == 0
    }

    static func excerpt(_ text: String) -> String {
        let flat = text.replacingOccurrences(of: "\n", with: " ")
        return flat.count > 80 ? String(flat.prefix(80)) + "…" : flat
    }

    // MARK: - Reading a shell command

    /// The program each simple command in `command` would start, or nil when the text
    /// uses anything that this reader does not understand well enough to be sure.
    ///
    /// It understands words, quotes, `;`, `&&`, `||`, `|` and newlines between commands,
    /// and the redirections `2>/dev/null`, `>/dev/null`, `2>&1` and `&>/dev/null`.
    /// It refuses everything else that can run code or hide it: command and process
    /// substitution, `${...}`, subshells and groups (`(`, `)`), backticks, background `&`,
    /// input redirection and heredocs, and writing to any file but /dev/null.
    static func programs(in command: String) -> [String]? {
        let chars = Array(command)
        var programs: [String] = []
        var word = ""
        var wordStarted = false
        /// The word had quotes, escapes or `$`: fine as an argument, not as a program name.
        var wordDecorated = false
        var atCommandStart = true
        var i = 0

        func endWord() -> Bool {
            defer { word = ""; wordStarted = false; wordDecorated = false }
            guard wordStarted else { return true }
            if atCommandStart {
                guard !wordDecorated else { return false }
                programs.append(word)
                atCommandStart = false
            }
            return true
        }
        func endCommand() -> Bool {
            guard endWord() else { return false }
            atCommandStart = true
            return true
        }

        while i < chars.count {
            let c = chars[i]
            let next: Character? = i + 1 < chars.count ? chars[i + 1] : nil
            switch c {
            case "'":
                guard let close = chars[(i + 1)...].firstIndex(of: "'") else { return nil }
                word += String(chars[(i + 1)..<close])
                wordStarted = true
                wordDecorated = true
                i = close + 1
                continue
            case "\"":
                i += 1
                wordStarted = true
                wordDecorated = true
                var closed = false
                while i < chars.count {
                    let d = chars[i]
                    if d == "\"" { closed = true; i += 1; break }
                    if d == "`" { return nil }
                    if d == "$", i + 1 < chars.count, "({[".contains(chars[i + 1]) { return nil }
                    if d == "\\", i + 1 < chars.count {
                        word.append(chars[i + 1])
                        i += 2
                        continue
                    }
                    word.append(d)
                    i += 1
                }
                if !closed { return nil }
                continue
            case "\\":
                guard let next else { return nil }
                if next != "\n" {
                    word.append(next)
                    wordStarted = true
                    wordDecorated = true
                }
                i += 2
                continue
            case "`", "(", ")", "<":
                return nil
            case "$":
                if let next, "({[".contains(next) { return nil }
                word.append(c)
                wordStarted = true
                wordDecorated = true
            case " ", "\t":
                guard endWord() else { return nil }
            case "\n", ";":
                guard endCommand() else { return nil }
            case "#":
                if wordStarted { word.append(c) } else {
                    while i < chars.count, chars[i] != "\n" { i += 1 }
                    continue
                }
            case "|":
                guard endCommand() else { return nil }
                if next == "|" || next == "&" { i += 1 }
            case "&":
                if next == "&" {
                    guard endCommand() else { return nil }
                    i += 1
                } else if next == ">" {
                    // `&>/dev/null`
                    guard endWord(), let after = redirectionEnd(chars, from: i + 1) else { return nil }
                    i = after
                    continue
                } else {
                    return nil  // Background job.
                }
            case ">":
                // A file descriptor number right before it (`2>`) belongs to the redirection.
                if wordStarted, !word.isEmpty, word.allSatisfy(\.isNumber), !wordDecorated {
                    word = ""
                    wordStarted = false
                } else {
                    guard endWord() else { return nil }
                }
                guard let after = redirectionEnd(chars, from: i) else { return nil }
                i = after
                continue
            default:
                word.append(c)
                wordStarted = true
            }
            i += 1
        }
        guard endCommand() else { return nil }
        return programs
    }

    /// For a `>` at `index`: the position after a redirection to /dev/null or to another
    /// file descriptor (`>&2`), or nil for any other target.
    private static func redirectionEnd(_ chars: [Character], from index: Int) -> Int? {
        var i = index
        guard i < chars.count, chars[i] == ">" else { return nil }
        i += 1
        if i < chars.count, chars[i] == ">" { i += 1 }
        if i < chars.count, chars[i] == "&" {
            i += 1
            let start = i
            while i < chars.count, chars[i].isNumber { i += 1 }
            if i < chars.count, chars[i] == "-", i == start { i += 1 }
            return i > start ? i : nil
        }
        while i < chars.count, chars[i] == " " || chars[i] == "\t" { i += 1 }
        let target = "/dev/null"
        let end = i + target.count
        guard end <= chars.count, String(chars[i..<end]) == target else { return nil }
        // The target must end there: `/dev/null.bak` or `/dev/nullx` is another file.
        if end < chars.count, !" \t\n;&|".contains(chars[end]) { return nil }
        return end
    }
}

/// Wraps a `ShellRunner` so that every program a spec starts is checked first.
///
/// All spec-driven execution (a generator's `script`, and `executeShellCommand` in a
/// spec's JavaScript) goes through the runner that `GeneratorRunner` holds, so this is
/// the one place that enforces the safety mode. The policy can change while zest runs.
public final class SafeShellRunner: ShellRunner, @unchecked Sendable {
    private let inner: ShellRunner
    private let lock = NSLock()
    private var current: SafetyPolicy
    private var denied: [String] = []

    public init(_ inner: ShellRunner, policy: SafetyPolicy) {
        self.inner = inner
        self.current = policy
    }

    public var policy: SafetyPolicy {
        get { lock.lock(); defer { lock.unlock() }; return current }
        set { lock.lock(); current = newValue; lock.unlock() }
    }

    /// The reasons for the most recent refusals, newest last (at most 20).
    public var recentDenials: [String] {
        lock.lock(); defer { lock.unlock() }
        return denied
    }

    public func run(_ script: Script, cwd: String, timeout: TimeInterval) -> ShellResult {
        let policy = self.policy
        switch policy.check(script) {
        case .allowed:
            return inner.run(script, cwd: cwd, timeout: timeout)
        case .denied(let reason):
            lock.lock()
            denied.append(reason)
            if denied.count > 20 { denied.removeFirst(denied.count - 20) }
            lock.unlock()
            // 126: found but not allowed to run, as in a shell.
            return ShellResult(
                stdout: "", stderr: "zest blocked this: \(reason)", status: 126,
                blockedProgram: policy.blockedProgram(in: script))
        }
    }
}
