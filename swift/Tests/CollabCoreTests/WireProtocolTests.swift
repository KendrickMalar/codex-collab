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

    @Test func socketPathIgnoresEnvironment() {
        // confstr の利用者ごとのフォルダ ＋ codex-collab.sock。環境変数（CLAUDE_PLUGIN_DATA・TMPDIR）は読まない。
        #expect(WindowSocket.path(userTempDir: "/var/folders/ab/cd/T/", uid: 501)
                == "/var/folders/ab/cd/T/codex-collab.sock")
        // 既定（引数なし）は実際の confstr の値で、プロセスの環境に左右されない。
        let real = WindowSocket.path()
        #expect(real.hasSuffix("/codex-collab.sock"))
        #expect(real.utf8.count < WindowSocket.maxPathBytes)
        if let dir = WindowSocket.darwinUserTempDir() {
            #expect(real == (dir as NSString).appendingPathComponent("codex-collab.sock"))
        }
    }

    @Test func socketPathFallsBackWhenConfstrFails() {
        #expect(WindowSocket.path(userTempDir: nil, uid: 7) == "/tmp/codex-collab-7/codex-collab.sock")
        #expect(WindowSocket.path(userTempDir: "", uid: 7) == "/tmp/codex-collab-7/codex-collab.sock")
        // 長すぎるときも同じ
        let long = "/" + String(repeating: "t", count: 110)
        #expect(WindowSocket.path(userTempDir: long, uid: 7) == "/tmp/codex-collab-7/codex-collab.sock")
        // ちょうど 103 バイトは通り、104 バイトは落ちる
        let d103 = "/" + String(repeating: "a", count: 103 - 1 - "/codex-collab.sock".utf8.count)
        #expect(WindowSocket.path(userTempDir: d103, uid: 7).utf8.count == 103)
        #expect(WindowSocket.path(userTempDir: d103 + "a", uid: 7) == "/tmp/codex-collab-7/codex-collab.sock")
    }

    @Test func ensureParentDirectoryRejectsForeignOwner() throws {
        let dir = "/tmp/cc-o-\(UUID().uuidString.prefix(8))"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        // 自分のもの → 通る。別の uid のもの（として見る）→ 投げる。
        try WindowSocket.ensureParentDirectory(of: "\(dir)/codex-collab.sock")
        #expect(throws: SocketError.notOwned(dir)) {
            try WindowSocket.ensureParentDirectory(of: "\(dir)/codex-collab.sock", uid: getuid() &+ 1)
        }
        // /tmp（root の sticky）は誰でも使える
        try WindowSocket.ensureParentDirectory(of: "/tmp/x.sock", uid: getuid() &+ 1)
    }

    @Test func peerUIDIsSelf() throws {
        let path = "/tmp/cc-p-\(UUID().uuidString.prefix(8)).sock"
        defer { unlink(path) }
        let l = try UnixSocket.listen(path: path)
        defer { close(l) }
        let c = try UnixSocket.connect(path: path)
        defer { close(c) }
        #expect(UnixSocket.peerUID(c) == getuid())
        #expect(UnixSocket.peerIsSameUser(c))
        #expect(!UnixSocket.peerIsSameUser(c, uid: getuid() &+ 1))
        #expect(UnixSocket.peerUID(-1) == nil)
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
