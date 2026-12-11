import Foundation
import Testing
@testable import CollabCore

/// スレッドをまたいで値を貯める。
final class Collected<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [T] = []
    func add(_ x: T) { lock.lock(); items.append(x); lock.unlock() }
    var all: [T] { lock.lock(); defer { lock.unlock() }; return items }
}

/// 条件が成り立つまで待つ（最大 timeout）。
func eventually(_ timeout: Duration = .seconds(3), _ cond: () -> Bool) async -> Bool {
    let end = ContinuousClock.now + timeout
    while ContinuousClock.now < end {
        if cond() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return cond()
}

/// 104 バイトの上限に収まる /tmp の短いパス。
func shortSocketPath() -> String { "/tmp/cc-\(UUID().uuidString.prefix(8)).sock" }

/// 試験用の素の繋ぎ手（MCP サーバー側の代わり）。
final class RawClient: @unchecked Sendable {
    let conn: SocketConnection
    let lines = Collected<Data>()
    init(path: String) throws {
        let fd = try UnixSocket.connect(path: path)
        let lines = self.lines
        conn = SocketConnection(fd: fd, queue: DispatchQueue(label: "test.client"),
                                onLine: { lines.add($0) }, onClose: {})
        conn.resume()
    }
    func send(_ text: String) { _ = conn.write(Data(text.utf8)) }
    func send(_ e: WireEvent) throws { _ = conn.write(try WireCodec.line(e)) }
    var commands: [WireCommand] { lines.all.compactMap(WireCodec.decodeCommand) }
}

@Suite struct SocketServerTests {
    @Test func staleSocketFileReplaced() async throws {
        let path = shortSocketPath()
        defer { unlink(path) }
        // 待ち手が落ちて残ったソケットファイルを作る（bind して閉じる）
        let stale = try UnixSocket.listen(path: path)
        close(stale)
        #expect(FileManager.default.fileExists(atPath: path))
        #expect((try? UnixSocket.connect(path: path)) == nil)

        let got = Collected<WireEvent>()
        let server = SocketServer(path: path)
        try server.start(onEvent: { e, _ in got.add(e) })
        defer { server.stop() }
        let c = try RawClient(path: path)
        try c.send(WireEvent(session: "s", job: "j1", kind: .jobStarted))
        #expect(await eventually { got.all.map(\.job) == ["j1"] })
        c.conn.close()
    }

    @Test func liveListenerIsNotStolen() async throws {
        let path = shortSocketPath()
        let got = Collected<WireEvent>()
        let first = SocketServer(path: path)
        try first.start(onEvent: { e, _ in got.add(e) })
        defer { first.stop() }

        let second = SocketServer(path: path)
        #expect(throws: SocketError.addressInUse(path)) {
            try second.start(onEvent: { _, _ in })
        }
        // 最初の待ち手はそのまま使える
        let c = try RawClient(path: path)
        try c.send(WireEvent(session: "s", job: "j1", kind: .jobStarted))
        #expect(await eventually { got.all.count == 1 })
        c.conn.close()
    }

    @Test func twoClientsBothDelivered() async throws {
        let path = shortSocketPath()
        let got = Collected<(WireEvent, ConnectionID)>()
        let gone = Collected<ConnectionID>()
        let server = SocketServer(path: path)
        try server.start(onEvent: { e, id in got.add((e, id)) }, onDisconnect: { gone.add($0) })
        defer { server.stop() }

        let attrs = try FileManager.default.attributesOfItem(atPath: path)
        #expect((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o600)

        let a = try RawClient(path: path)
        let b = try RawClient(path: path)
        try a.send(WireEvent(session: "sa", job: "a1", kind: .jobStarted))
        // 壊れた行・知らない種類は捨てて続ける。行の途中で切れても繋がる。
        b.send("garbage\n")
        b.send(#"{"v":1,"session":"sb","job":"b0","kind":"future_kind","at":"2026-12-11T00:00:00Z"}"# + "\n")
        let line = try WireCodec.line(WireEvent(session: "sb", job: "b1", kind: .jobStarted))
        b.send(String(decoding: line.prefix(10), as: UTF8.self))
        try await Task.sleep(for: .milliseconds(30))
        b.send(String(decoding: line.dropFirst(10), as: UTF8.self))
        try a.send(WireEvent(session: "sa", job: "a1", kind: .jobEnded))

        #expect(await eventually { got.all.count == 3 })
        let all = got.all
        #expect(Set(all.map(\.0.job)) == ["a1", "b1"])
        let aIds = Set(all.filter { $0.0.session == "sa" }.map(\.1))
        let bIds = Set(all.filter { $0.0.session == "sb" }.map(\.1))
        #expect(aIds.count == 1 && bIds.count == 1 && aIds != bIds)
        // 同じ繋ぎの中では順番どおり
        #expect(all.filter { $0.0.session == "sa" }.map(\.0.kind) == [.jobStarted, .jobEnded])

        // 指定した繋ぎだけへ命令が届く
        server.send(WireCommand(kind: "interrupt", job: "b1"), to: bIds.first!)
        #expect(await eventually { b.commands == [WireCommand(kind: "interrupt", job: "b1")] })
        try await Task.sleep(for: .milliseconds(50))
        #expect(a.commands.isEmpty)

        a.conn.close()
        #expect(await eventually { gone.all == [aIds.first!] })
        b.conn.close()
    }

    @Test func stopRemovesSocketFile() throws {
        let path = shortSocketPath()
        let server = SocketServer(path: path)
        try server.start(onEvent: { _, _ in })
        #expect(FileManager.default.fileExists(atPath: path))
        server.stop()
        #expect(!FileManager.default.fileExists(atPath: path))
        server.stop() // 2 度目も良い
    }
}
