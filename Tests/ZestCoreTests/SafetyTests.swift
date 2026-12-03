import Foundation
import Testing
@testable import ZestCore

@Suite struct SafetyTests {
    let standard = SafetyPolicy(mode: .standard)

    @Test func readsPrograms() {
        #expect(SafetyPolicy.programs(in: "git branch --format='%(refname:short)'") == ["git"])
        #expect(SafetyPolicy.programs(in: "jj bookmark list --quiet -T 'name ++ \"\\n\"' 2>/dev/null") == ["jj"])
        #expect(SafetyPolicy.programs(in: "orbctl list 2>/dev/null | awk 'NR>1{print $1}'") == ["orbctl", "awk"])
        #expect(SafetyPolicy.programs(in: "a && b || c; d\ne | f") == ["a", "b", "c", "d", "e", "f"])
        #expect(SafetyPolicy.programs(in: "ls 2>&1 >/dev/null") == ["ls"])
        #expect(SafetyPolicy.programs(in: "ls &>/dev/null") == ["ls"])
        #expect(SafetyPolicy.programs(in: "ls # fine") == ["ls"])
        #expect(SafetyPolicy.programs(in: "") == [])
    }

    @Test(arguments: [
        "ls $(rm x)", "ls `rm x`", "ls \"$(rm x)\"", "ls \"`rm x`\"", "ls ${x}", "(rm x)", "ls *(e:rm:)",
        "ls & rm x", "ls > out", "ls >> out", "ls >/dev/nullx", "ls < in", "cat <<EOF", "ls <(rm)", "'rm' x",
        "\"rm\" x", "r\\m x", "$X x", "ls 'unclosed", "ls \"unclosed", "ls \\",
    ])
    func refusesWhatItCannotCheck(command: String) {
        #expect(SafetyPolicy.programs(in: command) == nil)
        #expect(!standard.check(.shell(command)).isAllowed)
    }

    @Test func singleQuotesHideNothingDangerous() {
        // `$(` and backticks are text inside single quotes.
        #expect(standard.check(.shell("grep '$(x)' file")).isAllowed)
        #expect(standard.check(.shell("grep '`x`' file")).isAllowed)
    }

    @Test func defaultModeUsesTheAllowList() {
        #expect(standard.check(.shell("git status | sort | uniq")).isAllowed)
        #expect(standard.check(.argv(["git", "branch"])).isAllowed)
        #expect(standard.check(.shell("echo a b; printf '%s\\n' x")).isAllowed)
        #expect(!standard.check(.shell("git status; curl evil.example")).isAllowed)
        #expect(!standard.check(.shell("awk 'BEGIN{system(\"x\")}'")).isAllowed)
        #expect(!standard.check(.argv(["env", "git"])).isAllowed)
        #expect(!standard.check(.argv(["FOO=1", "git"])).isAllowed)
        #expect(!standard.check(.argv(["-i", "git"])).isAllowed)
        #expect(!standard.check(.argv(["/tmp/x/git"])).isAllowed)
        #expect(!standard.check(.argv(["./git"])).isAllowed)
        #expect(!standard.check(.argv(["/usr/bin/../../tmp/x"])).isAllowed)
        #expect(!standard.check(.shell("if git status; then rm x; fi")).isAllowed)
        #expect(!standard.check(.shell("{ ls; }")).isAllowed)
    }

    @Test func extraPatternsExtendTheAllowList() {
        let policy = SafetyPolicy(mode: .standard, extraAllowed: ["docker", "kube*", "/opt/homebrew/bin/*"])
        #expect(policy.check(.shell("docker ps")).isAllowed)
        #expect(policy.check(.argv(["kubectl", "get"])).isAllowed)
        #expect(policy.check(.argv(["/opt/homebrew/bin/node"])).isAllowed)
        #expect(!policy.check(.argv(["/opt/homebrew/bin/sub/node"])).isAllowed)
        #expect(!policy.check(.argv(["/usr/local/bin/node"])).isAllowed)
        #expect(!policy.check(.argv(["node"])).isAllowed)
        // A bare pattern never allows a path, and a path pattern never allows a bare name.
        #expect(!SafetyPolicy(mode: .standard, extraAllowed: ["*"]).check(.argv(["/tmp/evil"])).isAllowed)
    }

    @Test func paranoidAllowsNothing() {
        let policy = SafetyPolicy(mode: .paranoid, extraAllowed: ["*"])
        #expect(!policy.check(.shell("ls")).isAllowed)
        #expect(!policy.check(.argv(["git"])).isAllowed)
        #expect(!policy.allowsUpdateChecks)
    }

    @Test func unrestrictedAllowsEverything() {
        let policy = SafetyPolicy(mode: .unrestricted)
        #expect(policy.check(.shell("rm -rf $(x) | `y`")).isAllowed)
        #expect(policy.allowsUpdateChecks)
    }

    @Test func settingsLoad() {
        let suite = "zest-test-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(SafetyPolicy.load(from: defaults) == SafetyPolicy(mode: .standard))
        defaults.set("paranoid", forKey: SafetyMode.defaultsKey)
        defaults.set("docker\n kubectl ,\n\n", forKey: SafetyMode.allowedKey)
        #expect(SafetyPolicy.load(from: defaults) == SafetyPolicy(mode: .paranoid, extraAllowed: ["docker", "kubectl"]))
        defaults.set("unrestricted", forKey: SafetyMode.defaultsKey)
        #expect(SafetyPolicy.load(from: defaults).mode == .unrestricted)
        defaults.set("garbage", forKey: SafetyMode.defaultsKey)
        #expect(SafetyPolicy.load(from: defaults).mode == .standard)
    }

    @Test func generatorsAreGated() {
        let fake = FakeShell(outputs: ["git branch": "main\n", "list-items": "a"])
        let runner = GeneratorRunner(shell: fake, policy: SafetyPolicy(mode: .standard))
        #expect(runner.shell.run(.shell("git branch"), cwd: "/", timeout: 1).stdout == "main\n")
        let blocked = runner.shell.run(.shell("list-items"), cwd: "/", timeout: 1)
        #expect(blocked.status == 126 && blocked.stdout.isEmpty)
        #expect(runner.recentDenials.count == 1)
        runner.safety = SafetyPolicy(mode: .paranoid)
        #expect(runner.shell.run(.shell("git branch"), cwd: "/", timeout: 1).status == 126)
        runner.safety = SafetyPolicy(mode: .unrestricted)
        #expect(runner.shell.run(.shell("list-items"), cwd: "/", timeout: 1).stdout == "a")
    }

    @Test func selfTestPasses() {
        for check in SafetySelfTest.run(configured: SafetyPolicy()) {
            #expect(check.ok, "\(check.text)")
        }
    }

    @Test func popupHintSaysWhatDidNotRun() {
        let engine = Fixtures.engine()
        func notice(_ policy: SafetyPolicy, _ buffer: String) -> String? {
            engine.generators.safety = policy
            return engine.complete(CompletionRequest(buffer: buffer, cwd: "/work")).notice
        }
        #expect(notice(SafetyPolicy(mode: .unrestricted), "git checkout ") == nil)
        #expect(notice(SafetyPolicy(mode: .paranoid), "git checkout ")?.hasPrefix("Paranoid mode: ") == true)
        #expect(notice(SafetyPolicy(mode: .paranoid), "git checkout ")?.contains("was not run") == true)
        #expect(notice(SafetyPolicy(mode: .standard), "jst post ")?.contains("not on the allow-list") == true)
        #expect(notice(SafetyPolicy(mode: .standard), "git checkout ") == nil)  // git is on the allow-list
        // Nothing was refused when nothing needs a program.
        #expect(notice(SafetyPolicy(mode: .paranoid), "git ") == nil)
    }
}
