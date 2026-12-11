import Foundation
import Testing
@testable import CollabCore

private let fixtures = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("Fixtures")

/// 送られた WireEvent を貯める。
final class EventSink: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [WireEvent] = []
    func add(_ e: WireEvent) { lock.lock(); items.append(e); lock.unlock() }
    var all: [WireEvent] { lock.lock(); defer { lock.unlock() }; return items }
}

/// fake の job mode に繋いだ Job と、fake が受けた行の記録。
struct JobHarness {
    let job: Job
    let client: AppServerClient
    let record: URL
    let sink: EventSink

    init(fixture: String?, write: Bool = false, approvalTimeout: Duration = .seconds(1800)) {
        record = FileManager.default.temporaryDirectory
            .appendingPathComponent("job-record-\(UUID().uuidString).ndjson")
        var env = ProcessInfo.processInfo.environment
        env["FAKE_RECORD"] = record.path
        let fixturePath = fixture.map { $0.hasPrefix("/") ? $0 : fixtures.appendingPathComponent($0).path } ?? "/dev/null"
        client = AppServerClient(
            executable: URL(fileURLWithPath: "/bin/bash"),
            arguments: [fixtures.appendingPathComponent("fake-app-server.sh").path, fixturePath, "job"],
            environment: env)
        let sink = EventSink()
        self.sink = sink
        job = Job(id: "job-1", session: "sess-1", client: client,
                  request: JobRequest(prompt: "hello", cwd: "/tmp/work", write: write),
                  clientVersion: "9.9.9",
                  events: { sink.add($0) }, approvalTimeout: approvalTimeout)
    }

    /// fake が受けた行（JSON）。
    func received() -> [JSONValue] {
        guard let text = try? String(contentsOf: record, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap {
            try? JSONDecoder().decode(JSONValue.self, from: Data($0.utf8))
        }
    }

    func receivedRequest(_ method: String) -> JSONValue? {
        received().first { $0["method"]?.stringValue == method && $0["id"] != nil }
    }

    func replies() -> [JSONValue] {
        received().filter { $0["method"] == nil }
    }

    /// 記録に条件の行が出るまで待つ（最大 5 秒）。
    func waitForRecord(_ pred: ([JSONValue]) -> Bool) async -> Bool {
        for _ in 0..<100 {
            if pred(received()) { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return false
    }
}

@Suite struct JobTests {
    @Test func readOnlyUsesNeverPolicy() async throws {
        let h = JobHarness(fixture: nil)
        let run = Task { await h.job.run() }
        #expect(await h.waitForRecord { $0.contains { $0["method"]?.stringValue == "turn/start" } })
        let p = try #require(h.receivedRequest("thread/start")?["params"])
        #expect(p["sandbox"] == "read-only")
        #expect(p["approvalPolicy"] == "never")
        #expect(p["ephemeral"] == true)
        #expect(p["cwd"] == "/tmp/work")
        // 握手: initialize → initialized の順で thread/start の前
        let methods = h.received().compactMap { $0["method"]?.stringValue }
        #expect(Array(methods.prefix(4)) == ["initialize", "initialized", "thread/start", "turn/start"])
        let ini = try #require(h.receivedRequest("initialize")?["params"]?["clientInfo"])
        #expect(ini["name"] == "codex-collab")
        #expect(ini["version"] == "9.9.9")
        let turn = try #require(h.receivedRequest("turn/start")?["params"])
        #expect(turn["threadId"] == "t-fake")
        #expect(turn["input"] == [["type": "text", "text": "hello"]])
        await h.job.shutdown()
        await run.value
    }

    @Test func writeUsesWorkspaceWriteOnRequest() async throws {
        let h = JobHarness(fixture: nil, write: true)
        let run = Task { await h.job.run() }
        #expect(await h.waitForRecord { $0.contains { $0["method"]?.stringValue == "thread/start" } })
        let p = try #require(h.receivedRequest("thread/start")?["params"])
        #expect(p["sandbox"] == "workspace-write")
        #expect(p["approvalPolicy"] == "on-request")
        #expect(p["ephemeral"] == true)
        await h.job.shutdown()
        await run.value
    }

    @Test func completesWithFinalMessage() async throws {
        let h = JobHarness(fixture: "turn-step123.ndjson")
        await h.job.run()
        let s = await h.job.wait(timeout: .seconds(5))
        #expect(s.status == .completed)
        #expect(s.finalMessage?.hasPrefix("The command printed `step1`") == true)
        #expect(s.approval == nil)
        #expect(s.recentActivity.count <= 5)
        #expect(s.recentActivity.contains { $0.hasPrefix("コマンド: ") })
        let kinds = h.sink.all.map(\.kind)
        #expect(kinds.first == .jobStarted)
        #expect(kinds.last == .jobEnded)
        #expect(kinds.filter { $0 == .notification }.count > 10)
        #expect(h.sink.all.allSatisfy { $0.session == "sess-1" && $0.job == "job-1" && $0.v == 1 })
        let firstNote = try #require(h.sink.all.first { $0.kind == .notification })
        #expect(firstNote.payload?["method"] == "remoteControl/status/changed")
    }

    @Test func approvalSurfacesInWait() async throws {
        let h = JobHarness(fixture: "turn-approval.ndjson", write: true)
        let run = Task { await h.job.run() }
        let s = await h.job.wait(timeout: .seconds(10))
        #expect(s.status == .needsApproval)
        let a = try #require(s.approval)
        #expect(a.kind == "command")
        #expect(a.command?.contains("collab-approval-probe.txt") == true)
        #expect(a.cwd != nil)
        #expect(h.sink.all.contains { $0.kind == .approvalPending })
        // needs_approval は running でないので、wait はすぐ返る
        let t0 = ContinuousClock.now
        let again = await h.job.wait(timeout: .seconds(10))
        #expect(again.status == .needsApproval)
        #expect(ContinuousClock.now - t0 < .seconds(1))
        await h.job.shutdown()
        await run.value
    }

    @Test func answerAcceptSendsDecision() async throws {
        let h = JobHarness(fixture: "turn-approval.ndjson", write: true)
        let run = Task { await h.job.run() }
        let s = await h.job.wait(timeout: .seconds(10))
        let a = try #require(s.approval)
        await #expect(throws: JobError.self) { try await h.job.answer(approvalId: "nope", accept: true) }
        try await h.job.answer(approvalId: a.approvalId, accept: true)
        await run.value
        let end = await h.job.wait(timeout: .seconds(5))
        #expect(end.status == .completed)
        #expect(end.finalMessage == "Approval was declined.") // fixture の続きのまま
        let reply = try #require(h.replies().first)
        #expect(reply["id"] == 0)
        #expect(reply["result"] == ["decision": "accept"])
        #expect(h.sink.all.contains { $0.kind == .approvalResolved })
    }

    @Test func approvalTimeoutDeclines() async throws {
        let h = JobHarness(fixture: "turn-approval.ndjson", write: true, approvalTimeout: .milliseconds(100))
        await h.job.run()
        let end = await h.job.wait(timeout: .seconds(5))
        #expect(end.status == .completed)
        #expect(end.approval == nil)
        let reply = try #require(h.replies().first)
        #expect(reply["result"] == ["decision": "decline"])
        let resolved = try #require(h.sink.all.first { $0.kind == .approvalResolved })
        #expect(resolved.payload?["by"] == "timeout")
    }

    @Test func shutdownDeclinesPendingAndStops() async throws {
        let h = JobHarness(fixture: "turn-approval.ndjson", write: true)
        let run = Task { await h.job.run() }
        let s = await h.job.wait(timeout: .seconds(10))
        #expect(s.status == .needsApproval)
        await h.job.shutdown()
        await run.value
        let reply = try #require(h.replies().first)
        #expect(reply["result"] == ["decision": "decline"])
        let resolved = try #require(h.sink.all.first { $0.kind == .approvalResolved })
        #expect(resolved.payload?["by"] == "shutdown")
        let end = await h.job.wait(timeout: .seconds(1))
        #expect(end.status != .running && end.status != .needsApproval)
        #expect(end.approval == nil)
        // client は止まっている
        await #expect(throws: (any Error).self) { _ = try await h.client.request("x", .object([:])) }
        #expect(h.sink.all.filter { $0.kind == .jobEnded }.count == 1)
    }

    @Test func waitReturnsRunningOnTimeout() async throws {
        let h = JobHarness(fixture: nil)
        let run = Task { await h.job.run() }
        let t0 = ContinuousClock.now
        let s = await h.job.wait(timeout: .milliseconds(100)) // 1 秒に丸まる
        let took = ContinuousClock.now - t0
        #expect(s.status == .running)
        #expect(took >= .milliseconds(900))
        #expect(took < .seconds(3))
        await h.job.shutdown()
        await run.value
    }

    @Test func unknownNotificationIgnored() async throws {
        let h = JobHarness(fixture: "job-unknown.ndjson")
        await h.job.run()
        let s = await h.job.wait(timeout: .seconds(5))
        #expect(s.status == .completed)
        #expect(s.finalMessage == "done after unknowns")
        #expect(s.error == nil)
    }

    @Test func interruptSendsTurnInterrupt() async throws {
        let h = JobHarness(fixture: nil)
        let run = Task { await h.job.run() }
        #expect(await h.waitForRecord { $0.contains { $0["method"]?.stringValue == "turn/start" } })
        await h.job.interrupt()
        #expect(await h.waitForRecord { $0.contains { $0["method"]?.stringValue == "turn/interrupt" } })
        let p = try #require(h.receivedRequest("turn/interrupt")?["params"])
        #expect(p == ["threadId": "t-fake", "turnId": "u-fake"])
        await h.job.shutdown()
        await run.value
    }

    @Test func unhandledServerRequestGetsError() async throws {
        let fx = FileManager.default.temporaryDirectory.appendingPathComponent("job-req-\(UUID().uuidString).ndjson")
        try """
        {"id":1,"result":{}}
        {"id":2,"result":{"thread":{"id":"t1"}}}
        {"id":3,"result":{"turn":{"id":"u1","status":"inProgress"}}}
        {"method":"item/tool/requestUserInput","id":7,"params":{"threadId":"t1","turnId":"u1","itemId":"i1","isBlocking":true,"questions":[{"id":"q1","header":"h","question":"q?"}]}}
        {"method":"item/permissions/requestApproval","id":8,"params":{"threadId":"t1","turnId":"u1","itemId":"i2"}}
        {"method":"mcpServer/elicitation/request","id":9,"params":{"threadId":"t1"}}
        {"method":"turn/completed","params":{"threadId":"t1","turn":{"id":"u1","status":"completed"}}}

        """.write(to: fx, atomically: true, encoding: .utf8)
        let h = JobHarness(fixture: fx.path)
        await h.job.run()
        let replies = h.replies()
        #expect(replies.count == 3)
        // 利用者への問い: 答えなし（断りの形。ToolRequestUserInputResponse）
        let ask = try #require(replies.first { $0["id"] == 7 })
        #expect(ask["result"] == ["answers": [:]])
        #expect(ask["error"] == nil)
        // 権限の追加: 何も許さない（断りの形。PermissionsRequestApprovalResponse）
        let perm = try #require(replies.first { $0["id"] == 8 })
        #expect(perm["result"] == ["permissions": [:], "scope": "turn"])
        // ほかの知らない頼みは -32601
        let other = try #require(replies.first { $0["id"] == 9 })
        #expect(other["error"]?["code"] == -32601)
        #expect(await h.job.wait(timeout: .seconds(1)).status == .completed)
    }

    @Test func fileChangeApprovalCarriesFiles() async throws {
        let fx = FileManager.default.temporaryDirectory.appendingPathComponent("job-fc-\(UUID().uuidString).ndjson")
        try """
        {"id":1,"result":{}}
        {"id":2,"result":{"thread":{"id":"t1"}}}
        {"id":3,"result":{"turn":{"id":"u1","status":"inProgress"}}}
        {"method":"item/started","params":{"threadId":"t1","turnId":"u1","item":{"type":"fileChange","id":"fc1","status":"inProgress","changes":[{"path":"/tmp/work/a.txt","kind":{"type":"add"},"diff":"+a"},{"path":"/tmp/work/b.txt","kind":{"type":"update"},"diff":"-b"}]}}}
        {"method":"item/fileChange/requestApproval","id":5,"params":{"threadId":"t1","turnId":"u1","itemId":"fc1","startedAtMs":1,"reason":"need write","grantRoot":"/tmp/work"}}
        {"method":"turn/completed","params":{"threadId":"t1","turn":{"id":"u1","status":"completed"}}}

        """.write(to: fx, atomically: true, encoding: .utf8)
        let h = JobHarness(fixture: fx.path, write: true)
        let run = Task { await h.job.run() }
        let s = await h.job.wait(timeout: .seconds(10))
        #expect(s.status == .needsApproval)
        let a = try #require(s.approval)
        #expect(a.kind == "fileChange")
        #expect(a.files == ["/tmp/work/a.txt", "/tmp/work/b.txt"])
        #expect(a.grantRoot == "/tmp/work")
        #expect(a.reason == "need write")
        #expect(a.command == nil)
        let pending = try #require(h.sink.all.first { $0.kind == .approvalPending })
        #expect(pending.payload?["files"] == ["/tmp/work/a.txt", "/tmp/work/b.txt"])
        #expect(s.recentActivity.last?.contains("/tmp/work/a.txt") == true)
        try await h.job.answer(approvalId: a.approvalId, accept: false)
        await run.value
        #expect(h.replies().first?["result"] == ["decision": "decline"])
    }

    @Test func networkApprovalCarriesTarget() async throws {
        let fx = FileManager.default.temporaryDirectory.appendingPathComponent("job-net-\(UUID().uuidString).ndjson")
        try """
        {"id":1,"result":{}}
        {"id":2,"result":{"thread":{"id":"t1"}}}
        {"id":3,"result":{"turn":{"id":"u1","status":"inProgress"}}}
        {"method":"item/commandExecution/requestApproval","id":6,"params":{"threadId":"t1","turnId":"u1","itemId":"c1","startedAtMs":1,"networkApprovalContext":{"host":"example.com","protocol":"https"}}}
        {"method":"turn/completed","params":{"threadId":"t1","turn":{"id":"u1","status":"completed"}}}

        """.write(to: fx, atomically: true, encoding: .utf8)
        let h = JobHarness(fixture: fx.path, write: true)
        let run = Task { await h.job.run() }
        let s = await h.job.wait(timeout: .seconds(10))
        let a = try #require(s.approval)
        #expect(a.kind == "command")
        #expect(a.command == nil)
        #expect(a.network == "https://example.com")
        #expect(a.files == nil)
        await h.job.shutdown()
        await run.value
    }

    @Test func failedTurnReportsError() async throws {
        let fx = FileManager.default.temporaryDirectory.appendingPathComponent("job-fail-\(UUID().uuidString).ndjson")
        try """
        {"id":1,"result":{}}
        {"id":2,"result":{"thread":{"id":"t1"}}}
        {"id":3,"result":{"turn":{"id":"u1","status":"inProgress"}}}
        {"method":"turn/completed","params":{"threadId":"t1","turn":{"id":"u1","status":"failed","error":{"message":"boom"}}}}

        """.write(to: fx, atomically: true, encoding: .utf8)
        let h = JobHarness(fixture: fx.path)
        await h.job.run()
        let s = await h.job.wait(timeout: .seconds(1))
        #expect(s.status == .failed)
        #expect(s.error == "boom")
    }

    @Test func shutdownBeforeRunReturnsPromptly() async throws {
        let h = JobHarness(fixture: nil)
        await h.job.shutdown()
        let t0 = ContinuousClock.now
        await h.job.run()
        #expect(ContinuousClock.now - t0 < .seconds(1))
        let s = await h.job.wait(timeout: .seconds(1))
        #expect(s.status == .interrupted)
        #expect(!h.sink.all.contains { $0.kind == .jobStarted })
        #expect(h.sink.all.filter { $0.kind == .jobEnded }.count == 1)
        #expect(h.received().isEmpty) // codex を起こしていない
        await #expect(throws: (any Error).self) { _ = try await h.client.request("x", .object([:])) }
    }

    @Test func codexExitMidTurnFails() async throws {
        let fx = FileManager.default.temporaryDirectory.appendingPathComponent("job-exit-\(UUID().uuidString).ndjson")
        try """
        {"id":1,"result":{}}
        {"id":2,"result":{"thread":{"id":"t1"}}}
        {"id":3,"result":{"turn":{"id":"u1","status":"inProgress"}}}
        {"method":"item/completed","params":{"item":{"type":"agentMessage","id":"m1","text":"working"}}}
        {"_exit":3}

        """.write(to: fx, atomically: true, encoding: .utf8)
        let h = JobHarness(fixture: fx.path)
        await h.job.run()
        let s = await h.job.wait(timeout: .seconds(1))
        #expect(s.status == .failed)
        #expect(!(s.error ?? "").isEmpty)
        #expect(h.sink.all.last?.kind == .jobEnded)
    }

    @Test func interruptBeforeTurnIdSendsInterrupt() async throws {
        let h = JobHarness(fixture: nil)
        await h.job.interrupt() // turnId はまだ無い → turn/start の後に送る
        let run = Task { await h.job.run() }
        #expect(await h.waitForRecord { $0.contains { $0["method"]?.stringValue == "turn/interrupt" } })
        let methods = h.received().compactMap { $0["method"]?.stringValue }
        #expect(methods.firstIndex(of: "turn/start")! < methods.firstIndex(of: "turn/interrupt")!)
        let p = try #require(h.receivedRequest("turn/interrupt")?["params"])
        #expect(p == ["threadId": "t-fake", "turnId": "u-fake"])
        await h.job.shutdown()
        await run.value
    }

    @Test func wireEventUnknownKindDecodes() throws {
        let json = #"{"v":1,"session":"s","job":"j","kind":"future_kind","at":0}"#
        let e = try JSONDecoder().decode(WireEvent.self, from: Data(json.utf8))
        #expect(e.kind == .unknown)
    }
}
