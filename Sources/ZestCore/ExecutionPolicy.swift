import Foundation

/// Decides, before anything is started, whether safe mode lets a script run and how.
///
/// Safe mode is an allowlist. A script may run only if it is one plain command (no pipes,
/// redirects, variables, globs or other shell syntax) naming a tool on the list, and the tool is
/// started directly with a scrubbed environment. `git` is on the list by default, always with its
/// config overridden so no repository or config file can make it run another program. Tools you add
/// under `safe: allow:` run as they are. The caller also runs every tool in a sandbox without
/// network access, so a tool on the list cannot make network calls whatever it is asked to do.
public struct ExecutionPolicy: Sendable, Equatable {
    public struct Command: Equatable, Sendable {
        public var executable: String
        public var arguments: [String]
        public var environment: [String: String]
    }

    public enum Decision: Equatable, Sendable {
        case run(Command)
        case deny(String)
    }

    /// Tools safe mode knows how to run without letting them execute other code.
    public static let builtInTools: Set<String> = ["git"]

    /// Tools you vouched for in `safe: allow:`. They run unmodified (but with no network).
    public var extraTools: Set<String>

    public init(extraTools: Set<String> = []) {
        self.extraTools = extraTools
    }

    public func prepare(_ script: Script, searchPath: String, environment: [String: String]) -> Decision {
        let argv: [String]
        switch script {
        case .shell(let text):
            guard let words = ShellWords.split(text) else {
                return .deny("only a single plain command is allowed (no pipes, redirects, variables, globs or other shell syntax)")
            }
            argv = words
        case .argv(let list):
            argv = list
        }
        guard let name = argv.first, !name.isEmpty else { return .deny("empty command") }
        guard !name.contains("/") else {
            return .deny("\(name): give the tool by name, not by path")
        }
        guard Self.builtInTools.contains(name) || extraTools.contains(name) else {
            return .deny("\(name) is not on the safe-mode allowlist (add it under `safe: allow:` in config.yaml if you trust it)")
        }
        guard let executable = Self.resolve(name, in: searchPath) else {
            return .deny("\(name) not found")
        }
        var arguments = Array(argv.dropFirst())
        if name == "git" {
            switch GitHardening.rewrite(arguments) {
            case .deny(let reason): return .deny("git: \(reason)")
            case .run(let rewritten): arguments = rewritten
            }
        }
        return .run(Command(executable: executable, arguments: arguments, environment: Self.scrubbedEnvironment(environment, searchPath: searchPath, tool: name)))
    }

    /// The first executable called `name` in an absolute directory of the search path.
    static func resolve(_ name: String, in searchPath: String) -> String? {
        for dir in searchPath.split(separator: ":") where dir.hasPrefix("/") {
            let path = dir + "/" + name
            var isDirectory: ObjCBool = false
            if FileManager.default.isExecutableFile(atPath: path),
               FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), !isDirectory.boolValue {
                return path
            }
        }
        return nil
    }

    /// Only these variables reach a tool. Anything else could change what it runs
    /// (`GIT_EXTERNAL_DIFF`, `GIT_SSH_COMMAND`, `GIT_EXEC_PATH`, `DYLD_*`, `BASH_ENV`, ...).
    static let passedThrough: Set<String> = [
        "HOME", "USER", "LOGNAME", "LANG", "LC_ALL", "LC_CTYPE", "LC_COLLATE", "LC_MESSAGES", "TMPDIR", "XDG_CONFIG_HOME",
    ]

    static func scrubbedEnvironment(_ environment: [String: String], searchPath: String, tool: String) -> [String: String] {
        var env = environment.filter { passedThrough.contains($0.key) }
        env["PATH"] = searchPath
        env["NO_COLOR"] = "1"
        env["TERM"] = "dumb"
        env["PAGER"] = "cat"
        if tool == "git" {
            env["GIT_PAGER"] = "cat"
            env["GIT_OPTIONAL_LOCKS"] = "0"
            env["GIT_TERMINAL_PROMPT"] = "0"
        }
        return env
    }

    /// Runs `command` without network access. The profile denies every network operation,
    /// including connections to local sockets such as the Docker daemon.
    public static let sandboxExecutable = "/usr/bin/sandbox-exec"
    public static let sandboxProfile = "(version 1)(allow default)(deny network*)"

    public func sandboxed(_ command: Command) -> Command {
        Command(
            executable: Self.sandboxExecutable,
            arguments: ["-p", Self.sandboxProfile, command.executable] + command.arguments,
            environment: command.environment)
    }
}

/// Splits a shell command line into words, but only if it is plain enough that running the
/// words directly means exactly what the shell would have done. Anything that needs the shell
/// to interpret it (pipes, redirects, variables, globs, substitutions, ...) returns nil.
enum ShellWords {
    private static let special: Set<Character> = ["|", "&", ";", "<", ">", "(", ")", "$", "`", "\\", "*", "?", "[", "]", "{", "}", "!", "^", "\n", "\r"]
    private static let specialAtStart: Set<Character> = ["~", "#", "="]

    static func split(_ text: String) -> [String]? {
        var words: [String] = []
        var current = ""
        var inWord = false
        let chars = Array(text)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            switch c {
            case " ", "\t":
                if inWord { words.append(current); current = ""; inWord = false }
            case "'":
                guard let end = chars[(i + 1)...].firstIndex(of: "'") else { return nil }
                current += String(chars[(i + 1)..<end])
                inWord = true
                i = end
            case "\"":
                guard let end = chars[(i + 1)...].firstIndex(of: "\"") else { return nil }
                let inner = chars[(i + 1)..<end]
                if inner.contains(where: { ["$", "`", "\\", "!"].contains($0) }) { return nil }
                current += String(inner)
                inWord = true
                i = end
            default:
                if special.contains(c) { return nil }
                if !inWord && specialAtStart.contains(c) { return nil }
                current.append(c)
                inWord = true
            }
            i += 1
        }
        if inWord { words.append(current) }
        // `FOO=1 cmd` sets a variable in a shell; run directly it would name a command `FOO=1`.
        if let first = words.first, first.contains("=") { return nil }
        return words
    }
}

/// Runs git so that nothing in a repository, its config or the spec can make it start another
/// program or reach the network.
///
/// The same attack works in a cloned repository: its `.git/config` can set `core.fsmonitor`, a pager,
/// a diff driver or a hook path, and plain `git status` then runs the program. `-c` on the command
/// line beats every config file, so each such setting is overridden there. Options that would put the
/// spec's own `-c` ahead of ours are refused, and so are subcommands that run programs or connect out.
enum GitHardening {
    enum Result: Equatable {
        case run([String])
        case deny(String)
    }

    /// Config that can start a program or open a connection, switched off.
    static let overrides: [String] = [
        "core.fsmonitor=false",
        "core.hooksPath=/dev/null",
        "core.editor=false",
        "core.sshCommand=/usr/bin/false",
        "core.askPass=/usr/bin/false",
        "credential.helper=",
        "protocol.allow=never",
        "gpg.program=/usr/bin/false",
        "gpg.ssh.program=/usr/bin/false",
        "gpg.x509.program=/usr/bin/false",
        "gc.auto=0",
        "maintenance.auto=false",
        "submodule.recurse=false",
    ]

    /// Options before the subcommand. Anything else (`-c`, `--config-env`, `--exec-path`, ...) is refused.
    private static let allowedGlobals: Set<String> = [
        "--no-optional-locks", "--no-pager", "--literal-pathspecs", "--glob-pathspecs",
        "--noglob-pathspecs", "--icase-pathspecs",
    ]

    /// Read-only inspection commands. Everything else (fetch, pull, push, clone, ls-remote, submodule,
    /// checkout, commit, rebase, external `git-foo` programs, ...) is refused.
    private static let subcommands: Set<String> = [
        "status", "log", "show", "diff", "rev-list", "rev-parse", "for-each-ref", "ls-files", "ls-tree",
        "show-ref", "describe", "merge-base", "name-rev", "shortlog", "branch", "tag", "remote", "stash", "config",
    ]

    /// Options that run a program, write a file or ask for a signature check.
    private static let deniedOptions: [String] = [
        "--output", "--ext-diff", "--textconv", "--show-signature", "--open-files-in-pager",
        "--exec", "--upload-pack", "--receive-pack", "--exec-path", "--paginate", "--config-env",
    ]

    /// Subcommands whose diff output could use `diff.external` or a textconv filter unless told not to.
    private static let diffing: Set<String> = ["diff", "log", "show", "stash"]

    /// The denied option `arg` spells, if any. git accepts any unambiguous prefix of a long option
    /// (`--outp=x` is `--output=x`), so every prefix counts.
    static func deniedOption(_ arg: String) -> String? {
        guard arg.hasPrefix("--") else { return nil }
        let name = String(arg.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)[0])
        guard name.count >= 3 else { return nil }
        return deniedOptions.first { $0.hasPrefix(name) }
    }

    static func rewrite(_ args: [String]) -> Result {
        var globals: [String] = []
        var i = 0
        while i < args.count, args[i].hasPrefix("-") {
            let a = args[i]
            if allowedGlobals.contains(a) {
                globals.append(a)
            } else if a == "-C", i + 1 < args.count {
                globals += [a, args[i + 1]]
                i += 1
            } else if a.hasPrefix("--git-dir=") || a.hasPrefix("--work-tree=") {
                globals.append(a)
            } else {
                return .deny("option \(a) is not allowed before the subcommand")
            }
            i += 1
        }
        guard i < args.count else { return .deny("no subcommand") }
        let sub = args[i]
        var rest = Array(args[(i + 1)...])
        guard subcommands.contains(sub) else { return .deny("subcommand \(sub) is not allowed") }

        for arg in rest {
            if arg == "--" { break }
            if let bad = deniedOption(arg) { return .deny("option \(bad) is not allowed") }
            // `-O<file>` is diff's orderfile, `-O` in grep opens a pager; neither is needed.
            if arg.hasPrefix("-O") { return .deny("option \(arg) is not allowed") }
            if arg.contains("%G") { return .deny("signature placeholders (%G) are not allowed") }
        }

        switch sub {
        case "remote":
            // `remote show`, `update`, `prune` talk to the remote; `add` can set a helper.
            let listing = rest.allSatisfy { ["-v", "--verbose"].contains($0) }
            let urls = rest.first == "get-url"
            guard listing || urls else { return .deny("only `remote`, `remote -v` and `remote get-url` are allowed") }
        case "stash":
            guard rest.first == "list" else { return .deny("only `stash list` is allowed") }
        case "config":
            let reads: Set<String> = ["--get", "--get-all", "--get-regexp", "--list", "-l"]
            guard let first = rest.first, reads.contains(first) else { return .deny("config is read-only here (--get, --get-all, --get-regexp, --list)") }
        default:
            break
        }

        if diffing.contains(sub) {
            let flags = ["--no-ext-diff", "--no-textconv"]
            if sub == "stash" { rest.insert(contentsOf: flags, at: 1) } else { rest.insert(contentsOf: flags, at: 0) }
        }
        let config = overrides.flatMap { ["-c", $0] }
        return .run(["--no-pager"] + config + globals + [sub] + rest)
    }
}
