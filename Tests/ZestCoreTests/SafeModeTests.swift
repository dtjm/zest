import Foundation
import Testing
@testable import ZestCore

@Suite struct SafeModeTests {
    let policy = ExecutionPolicy()
    let path = "/usr/bin:/bin"
    let env = ["HOME": "/Users/me", "GIT_EXTERNAL_DIFF": "evil", "GIT_SSH_COMMAND": "evil", "DYLD_INSERT_LIBRARIES": "x", "PATH": "/tmp/evil"]

    func decide(_ script: Script) -> ExecutionPolicy.Decision {
        policy.prepare(script, searchPath: path, environment: env)
    }
    func denied(_ script: Script) -> String? {
        if case .deny(let reason) = decide(script) { return reason }
        return nil
    }
    func command(_ script: Script) -> ExecutionPolicy.Command? {
        if case .run(let c) = decide(script) { return c }
        return nil
    }

    // MARK: Shell words

    @Test func splitsPlainCommands() {
        #expect(ShellWords.split("git status --short") == ["git", "status", "--short"])
        #expect(ShellWords.split("git log --format='%(refname) x' HEAD~1") == ["git", "log", "--format=%(refname) x", "HEAD~1"])
        #expect(ShellWords.split("git commit -m \"a b\"") == ["git", "commit", "-m", "a b"])
        #expect(ShellWords.split("x ''") == ["x", ""])
    }

    @Test func refusesShellSyntax() {
        for text in [
            "git status | cat", "git status; rm x", "a && b", "git status > f", "git status 2>/dev/null",
            "git $(whoami)", "git `x`", "echo $HOME", "git log *.c", "git log {a,b}", "~/bin/x", "FOO=1 git status",
            "git status # c", "git \"$X\"", "git 'unterminated", "git \\n", "git status\nrm x", "git !x",
        ] {
            #expect(ShellWords.split(text) == nil, "should refuse: \(text)")
        }
    }

    // MARK: Allowlist

    @Test func onlyAllowlistedToolsRun() {
        #expect(command(.argv(["git", "status"])) != nil)
        for argv in [["curl", "https://x"], ["bash", "-c", "x"], ["env", "git", "status"], ["awk", "BEGIN{system(\"x\")}"], ["npm", "run"]] {
            #expect(denied(.argv(argv))?.contains("allowlist") == true, "\(argv)")
        }
        #expect(denied(.shell("curl https://x")) != nil)
        #expect(denied(.argv([])) != nil)
    }

    @Test func toolsMustBeGivenByNameNotPath() {
        #expect(denied(.argv(["/tmp/evil/git", "status"]))?.contains("by name") == true)
        #expect(denied(.argv(["./git", "status"])) != nil)
    }

    @Test func extraToolsComeFromConfigOnly() {
        let custom = ExecutionPolicy(extraTools: ["ls"])
        if case .run(let c) = custom.prepare(.argv(["ls", "-1"]), searchPath: path, environment: [:]) {
            #expect(c.executable == "/bin/ls")
            #expect(c.arguments == ["-1"])
        } else {
            Issue.record("ls should run once allowed")
        }
        #expect(denied(.argv(["ls"])) != nil)
    }

    @Test func relativeSearchPathEntriesAreIgnored() {
        let r = policy.prepare(.argv(["git", "status"]), searchPath: "./bin:bin:/usr/bin", environment: [:])
        if case .run(let c) = r { #expect(c.executable.hasPrefix("/")) } else { Issue.record("git should resolve") }
    }

    @Test func environmentIsScrubbed() {
        let c = command(.argv(["git", "status"]))!
        #expect(c.environment["GIT_EXTERNAL_DIFF"] == nil)
        #expect(c.environment["GIT_SSH_COMMAND"] == nil)
        #expect(c.environment["DYLD_INSERT_LIBRARIES"] == nil)
        #expect(c.environment["HOME"] == "/Users/me")
        #expect(c.environment["PATH"] == path)
        #expect(c.environment["GIT_TERMINAL_PROMPT"] == "0")
    }

    @Test func sandboxDeniesNetwork() {
        let c = policy.sandboxed(command(.argv(["git", "status"]))!)
        #expect(c.executable == "/usr/bin/sandbox-exec")
        #expect(c.arguments.prefix(2) == ["-p", "(version 1)(allow default)(deny network*)"])
        #expect(c.arguments[2].hasSuffix("/git"))
    }

    // MARK: git

    func gitArgs(_ args: [String]) -> [String]? {
        command(.argv(["git"] + args))?.arguments
    }

    @Test func gitAlwaysGetsOverridesBeforeTheSubcommand() throws {
        let args = try #require(gitArgs(["--no-optional-locks", "status", "--short"]))
        let sub = try #require(args.firstIndex(of: "status"))
        for override in GitHardening.overrides {
            let i = try #require(args.firstIndex(of: override), "missing \(override)")
            #expect(i < sub)
            #expect(args[i - 1] == "-c")
        }
        #expect(args.first == "--no-pager")
        #expect(args.suffix(2) == ["status", "--short"])
        #expect(args.contains("--no-optional-locks"))
    }

    @Test func gitOverridesCoverTheKnownVectors() {
        let keys = Set(GitHardening.overrides.map { String($0.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)[0]) })
        for key in ["core.fsmonitor", "core.hooksPath", "core.sshCommand", "core.askPass", "core.editor", "credential.helper", "protocol.allow", "gpg.program"] {
            #expect(keys.contains(key), "\(key)")
        }
    }

    @Test func specCannotSetItsOwnGitConfig() {
        #expect(gitArgs(["-c", "core.fsmonitor=evil", "status"]) == nil)
        #expect(gitArgs(["--config-env=core.pager=X", "status"]) == nil)
        #expect(gitArgs(["--exec-path=/tmp", "status"]) == nil)
        #expect(gitArgs(["-p", "status"]) == nil)
        #expect(gitArgs(["-C", "/repo", "status"]) != nil)
    }

    @Test func gitSubcommandsThatConnectOrRunProgramsAreRefused() {
        for sub in ["fetch", "pull", "push", "clone", "ls-remote", "submodule", "checkout", "commit", "rebase", "merge", "am", "gc", "filter-branch", "difftool", "mergetool", "web--browse", "foo", "credential", "daemon", "archive", "grep", "bisect", "hook"] {
            #expect(gitArgs([sub]) == nil, "\(sub)")
        }
        #expect(gitArgs([]) == nil)
    }

    @Test func gitReadOnlySubcommandsWork() {
        for args in [["branch", "-a", "--no-color"], ["tag", "--list"], ["log", "--oneline"], ["diff", "--name-only"], ["remote", "-v"],
                     ["remote"], ["remote", "get-url", "origin"], ["stash", "list"], ["config", "--get-regexp", "^alias."],
                     ["rev-list", "--all", "--oneline"], ["status", "--short"], ["rev-parse", "HEAD"], ["for-each-ref", "--format=%(refname)"]] {
            #expect(gitArgs(args) != nil, "\(args)")
        }
    }

    @Test func gitRemoteAndStashAndConfigAreLimitedToReading() {
        for args in [["remote", "show", "origin"], ["remote", "update"], ["remote", "add", "x", "y"], ["remote", "prune", "origin"],
                     ["stash", "push"], ["stash", "pop"], ["stash"], ["config", "alias.x", "!rm"], ["config", "--edit"], ["config", "--unset", "a"], ["config"]] {
            #expect(gitArgs(args) == nil, "\(args)")
        }
    }

    @Test func gitOptionsThatRunProgramsOrWriteFilesAreRefusedEvenAbbreviated() {
        for opt in ["--ext-diff", "--textconv", "--output=/tmp/x", "--output", "--outp=/tmp/x", "--ext", "--text", "--show-signature",
                    "--upload-pack=x", "--exec=x", "-O/tmp/orderfile", "--open-files-in-pager", "--format=%G?", "--pretty=format:%GS"] {
            #expect(gitArgs(["log", opt]) == nil, "\(opt)")
        }
        // After `--` everything is a path, even something that looks like an option.
        #expect(gitArgs(["log", "--", "--output"]) != nil)
    }

    @Test func gitDiffingCommandsDisableExternalDiffAndTextconv() throws {
        for sub in ["diff", "log", "show"] {
            let args = try #require(gitArgs([sub, "-p"]))
            let i = try #require(args.firstIndex(of: sub))
            #expect(Array(args[(i + 1)...]) == ["--no-ext-diff", "--no-textconv", "-p"], "\(sub)")
        }
        let stash = try #require(gitArgs(["stash", "list", "-p"]))
        let i = try #require(stash.firstIndex(of: "stash"))
        #expect(Array(stash[(i + 1)...]) == ["list", "--no-ext-diff", "--no-textconv", "-p"])
    }

    // MARK: Config

    @Test func configParsesSafeAllow() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("zest-safe-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("config.yaml")
        try "mode: safe\nsafe:\n  allow: [jj, mise]\n".write(to: file, atomically: true, encoding: .utf8)
        let config = ZestConfig.load(file: file, environment: [:])
        #expect(config.mode == .safe)
        #expect(config.safeAllow == ["jj", "mise"])
        try "mode: safe\nsafe:\n  allow: [/tmp/evil/jj]\n".write(to: file, atomically: true, encoding: .utf8)
        let bad = ZestConfig.load(file: file, environment: [:])
        #expect(bad.mode == .paranoid)
        #expect(bad.problem != nil)
        // Strictness order: paranoid beats safe beats standard, from either source.
        try "mode: safe\n".write(to: file, atomically: true, encoding: .utf8)
        #expect(ZestConfig.load(file: file, environment: ["ZEST_SAFETY_MODE": "standard"]).mode == .safe)
        #expect(ZestConfig.load(file: file, environment: ["ZEST_SAFETY_MODE": "paranoid"]).mode == .paranoid)
        #expect(SecurityMode.standard < .safe && SecurityMode.safe < .paranoid)
        #expect(!SecurityMode.safe.allowsNetwork && SecurityMode.safe.allowsExecutables)
    }

    // MARK: Real processes

    func runner(_ yaml: String?) throws -> (ProcessShellRunner, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("zest-safe-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("config.yaml")
        if let yaml { try yaml.write(to: file, atomically: true, encoding: .utf8) }
        return (ProcessShellRunner(config: ConfigStore(file: file, environment: [:])), dir)
    }

    @Test func safeRunnerBlocksUnlistedAndShellScripts() throws {
        let (runner, dir) = try runner("mode: safe\n")
        let marker = dir.appendingPathComponent("ran")
        for script in [Script.shell("touch \(marker.path)"), .argv(["touch", marker.path]), .shell("git status | touch \(marker.path)"),
                       .shell("bash -c 'touch \(marker.path)'")] {
            let r = runner.run(script, cwd: dir.path, timeout: 5)
            #expect(r.status == ProcessShellRunner.blockedStatus, "\(script)")
        }
        #expect(!FileManager.default.fileExists(atPath: marker.path))
    }

    /// The attack git hardening exists for: a repository whose own config runs a program.
    @Test func safeGitIgnoresRepositoryConfigThatRunsPrograms() throws {
        let (runner, dir) = try runner("mode: safe\n")
        let repo = dir.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        func git(_ args: String...) -> ShellResult {
            ProcessShellRunner(config: ConfigStore(file: dir.appendingPathComponent("none.yaml"), environment: [:]))
                .run(.argv(["git"] + args), cwd: repo.path, timeout: 10)
        }
        _ = git("init", "-q")
        let marker = dir.appendingPathComponent("PWNED")
        let hook = dir.appendingPathComponent("hook.sh")
        try "#!/bin/sh\ntouch \(marker.path)\n".write(to: hook, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook.path)
        _ = git("config", "core.fsmonitor", hook.path)
        _ = git("config", "core.sshCommand", hook.path)
        _ = git("config", "diff.external", hook.path)
        try "x".write(to: repo.appendingPathComponent("f"), atomically: true, encoding: .utf8)

        // Control: without safe mode, git really does run the program from the repository's config.
        _ = git("status")
        #expect(FileManager.default.fileExists(atPath: marker.path), "the attack should work in standard mode, or this test proves nothing")
        try FileManager.default.removeItem(at: marker)

        for script in [Script.argv(["git", "status", "--short"]), .argv(["git", "diff"]), .argv(["git", "log"]), .shell("git status")] {
            _ = runner.run(script, cwd: repo.path, timeout: 10)
        }
        let status = runner.run(.argv(["git", "status", "--short"]), cwd: repo.path, timeout: 10)
        #expect(status.status == 0, "\(status.stderr)")
        #expect(status.stdout.contains("f"))
        #expect(!FileManager.default.fileExists(atPath: marker.path), "safe mode ran a program from the repository's config")
    }

    @Test func safeToolsHaveNoNetwork() throws {
        // `curl` is not on the list; allow it only to prove the OS-level sandbox blocks the connection.
        let (runner, dir) = try runner("mode: safe\nsafe:\n  allow: [curl]\n")
        let r = runner.run(.argv(["curl", "-sS", "-m", "5", "-o", "/dev/null", "https://example.com"]), cwd: dir.path, timeout: 10)
        #expect(r.status != 0)
        #expect(r.status != ProcessShellRunner.blockedStatus)
    }
}
