import CollabCore
import Foundation
import MCP
import Testing
@testable import CollabMCP

private let fixtures = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("Fixtures")

/// fake の codex に向けた ToolHost と、それに InMemory の transport で繋いだ MCP の Client。
struct MCPHarness {
    let host: ToolHost
    let client: Client
    let record: URL

    static func make(fixture: String?, locator: CodexLocator? = nil,
                     events: @escaping @Sendable (WireEvent) -> Void = { _ in }) async throws -> MCPHarness {
        let record = FileManager.default.temporaryDirectory
            .appendingPathComponent("mcp-record-\(UUID().uuidString).ndjson")
        var env = ProcessInfo.processInfo.environment
        env["CODEX_COLLAB_CODEX"] = fixtures.appendingPathComponent("fake-codex.sh").path
        env["FAKE_FIXTURE"] = fixture.map { fixtures.appendingPathComponent($0).path } ?? "/dev/null"
        env["FAKE_RECORD"] = record.path
        let host = ToolHost(environment: env, locator: locator,
                            defaultCwd: FileManager.default.temporaryDirectory.path,
                            events: events)
        let (ct, st) = await InMemoryTransport.createConnectedPair()
        let server = await makeServer(host: host)
        try await server.start(transport: st)
        let client = Client(name: "test", version: "1")
        _ = try await client.connect(transport: ct)
        return MCPHarness(host: host, client: client, record: record)
    }

    func call(_ name: String, _ args: [String: Value] = [:]) async throws -> (text: String, isError: Bool) {
        let r = try await client.callTool(name: name, arguments: args)
        let text = r.content.compactMap { c -> String? in
            if case .text(let t, _, _) = c { return t }
            return nil
        }.joined()
        return (text, r.isError ?? false)
    }

    func json(_ text: String) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    }

    func start(_ prompt: String = "hello") async throws -> String {
        let r = try await call("codex_start", ["prompt": .string(prompt)])
        #expect(!r.isError, "\(r.text)")
        return try #require(try json(r.text)["jobId"] as? String)
    }

    /// running でなくなるまで codex_wait を繰り返す（最大 ~10 回）。
    func waitUntilNotRunning(_ jobId: String) async throws -> [String: Any] {
        for _ in 0..<10 {
            let r = try await call("codex_wait", ["jobId": .string(jobId), "timeoutSeconds": .int(2)])
            #expect(!r.isError, "\(r.text)")
            let s = try json(r.text)
            if s["status"] as? String != "running" { return s }
        }
        Issue.record("running のまま")
        return [:]
    }

    func received() -> [[String: Any]] {
        guard let text = try? String(contentsOf: record, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap {
            try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
        }
    }
}

@Suite struct MCPToolsTests {
    @Test func listsFourTools() async throws {
        let h = try await MCPHarness.make(fixture: nil)
        let tools = try await h.client.listTools().tools
        let names = Set(tools.map(\.name))
        #expect(names.isSuperset(of: ["codex_start", "codex_wait", "codex_approve", "codex_interrupt"]))
        let wait = try #require(tools.first { $0.name == "codex_wait" })
        let d = wait.description ?? ""
        #expect(d.contains("needs_approval"))
        #expect(d.contains("AskUserQuestion"))
        #expect(d.contains("codex_approve"))
        #expect(d.contains("利用者に聞かずに accept しない"))
        let start = try #require(tools.first { $0.name == "codex_start" })
        #expect((start.description ?? "").contains("write は利用者が書き込みを明示したときだけ true"))
    }

    @Test func startThenWaitCompletes() async throws {
        let h = try await MCPHarness.make(fixture: "turn-step123.ndjson")
        let id = try await h.start()
        #expect(id.hasPrefix("job-"))
        let s = try await h.waitUntilNotRunning(id)
        #expect(s["status"] as? String == "completed")
        #expect(s["jobId"] as? String == id)
        #expect((s["finalMessage"] as? String ?? "").contains("step3"))
        // 読むだけの依頼（write の既定は false）
        let ts = h.received().first { $0["method"] as? String == "thread/start" }
        let p = ts?["params"] as? [String: Any]
        #expect(p?["sandbox"] as? String == "read-only")
    }

    @Test func secondStartRejectedWhileRunning() async throws {
        let h = try await MCPHarness.make(fixture: nil)
        _ = try await h.start()
        let r = try await h.call("codex_start", ["prompt": "again"])
        #expect(r.isError)
        #expect(r.text.contains("いま別の依頼が動いています"))
        await h.host.shutdownAll()
    }

    @Test func approveRoundTrip() async throws {
        let h = try await MCPHarness.make(fixture: "turn-approval.ndjson")
        let id = try await h.start()
        let s = try await h.waitUntilNotRunning(id)
        #expect(s["status"] as? String == "needs_approval")
        let a = try #require(s["approval"] as? [String: Any])
        let aid = try #require(a["approvalId"] as? String)
        #expect(a["command"] as? String != nil)
        // 誤った decision・知らない approvalId は isError
        let bad = try await h.call("codex_approve", ["jobId": .string(id), "approvalId": .string(aid), "decision": "yes"])
        #expect(bad.isError)
        let unknown = try await h.call("codex_approve", ["jobId": .string(id), "approvalId": "nope", "decision": "accept"])
        #expect(unknown.isError)
        let ok = try await h.call("codex_approve", ["jobId": .string(id), "approvalId": .string(aid), "decision": "accept"])
        #expect(!ok.isError, "\(ok.text)")
        #expect(try h.json(ok.text)["jobId"] as? String == id)
        let done = try await h.waitUntilNotRunning(id)
        #expect(done["status"] as? String == "completed")
        let reply = h.received().first { $0["method"] == nil && ($0["result"] as? [String: Any])?["decision"] != nil }
        #expect((reply?["result"] as? [String: Any])?["decision"] as? String == "accept")
    }

    @Test func codexMissingReturnsFriendlyError() async throws {
        let none = CodexLocator(environment: [:], fileExists: { _ in false }, home: "/nonexistent")
        let h = try await MCPHarness.make(fixture: nil, locator: none)
        let r = try await h.call("codex_start", ["prompt": "hello"])
        #expect(r.isError)
        #expect(r.text == none.userMessage(.notFound))
    }

    @Test func unknownJobIdIsError() async throws {
        let h = try await MCPHarness.make(fixture: nil)
        for (tool, args) in [
            ("codex_wait", ["jobId": Value.string("job-nope")]),
            ("codex_interrupt", ["jobId": .string("job-nope")]),
            ("codex_approve", ["jobId": .string("job-nope"), "approvalId": "a", "decision": "accept"]),
        ] {
            let r = try await h.call(tool, args)
            #expect(r.isError, "\(tool)")
            #expect(r.text.contains("job-nope"), "\(tool): \(r.text)")
        }
    }

    @Test func missingArgumentsAreErrors() async throws {
        let h = try await MCPHarness.make(fixture: nil)
        #expect(try await h.call("codex_start", [:]).isError)
        #expect(try await h.call("codex_start", ["prompt": "x", "cwd": "/nonexistent/dir"]).isError)
        #expect(try await h.call("codex_wait", [:]).isError)
        let nonString = try await h.call("codex_start", ["prompt": "x", "cwd": 3])
        #expect(nonString.isError)
        let relative = try await h.call("codex_start", ["prompt": "x", "cwd": "rel/dir"])
        #expect(relative.isError)
        #expect(relative.text.contains("作業フォルダは絶対パスで渡してください"))
    }

    @Test func writeRefusedAtRootOrHome() async throws {
        let h = try await MCPHarness.make(fixture: nil)
        let home = ProcessInfo.processInfo.environment["HOME"] ?? NSHomeDirectory()
        for cwd in ["/", "/.", home, home + "/", home + "/."] {
            let r = try await h.call("codex_start", ["prompt": "x", "cwd": .string(cwd), "write": true])
            #expect(r.isError, "\(cwd)")
            #expect(r.text == "この場所では書き換えを頼めません。作業用のフォルダを指定してください", "\(cwd)")
        }
        #expect(ToolHost.isTooBroadForWrite("/tmp", home: home) == false)
        #expect(ToolHost.isTooBroadForWrite(home + "/proj", home: home) == false)
        // 読むだけなら同じ場所でも通る
        let ro = try await h.call("codex_start", ["prompt": "x", "cwd": "/", "write": false])
        #expect(!ro.isError, "\(ro.text)")
        await h.host.shutdownAll()
    }

    @Test func versionFromPluginJSON() throws {
        let root = "/tmp/cc-ver-\(UUID().uuidString.prefix(6))"
        defer { try? FileManager.default.removeItem(atPath: root) }
        try FileManager.default.createDirectory(atPath: "\(root)/.claude-plugin", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: "\(root)/dist", withIntermediateDirectories: true)
        try Data(#"{"name":"collab","version":"1.2.3"}"#.utf8).write(to: URL(fileURLWithPath: "\(root)/.claude-plugin/plugin.json"))
        #expect(PluginVersion.resolve(environment: ["CLAUDE_PLUGIN_ROOT": root], executablePath: nil) == "1.2.3")
        // CLAUDE_PLUGIN_ROOT が無ければ、実行ファイル（dist/collab-mcp）から辿る
        #expect(PluginVersion.resolve(environment: [:], executablePath: "\(root)/dist/collab-mcp") == "1.2.3")
        #expect(PluginVersion.resolve(environment: [:], executablePath: "/nonexistent/dist/collab-mcp") == "0.0.0")
        #expect(PluginVersion.resolve(environment: ["CLAUDE_PLUGIN_ROOT": "/nonexistent"], executablePath: nil) == "0.0.0")
    }

    /// 同時の codex_start 2 本のうち、通るのはちょうど 1 本（F-13）。
    @discardableResult
    private func expectOneAdmitted(_ h: MCPHarness) async throws -> String {
        async let a = h.call("codex_start", ["prompt": "a"])
        async let b = h.call("codex_start", ["prompt": "b"])
        let rs = try await [a, b]
        let ok = rs.filter { !$0.isError }
        let busy = rs.filter { $0.isError }
        #expect(ok.count == 1, "\(rs)")
        #expect(busy.count == 1, "\(rs)")
        #expect(ok.first.map { $0.text.contains("job-") } == true)
        #expect(busy.first.map { $0.text.contains("いま別の依頼が動いています") } == true)
        return try #require(try ok.first.map { try h.json($0.text)["jobId"] as? String } ?? nil)
    }

    @Test func concurrentStartsAdmitOnlyOne() async throws {
        // 冷えた状態（前の依頼なし）
        let cold = try await MCPHarness.make(fixture: nil)
        try await expectOneAdmitted(cold)
        await cold.host.shutdownAll()
        // 前の依頼が終わった後（activeId が終わった依頼を指したまま）
        // 健全さの確認に同じ遅れを入れ、2 本が確認の間に重なるようにする。
        let fake = fixtures.appendingPathComponent("fake-codex.sh").path
        let slow = CodexLocator(
            environment: ["CODEX_COLLAB_CODEX": fake], fileExists: { $0 == fake }, home: "/nonexistent",
            run: { _, args, _ in
                try? await Task.sleep(for: .milliseconds(200))
                return args == ["--version"] ? (0, "codex-cli 0.171.0") : (0, "")
            })
        let warm = try await MCPHarness.make(fixture: "turn-step123.ndjson", locator: slow)
        let first = try await warm.start()
        #expect(try await warm.waitUntilNotRunning(first)["status"] as? String == "completed")
        let id = try await expectOneAdmitted(warm)
        #expect(try await warm.waitUntilNotRunning(id)["status"] as? String == "completed")
        await warm.host.shutdownAll()
    }

    @Test func interruptThenShutdownAllEndsJob() async throws {
        let h = try await MCPHarness.make(fixture: nil)
        let id = try await h.start()
        await h.host.shutdownAll()
        let s = try await h.waitUntilNotRunning(id)
        #expect(s["status"] as? String == "interrupted")
        // 終わった後は次の依頼を受ける
        let id2 = try await h.start()
        let r = try await h.call("codex_interrupt", ["jobId": .string(id2)])
        #expect(!r.isError, "\(r.text)")
        await h.host.shutdownAll()
    }
}
