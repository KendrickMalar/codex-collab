import Foundation
import Testing
@testable import CollabCore

@Suite struct WireProtocolTests {
    @Test func envelopeRoundTrip() throws {
        // 小数のある時刻（ISO 8601 の小数 3 桁で往復する。2 進で割り切れる値で比べる）
        let at = Date(timeIntervalSince1970: 1_765_000_000.5)
        let e = WireEvent(session: "s-1", job: "job-1", kind: .notification, at: at,
                          payload: ["method": "item/agentMessage/delta", "params": ["delta": "a\nb"]])
        let line = try WireCodec.line(e)
        #expect(line.last == 0x0A)
        #expect(line.dropLast().contains(0x0A) == false) // 1 件は 1 行
        let text = String(decoding: line, as: UTF8.self)
        #expect(text.contains(#""kind":"notification""#))
        #expect(text.contains(#""at":"2025-"#)) // 時刻は ISO 8601 の文字列
        let back = try #require(WireCodec.decodeEvent(Data(line.dropLast())))
        #expect(back == e)

        for kind in [WireEvent.Kind.jobStarted, .approvalPending, .approvalResolved, .jobEnded] {
            let k = WireEvent(session: "s", job: "j", kind: kind, at: at)
            #expect(WireCodec.decodeEvent(try WireCodec.line(k)) == k)
        }

        let c = WireCommand(kind: "interrupt", job: "job-1")
        let cl = try WireCodec.line(c)
        #expect(String(decoding: cl, as: UTF8.self) == #"{"job":"job-1","kind":"interrupt","v":1}"# + "\n")
        #expect(WireCodec.decodeCommand(cl) == c)
    }

    @Test func unknownKindDecodesAsIgnorable() throws {
        let json = #"{"v":1,"session":"s","job":"j","kind":"future_kind","at":"2026-12-11T00:00:00Z","extra":{"x":1}}"#
        let e = try #require(WireCodec.decodeEvent(Data(json.utf8)))
        #expect(e.kind == .unknown)
        #expect(e.isIgnorable)
        #expect(WireEvent(session: "s", job: "j", kind: .jobStarted).isIgnorable == false)
        // 秒の数でも、小数なしの ISO でも読める
        let n = #"{"v":1,"session":"s","job":"j","kind":"job_ended","at":1765000000}"#
        #expect(WireCodec.decodeEvent(Data(n.utf8))?.at == Date(timeIntervalSince1970: 1_765_000_000))
        // 壊れた行・欄が欠けた行は nil
        #expect(WireCodec.decodeEvent(Data("not json".utf8)) == nil)
        #expect(WireCodec.decodeEvent(Data(#"{"v":1,"kind":"job_started"}"#.utf8)) == nil)
        #expect(WireCodec.decodeCommand(Data(#"{"v":1}"#.utf8)) == nil)
    }

    @Test func socketPathPrefersPluginData() {
        let p = WindowSocket.path(environment: ["CLAUDE_PLUGIN_DATA": "/Users/x/.claude/plugins/data/codex-collab",
                                                "TMPDIR": "/var/folders/ab/T/"], uid: 501)
        #expect(p == "/Users/x/.claude/plugins/data/codex-collab/window.sock")
    }

    @Test func socketPathFallsBackWhenTooLong() {
        let long = "/Users/x/" + String(repeating: "d", count: 100)
        let p = WindowSocket.path(environment: ["CLAUDE_PLUGIN_DATA": long, "TMPDIR": "/var/folders/ab/T/"], uid: 501)
        #expect(p == "/var/folders/ab/T/codex-collab-501.sock")
        #expect(WindowSocket.path(environment: [:], uid: 7) == "/tmp/codex-collab-7.sock")
        #expect(WindowSocket.path(environment: ["CLAUDE_PLUGIN_DATA": "", "TMPDIR": ""], uid: 7) == "/tmp/codex-collab-7.sock")
        let longTmp = "/" + String(repeating: "t", count: 110)
        #expect(WindowSocket.path(environment: ["CLAUDE_PLUGIN_DATA": long, "TMPDIR": longTmp], uid: 7)
                == "/tmp/codex-collab-7.sock")
        // ちょうど 103 バイトは通り、104 バイトは落ちる
        let d103 = "/" + String(repeating: "a", count: 103 - 1 - "/window.sock".utf8.count)
        #expect(WindowSocket.path(environment: ["CLAUDE_PLUGIN_DATA": d103], uid: 7).utf8.count == 103)
        let d104 = d103 + "a"
        #expect(WindowSocket.path(environment: ["CLAUDE_PLUGIN_DATA": d104], uid: 7) == "/tmp/codex-collab-7.sock")
    }

    @Test func ensureParentDirectoryCreatesPrivateDir() throws {
        let dir = "/tmp/cc-d-\(UUID().uuidString.prefix(8))"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        try WindowSocket.ensureParentDirectory(of: "\(dir)/sub/window.sock")
        let attrs = try FileManager.default.attributesOfItem(atPath: "\(dir)/sub")
        #expect((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o700)
        try WindowSocket.ensureParentDirectory(of: "\(dir)/sub/window.sock") // 既にあっても良い
    }
}
