import Foundation
import Testing
@testable import CollabCore

private let feedFixtures = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("Fixtures")

private func ev(_ kind: WireEvent.Kind, job: String = "j1", _ payload: JSONValue? = nil) -> WireEvent {
    WireEvent(session: "s1", job: job, kind: kind, payload: payload)
}

private func note(_ method: String, _ params: JSONValue, job: String = "j1") -> WireEvent {
    ev(.notification, job: job, ["method": .string(method), "params": params])
}

/// fixture の知らせの行（method があり id が無い行）を WireEvent の notification に包む。
private func fixtureNotifications(_ name: String, job: String = "j1") throws -> [WireEvent] {
    let text = try String(contentsOf: feedFixtures.appendingPathComponent(name), encoding: .utf8)
    return try text.split(separator: "\n").compactMap { line -> WireEvent? in
        let v = try JSONDecoder().decode(JSONValue.self, from: Data(line.utf8))
        guard let m = v["method"], v["id"] == nil else { return nil }
        return ev(.notification, job: job, ["method": m, "params": v["params"] ?? .null])
    }
}

@MainActor
@Suite struct FeedModelTests {
    @Test func idleWhenNoJob() {
        let m = FeedModel()
        #expect(m.isIdle)
        #expect(m.current == nil)
        #expect(m.jobs.isEmpty)
        m.apply(ev(.jobStarted, ["prompt": "x", "cwd": "/tmp", "write": false]))
        #expect(!m.isIdle)
        #expect(m.current?.id == "j1")
        #expect(m.current?.status == "running")
        m.apply(ev(.jobEnded, ["jobId": "j1", "status": "completed", "recentActivity": []]))
        #expect(m.isIdle)
        #expect(m.current == nil)
    }

    @Test func deltasConcatenate() {
        let m = FeedModel()
        m.apply(ev(.jobStarted))
        m.apply(note("item/agentMessage/delta", ["itemId": "a", "delta": "こん"]))
        m.apply(note("item/agentMessage/delta", ["itemId": "b", "delta": "別"]))
        m.apply(note("item/agentMessage/delta", ["itemId": "a", "delta": "にちは"]))
        #expect(m.current?.entries == [.message(itemId: "a", text: "こんにちは"), .message(itemId: "b", text: "別")])
        // completed の全文で置き換える
        m.apply(note("item/completed", ["item": ["type": "agentMessage", "id": "a", "text": "こんにちは！"]]))
        #expect(m.current?.entries.first == .message(itemId: "a", text: "こんにちは！"))
    }

    @Test func completedReplacesPartialOutput() throws {
        let m = FeedModel()
        m.apply(ev(.jobStarted))
        for e in try fixtureNotifications("turn-step123.ndjson") { m.apply(e) }
        let commands = (m.current?.entries ?? []).compactMap { entry -> (String, String, Int?)? in
            if case .command(_, let c, let o, let x) = entry { return (c, o, x) }
            return nil
        }
        #expect(commands.count == 1)
        let out = commands.first?.1 ?? ""
        #expect(out.contains("step1"))
        #expect(out.contains("step2"))
        #expect(out.contains("step3"))
        #expect(commands.first?.0.contains("echo step1") == true)
        #expect(commands.first?.2 == 0)
        let messages = (m.current?.entries ?? []).filter { if case .message = $0 { return true }; return false }
        #expect(messages.count == 2)
    }

    @Test func outputDeltaAppendsBeforeCompleted() {
        let m = FeedModel()
        m.apply(ev(.jobStarted))
        m.apply(note("item/started", ["item": ["type": "commandExecution", "id": "c", "command": "ls", "cwd": "/"]]))
        m.apply(note("item/commandExecution/outputDelta", ["itemId": "c", "delta": "a\n"]))
        m.apply(note("item/commandExecution/outputDelta", ["itemId": "c", "delta": "b\n"]))
        #expect(m.current?.entries == [.command(itemId: "c", command: "ls", output: "a\nb\n", exitCode: nil)])
    }

    @Test func unknownMethodIgnored() {
        let m = FeedModel()
        m.apply(ev(.jobStarted))
        m.apply(note("thread/tokenUsage/updated", ["x": 1]))
        m.apply(note("item/started", ["item": ["type": "reasoning", "id": "r"]]))
        m.apply(ev(.unknown, ["anything": true]))
        m.apply(ev(.notification, "not an object"))
        #expect(m.current?.entries == [])
        #expect(m.jobs.count == 1)
    }

    @Test func historyKeepsEndedJobs() {
        let m = FeedModel()
        m.apply(ev(.jobStarted, job: "j1"))
        m.apply(note("item/agentMessage/delta", ["itemId": "a", "delta": "one"], job: "j1"))
        m.apply(ev(.jobEnded, job: "j1", ["jobId": "j1", "status": "completed"]))
        m.apply(ev(.jobStarted, job: "j2"))
        #expect(m.jobs.map(\.id) == ["j1", "j2"])
        #expect(m.jobs[0].status == "completed")
        #expect(m.jobs[0].endedAt != nil)
        #expect(m.jobs[0].entries.contains(.message(itemId: "a", text: "one")))
        #expect(m.current?.id == "j2")
        // 終わった後に来た承認の終わり（approval_pending 無し）は許す
        m.apply(ev(.approvalResolved, job: "j1", ["approvalId": "x", "decision": "decline", "by": "ended"]))
        #expect(m.jobs[0].status == "completed")
    }

    @Test func approvalEntryShown() {
        let m = FeedModel()
        m.apply(ev(.jobStarted))
        m.apply(ev(.approvalPending, ["approvalId": "ap1", "kind": "commandExecution", "command": "rm -rf build"]))
        #expect(m.current?.status == "needs_approval")
        let texts = (m.current?.entries ?? []).compactMap { e -> String? in
            if case .approval(let t) = e { return t }
            return nil
        }
        #expect(texts.count == 1)
        #expect(texts.first?.contains("Claude Code の会話で答えてください") == true)
        #expect(texts.first?.contains("rm -rf build") == true)
        m.apply(ev(.approvalResolved, ["approvalId": "ap1", "decision": "accept", "by": "accept"]))
        #expect(m.current?.status == "running")
    }

    @Test func approvalEntryShowsFilesAndNetwork() {
        let m = FeedModel()
        m.apply(ev(.jobStarted))
        m.apply(ev(.approvalPending, ["approvalId": "ap1", "kind": "fileChange", "reason": "need write",
                                      "files": ["/w/a.txt", "/w/b.txt"]]))
        m.apply(ev(.approvalPending, ["approvalId": "ap2", "kind": "command", "network": "https://example.com"]))
        m.apply(ev(.approvalPending, ["approvalId": "ap3", "kind": "fileChange", "grantRoot": "/w"]))
        let texts = (m.current?.entries ?? []).compactMap { e -> String? in
            if case .approval(let t) = e { return t }
            return nil
        }
        #expect(texts.count == 3)
        #expect(texts[0].contains("/w/a.txt") && texts[0].contains("/w/b.txt"))
        #expect(texts[0].contains("need write"))
        #expect(texts[1].contains("https://example.com"))
        #expect(texts[2].contains("/w"))
    }

    @Test func jobTitleFromPrompt() {
        let m = FeedModel()
        let long = String(repeating: "あ", count: 50)
        m.apply(ev(.jobStarted, ["prompt": .string("一行目\n" + long), "cwd": "/w", "write": false]))
        let t = m.current?.title ?? ""
        #expect(t.count <= 41) // 40 字 ＋ 「…」
        #expect(t.hasPrefix("一行目 あ"))
        #expect(t.hasSuffix("…"))
        m.apply(ev(.jobStarted, job: "j2", ["prompt": "echo hi"]))
        #expect(m.job("j2")?.title == "echo hi")
        // prompt の無い依頼（窓が途中で起きた）は空
        m.apply(note("item/agentMessage/delta", ["itemId": "a", "delta": "x"], job: "late"))
        #expect(m.job("late")?.title == "")
    }

    @Test func eventsForUnseenJobCreateIt() {
        // 窓が依頼の途中で起きたとき、job_started を見ていなくても表示する
        let m = FeedModel()
        m.apply(note("item/agentMessage/delta", ["itemId": "a", "delta": "hi"], job: "late"))
        #expect(m.current?.id == "late")
        #expect(m.current?.entries == [.message(itemId: "a", text: "hi")])
    }

    @Test func manyDeltasStayFast() {
        let m = FeedModel()
        m.apply(ev(.jobStarted))
        m.apply(note("item/started", ["item": ["type": "commandExecution", "id": "c", "command": "yes"]]))
        let clock = ContinuousClock()
        let t = clock.measure {
            for _ in 0..<20_000 {
                m.apply(note("item/commandExecution/outputDelta", ["itemId": "c", "delta": "y\n"]))
            }
        }
        if case .command(_, _, let o, _) = m.current?.entries.first { #expect(o.count == 40_000) } else { Issue.record("no command") }
        #expect(t < .seconds(5))
    }
}
