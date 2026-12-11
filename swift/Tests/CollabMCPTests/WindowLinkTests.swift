import CollabCore
import Foundation
import MCP
import Testing
@testable import CollabMCP

final class Box<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [T] = []
    func add(_ x: T) { lock.lock(); items.append(x); lock.unlock() }
    var all: [T] { lock.lock(); defer { lock.unlock() }; return items }
}

func until(_ timeout: Duration = .seconds(5), _ cond: () async -> Bool) async -> Bool {
    let end = ContinuousClock.now + timeout
    while ContinuousClock.now < end {
        if await cond() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return await cond()
}

private func tmpSocket() -> String { "/tmp/cl-\(UUID().uuidString.prefix(8)).sock" }

private func ev(_ job: String, _ kind: WireEvent.Kind = .notification, session: String = "s") -> WireEvent {
    WireEvent(session: session, job: job, kind: kind, payload: ["n": .string(job)])
}

/// 最初の 1 件を待つ（来なければ nil）。
private func firstCommand(_ link: WindowLink, within: Duration) async -> WireCommand? {
    let got = Box<WireCommand>()
    let t = Task { for await c in link.commands { got.add(c); return } }
    _ = await until(within) { !got.all.isEmpty }
    t.cancel()
    return got.all.first
}

@Suite struct WindowLinkTests {
    @Test func linkSurvivesMissingWindow() async throws {
        let launches = Box<[String]>()
        let link = WindowLink(socketPath: tmpSocket(), appURL: URL(fileURLWithPath: "/nonexistent/CodexCollab.app"),
                              launcher: { app, args in launches.add([app.path] + args) },
                              retryWindow: .milliseconds(300), retryInterval: .milliseconds(20))
        let clock = ContinuousClock()
        let took = await clock.measure {
            await link.send(ev("j1", .jobStarted))
            for i in 0..<50 { await link.send(ev("j1-\(i)")) }
            link.enqueue(ev("j1", .jobEnded))
        }
        #expect(took < .milliseconds(500)) // 送りは待たない（繋ぎは裏で試す）
        #expect(await until { launches.all.count == 1 })
        #expect(launches.all.first == ["/nonexistent/CodexCollab.app", "--socket", link.socketPath])
        // 試している間の次の依頼では起こし直さない
        await link.send(ev("j1b", .jobStarted))
        try await Task.sleep(for: .milliseconds(100))
        #expect(launches.all.count == 1)
        // 起こしても繋がらないまま試しが終わったら、次の依頼でもう 1 度だけ起こす（止まりきらない）
        try await Task.sleep(for: .milliseconds(400))
        await link.send(ev("j2", .jobStarted))
        #expect(await until { launches.all.count == 2 })
        await link.send(ev("j2", .notification)) // 知らせだけでは起こさない
        try await Task.sleep(for: .milliseconds(400))
        #expect(launches.all.count == 2)
        await link.shutdown()
    }

    @Test func linkWithoutAppNeverLaunches() async throws {
        let launches = Box<[String]>()
        let link = WindowLink(socketPath: tmpSocket(), appURL: nil,
                              launcher: { app, args in launches.add([app.path] + args) },
                              retryWindow: .milliseconds(100), retryInterval: .milliseconds(20))
        await link.send(ev("j1", .jobStarted))
        try await Task.sleep(for: .milliseconds(200))
        #expect(launches.all.isEmpty)
        await link.shutdown()
    }

    @Test func linkBuffersThenFlushes() async throws {
        let path = tmpSocket()
        let link = WindowLink(socketPath: path, appURL: nil, launcher: { _, _ in },
                              retryWindow: .seconds(5), retryInterval: .milliseconds(20), bufferLimit: 3)
        await link.send(ev("j", .jobStarted))
        for i in 1...4 { await link.send(ev("n\(i)")) }
        // 窓が後から起きる。上限 3 件を超えた古いものは捨て、残りを順に流す
        let got = Box<WireEvent>()
        let server = SocketServer(path: path)
        try server.start(onEvent: { e, _ in got.add(e) })
        defer { server.stop() }
        #expect(await until { got.all.count == 3 })
        #expect(got.all.map(\.job) == ["n2", "n3", "n4"])
        // 繋がった後は直に流れる。enqueue も順番を保つ
        for i in 5...30 { link.enqueue(ev("n\(i)")) }
        #expect(await until { got.all.count == 29 })
        #expect(got.all.map(\.job) == (2...30).map { "n\($0)" })
        await link.shutdown()
    }

    @Test func linkRelaunchesOnceAfterWindowQuits() async throws {
        let path = tmpSocket()
        let launches = Box<String>()
        let link = WindowLink(socketPath: path, appURL: URL(fileURLWithPath: "/x/CodexCollab.app"),
                              launcher: { _, _ in launches.add("open") },
                              retryWindow: .seconds(5), retryInterval: .milliseconds(20))
        let got = Box<WireEvent>()
        var server = SocketServer(path: path)
        try server.start(onEvent: { e, _ in got.add(e) })
        await link.send(ev("j1", .jobStarted))
        #expect(await until { got.all.count == 1 })
        #expect(launches.all.isEmpty) // 窓が既にあれば起こさない
        // 利用者が窓を閉じた
        server.stop()
        try await Task.sleep(for: .milliseconds(100))
        await link.send(ev("j1", .jobEnded))      // 知らせだけでは起こさない
        try await Task.sleep(for: .milliseconds(100))
        #expect(launches.all.isEmpty)
        await link.send(ev("j2", .jobStarted))    // 次の依頼で 1 回だけ起こす
        #expect(await until { launches.all.count == 1 })
        server = SocketServer(path: path)
        try server.start(onEvent: { e, _ in got.add(e) })
        defer { server.stop() }
        #expect(await until { got.all.count == 3 })
        #expect(got.all.map(\.kind) == [.jobStarted, .jobEnded, .jobStarted])
        #expect(launches.all.count == 1)
        await link.shutdown()
    }

    @Test func interruptRoutedToOwner() async throws {
        let path = tmpSocket()
        let owners = Box<(String, ConnectionID)>()
        let server = SocketServer(path: path)
        try server.start(onEvent: { e, id in owners.add((e.job, id)) })
        defer { server.stop() }
        let a = WindowLink(socketPath: path, appURL: nil, launcher: { _, _ in })
        let b = WindowLink(socketPath: path, appURL: nil, launcher: { _, _ in })
        await a.send(ev("job-a", .jobStarted, session: "sa"))
        await b.send(ev("job-b", .jobStarted, session: "sb"))
        #expect(await until { owners.all.count == 2 })
        let ownerOfA = try #require(owners.all.first { $0.0 == "job-a" }?.1)
        server.send(WireCommand(kind: "interrupt", job: "job-a"), to: ownerOfA)
        #expect(await firstCommand(a, within: .seconds(3)) == WireCommand(kind: "interrupt", job: "job-a"))
        #expect(await firstCommand(b, within: .milliseconds(200)) == nil)
        await a.shutdown()
        await b.shutdown()
    }

    @Test func windowInterruptStopsJob() async throws {
        // 窓の「止める」→ WindowLink.commands → ToolHost.interrupt(jobId:) → codex へ turn/interrupt
        let path = tmpSocket()
        let owners = Box<(WireEvent, ConnectionID)>()
        let server = SocketServer(path: path)
        try server.start(onEvent: { e, id in owners.add((e, id)) })
        defer { server.stop() }
        let link = WindowLink(socketPath: path, appURL: nil, launcher: { _, _ in })
        let h = try await MCPHarness.make(fixture: nil, events: { link.enqueue($0) })
        let router = routeWindowCommands(link: link, host: h.host)
        let id = try await h.start()
        #expect(await until { owners.all.contains { $0.0.job == id && $0.0.kind == .jobStarted } })
        let owner = try #require(owners.all.first { $0.0.job == id }?.1)
        server.send(WireCommand(kind: "interrupt", job: id), to: owner)
        // fake の codex は turn/completed を返さないので、turn/interrupt が codex へ届いたことで確かめる
        #expect(await until { h.received().contains { $0["method"] as? String == "turn/interrupt" } })
        // 終わりの知らせ（job_ended）は、link を閉じる前に窓へ流れきる
        await h.host.shutdownAll()
        await link.shutdown()
        #expect(await until { owners.all.contains { $0.0.job == id && $0.0.kind == .jobEnded } })
        router.cancel()
    }

    @Test func toolHostInterruptByJobId() async throws {
        let h = try await MCPHarness.make(fixture: nil)
        #expect(await h.host.interrupt(jobId: "job-nope") == false)
        let id = try await h.start()
        #expect(await h.host.interrupt(jobId: id) == true)
        #expect(await until { h.received().contains { $0["method"] as? String == "turn/interrupt" } })
        await h.host.shutdownAll()
    }

    @Test func linkFromEnvironment() throws {
        let root = "/tmp/cc-root-\(UUID().uuidString.prefix(6))"
        defer { try? FileManager.default.removeItem(atPath: root) }
        let env = ["CLAUDE_PLUGIN_ROOT": root, "CLAUDE_PLUGIN_DATA": "/tmp/cc-data"]
        let exe = "\(root)/dist/collab-mcp"
        #expect(WindowLink.appURL(environment: env, executablePath: exe) == nil) // アプリが無ければ起こさない
        #expect(WindowLink.appURL(environment: [:], executablePath: nil) == nil)
        try FileManager.default.createDirectory(atPath: "\(root)/dist/CodexCollab.app", withIntermediateDirectories: true)
        #expect(WindowLink.appURL(environment: env, executablePath: nil)?.path == "\(root)/dist/CodexCollab.app")
        // CLAUDE_PLUGIN_ROOT が無ければ、実行ファイルの隣から探す
        #expect(WindowLink.appURL(environment: [:], executablePath: exe)?.path == "\(root)/dist/CodexCollab.app")
        #expect(WindowLink.appURL(environment: [:], executablePath: "/nonexistent/collab-mcp") == nil)
        // ソケットは環境（CLAUDE_PLUGIN_DATA）に左右されない
        let link = WindowLink(environment: env)
        #expect(link.socketPath == WindowSocket.path())
        #expect(WindowLink(environment: [:]).socketPath == link.socketPath)
    }
}
