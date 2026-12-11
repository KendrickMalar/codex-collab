import Foundation
import Testing
@testable import CollabCore

private func locator(
    env: [String: String] = [:], existing: Set<String> = [], home: String = "/Users/u",
    run: @escaping CodexLocator.Runner = { _, _, _ in (0, "") }
) -> CodexLocator {
    CodexLocator(environment: env, fileExists: { existing.contains($0) }, home: home, run: run)
}

@Suite struct CodexLocatorTests {
    @Test func emptyPathFindsHomebrew() {
        let l = locator(env: ["PATH": ""], existing: ["/opt/homebrew/bin/codex"])
        #expect(l.locate()?.path == "/opt/homebrew/bin/codex")
    }

    @Test func envOverrideWins() {
        let l = locator(env: ["CODEX_COLLAB_CODEX": "/x/codex", "PATH": "/a:/b"],
                        existing: ["/x/codex", "/a/codex", "/opt/homebrew/bin/codex"])
        #expect(l.locate()?.path == "/x/codex")
        #expect(l.candidates().first == "/x/codex")
    }

    @Test func candidateOrderAndDedup() {
        let l = locator(env: ["PATH": "/opt/homebrew/bin:/a"], home: "/h")
        #expect(l.candidates() == [
            "/opt/homebrew/bin/codex", "/a/codex", "/usr/local/bin/codex", "/h/.local/bin/codex",
            "/h/.codex/packages/standalone/current/bin/codex",
            "/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex",
        ])
    }

    @Test func parsesVersion() throws {
        #expect(try SemVer.parse("codex-cli 0.171.0\n") == SemVer(0, 171, 0))
    }

    @Test func parsesPrereleaseVersion() throws {
        let v = try SemVer.parse("codex-cli 0.177.0-alpha.2.1\n")
        #expect(v.major == 0 && v.minor == 177 && v.patch == 0)
        #expect(v >= minimumCodex)
    }

    @Test func rejectsOldVersion() async {
        let l = locator(existing: ["/opt/homebrew/bin/codex"]) { _, args, _ in
            args == ["--version"] ? (0, "codex-cli 0.170.9\n") : (0, "")
        }
        guard case .tooOld(let v) = await l.checkHealth() else { Issue.record("not tooOld"); return }
        #expect(v == SemVer(0, 170, 9))
    }

    @Test func healthOkAndNotLoggedIn() async {
        let ok = locator(existing: ["/opt/homebrew/bin/codex"]) { _, args, _ in
            args == ["--version"] ? (0, "codex-cli 0.177.0-alpha.2.1\n") : (0, "secret")
        }
        guard case .ok(let u, _) = await ok.checkHealth() else { Issue.record("not ok"); return }
        #expect(u.path == "/opt/homebrew/bin/codex")
        let out = locator(existing: ["/opt/homebrew/bin/codex"]) { _, args, _ in
            args == ["--version"] ? (0, "codex-cli 0.177.0\n") : (1, "")
        }
        guard case .notLoggedIn = await out.checkHealth() else { Issue.record("not notLoggedIn"); return }
    }

    @Test func notFoundWhenMissing() async {
        guard case .notFound = await locator().checkHealth() else { Issue.record("not notFound"); return }
    }

    @Test func notFoundMessageIsPlainJapanese() throws {
        let m = try #require(locator().userMessage(.notFound))
        #expect(!m.contains("ターミナル"))
        #expect(locator().userMessage(.ok(URL(fileURLWithPath: "/x"), SemVer(0, 171, 0))) == nil)
        let old = try #require(locator().userMessage(.tooOld(SemVer(0, 170, 9))))
        #expect(old.contains("0.170.9") && old.contains("0.171.0") && !old.contains("ターミナル"))
        #expect(try #require(locator().userMessage(.notLoggedIn)).contains("ログイン"))
    }

    @Test func unparseableVersionIsNotFound() async {
        let l = locator(existing: ["/opt/homebrew/bin/codex"]) { _, _, _ in (0, "garbage\n") }
        guard case .notFound = await l.checkHealth() else { Issue.record("not notFound"); return }
    }

    @Test func defaultRunTimesOutWithGrandchild() async {
        let start = ContinuousClock.now
        let r = await CodexLocator.defaultRun(
            URL(fileURLWithPath: "/bin/sh"), ["-c", "sleep 30 & echo x; sleep 30"], .seconds(1))
        #expect(ContinuousClock.now - start < .seconds(3))
        #expect(r.status != 0)
    }
}
