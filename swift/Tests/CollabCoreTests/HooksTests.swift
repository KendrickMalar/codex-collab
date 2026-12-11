import Foundation
import Testing
@testable import CollabCore

private func tmpDir() -> String {
    let d = NSTemporaryDirectory() + "hooks-" + UUID().uuidString
    try! FileManager.default.createDirectory(atPath: d, withIntermediateDirectories: true)
    return d
}
private func parse(_ s: String) -> [String: Any]? {
    (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any]
}

@Suite struct HooksTests {
    @Test func nudgeEveryFourth() {
        #expect((1...8).filter { nudgeDue(count: $0) } == [4, 8])
    }

    @Test func sessionStartOutputsValidJSON() async throws {
        let root = tmpDir()
        try FileManager.default.createDirectory(atPath: root + "/prompts", withIntermediateDirectories: true)
        try "本文です".write(toFile: root + "/prompts/session-start.md", atomically: true, encoding: .utf8)
        let out = await Hooks.sessionStart(env: ["CLAUDE_PLUGIN_ROOT": root], health: { nil })
        let h = try #require(parse(out)?["hookSpecificOutput"] as? [String: Any])
        #expect(h["hookEventName"] as? String == "SessionStart")
        #expect((h["additionalContext"] as? String)?.contains("本文です") == true)
    }

    @Test func sessionStartIncludesHealthWarning() async throws {
        let out = await Hooks.sessionStart(env: [:], health: { "Codex にログインしていません" })
        let h = try #require(parse(out)?["hookSpecificOutput"] as? [String: Any])
        #expect((h["additionalContext"] as? String)?.contains("Codex にログインしていません") == true)
    }

    @Test func slowHealthIsSkipped() async throws {
        let out = await Hooks.sessionStart(env: [:], health: { try? await Task.sleep(for: .seconds(5)); return "遅い警告" }, limit: .milliseconds(100))
        #expect(!out.contains("遅い警告"))
        #expect(parse(out) != nil)
    }

    @Test func uncancellableHealthIsBounded() async throws {
        let start = Date()
        let out = await Hooks.sessionStart(env: [:], health: {
            await withCheckedContinuation { (c: CheckedContinuation<String?, Never>) in
                DispatchQueue.global().asyncAfter(deadline: .now() + 5) { c.resume(returning: "遅い警告") }
            }
        }, limit: .milliseconds(300))
        #expect(Date().timeIntervalSince(start) < 1.0)
        #expect(!out.contains("遅い警告"))
    }

    @Test func userPromptSubmitCountsAndNudges() throws {
        let data = tmpDir()
        let env = ["CLAUDE_PLUGIN_DATA": data]
        let stdin = Data(#"{"session_id":"a/b..c"}"#.utf8)
        let outs = (1...4).map { _ in Hooks.userPromptSubmit(stdin: stdin, env: env) }
        #expect(outs[0] == nil && outs[1] == nil && outs[2] == nil)
        let fourth = try #require(outs[3])
        let h = try #require(parse(fourth)?["hookSpecificOutput"] as? [String: Any])
        #expect(h["hookEventName"] as? String == "UserPromptSubmit")
        #expect(FileManager.default.fileExists(atPath: data + "/turns/abc"))
    }

    @Test func badStdinOrNoDataDirIsSilent() {
        let env = ["CLAUDE_PLUGIN_DATA": tmpDir()]
        #expect(Hooks.userPromptSubmit(stdin: Data("not json".utf8), env: env) == nil)
        #expect(Hooks.userPromptSubmit(stdin: Data(), env: env) == nil)
        #expect(Hooks.userPromptSubmit(stdin: Data(#"{"session_id":"x"}"#.utf8), env: [:]) == nil)
    }

    @Test func prunesOldFiles() throws {
        let data = tmpDir()
        let dir = data + "/turns"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let old = dir + "/old"
        try "1".write(toFile: old, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-8 * 86400)], ofItemAtPath: old)
        _ = Hooks.userPromptSubmit(stdin: Data(#"{"session_id":"new"}"#.utf8), env: ["CLAUDE_PLUGIN_DATA": data])
        #expect(!FileManager.default.fileExists(atPath: old))
    }

    @Test func sanitize() {
        #expect(Hooks.sanitizeSessionID("../x y") == "x" + "y")
        #expect(Hooks.sanitizeSessionID("///") == nil)
        #expect(Hooks.sanitizeSessionID(String(repeating: "a", count: 300))?.count == 100)
    }
}
